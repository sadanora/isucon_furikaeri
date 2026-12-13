# frozen_string_literal: true

require 'securerandom'

module Isureal
  class App
    VISIBILITIES = %w[friends friends_of_friends public].freeze

    CREATE_POST_REQUEST = {
      image: { form: 'image', type: :file },
      caption: { form: 'caption' },
      visibility: { form: 'visibility' },
      location_kind: { form: 'location_kind' },
      latitude: { form: 'latitude', type: :float },
      longitude: { form: 'longitude', type: :float },
      locality: { form: 'locality', type: :string_pointer },
    }.freeze

    GET_POST_REQUEST = {
      post_id: { param: 'postId' },
    }.freeze

    UPDATE_POST_REQUEST = {
      post_id: { param: 'postId' },
      caption: { json: 'caption', type: :string_pointer },
      visibility: { json: 'visibility', type: :string_pointer },
    }.freeze

    DELETE_POST_REQUEST = {
      post_id: { param: 'postId' },
    }.freeze

    CURRENT_WINDOW_WITH_COUNTS = <<~SQL
      WITH w AS (
        SELECT id, local_date, starts_at, on_time_deadline FROM posting_windows
        WHERE region = $1 AND ended_at IS NULL FOR SHARE
      )
      SELECT w.id, w.local_date, w.starts_at, w.on_time_deadline,
             c.active, c.deleted
      FROM w CROSS JOIN LATERAL (
        SELECT count(*) FILTER (WHERE p.deleted_at IS NULL) AS active,
               count(*) FILTER (WHERE p.deleted_at IS NOT NULL) AS deleted
        FROM posts p JOIN posting_windows pw ON pw.id = p.posting_window_id
        WHERE p.author_id = $2 AND pw.local_date = w.local_date
      ) c
    SQL

    # 投稿の作成を 1 文にまとめる（以前は BEGIN・ユーザーのロック・投稿期間・挿入・COMMIT の 5 往復）。
    # 海外リージョンでは DB まで 1 往復 100ms かかり、投稿はゲート通過までの道のりにある。
    # ロックは従来と同じ: ユーザーの行は FOR NO KEY UPDATE（同じユーザーの投稿どうしを直列化）、
    # 投稿期間の行は FOR SHARE（投稿期間を閉じる UPDATE とは排他）。どちらも文の終わり（自動コミット）まで持つ。
    # 投稿できる条件（期間中・未投稿・削除 2 回未満・開始後）を満たすときだけ画像と投稿を入れる。
    CREATE_POST_SQL = <<~SQL
      WITH u AS (
        SELECT #{USER_COLUMNS.join(', ')} FROM users WHERE id = $2 FOR NO KEY UPDATE
      ), w AS (
        SELECT pw.id, pw.local_date, pw.starts_at, pw.on_time_deadline
        FROM posting_windows pw JOIN u ON pw.region = u.region AND u.status = 'active'
        WHERE pw.ended_at IS NULL
        FOR SHARE OF pw
      ), c AS (
        SELECT w.id, w.starts_at, w.on_time_deadline, cnt.active, cnt.deleted
        FROM w CROSS JOIN LATERAL (
          SELECT count(*) FILTER (WHERE p.deleted_at IS NULL) AS active,
                 count(*) FILTER (WHERE p.deleted_at IS NOT NULL) AS deleted
          FROM posts p JOIN posting_windows pw ON pw.id = p.posting_window_id
          WHERE p.author_id = $2 AND pw.local_date = w.local_date
        ) cnt
      ), ok AS (
        SELECT c.id FROM c WHERE c.active = 0 AND c.deleted < 2 AND $4::timestamptz >= c.starts_at
      ), image AS (
        INSERT INTO image_objects (id, owner_user_id, data, media_type, created_at)
        SELECT $1::varchar, $2::varchar, $3::bytea, 'image/jpeg', $4::timestamptz FROM ok
      ), post AS (
        INSERT INTO posts (id, author_id, posting_window_id, image_id, caption, visibility,
                           location_kind, latitude, longitude, locality, posted_at)
        SELECT $5::varchar, $2::varchar, ok.id, $1::varchar, $6::text, $7::text, $8::text, $9::numeric, $10::numeric, $11::text, $4::timestamptz FROM ok
        RETURNING id, author_id, posting_window_id, image_id, caption, visibility,
                  location_kind, latitude, longitude, locality, posted_at
      )
      SELECT #{USER_COLUMNS.map { |c| "u.#{c}" }.join(', ')},
             c.id AS window_id, c.on_time_deadline AS window_on_time_deadline,
             #{%w[id author_id posting_window_id image_id caption visibility location_kind latitude longitude locality posted_at].map { |c| "post.#{c} AS post_#{c}" }.join(', ')}
      FROM u LEFT JOIN c ON true LEFT JOIN post ON true
    SQL

    INSERT_POST_WITH_IMAGE = <<~SQL
      WITH image AS (
        INSERT INTO image_objects (id, owner_user_id, data, media_type, created_at)
        VALUES ($1, $2, $3, 'image/jpeg', $4)
      )
      INSERT INTO posts (id, author_id, posting_window_id, image_id, caption, visibility,
                         location_kind, latitude, longitude, locality, posted_at)
      VALUES ($5, $2, $6, $1, $7, $8, $9, $10, $11, $12, $4)
      RETURNING id, author_id, posting_window_id, image_id, caption, visibility,
                location_kind, latitude, longitude, locality, posted_at
    SQL

    def create_post_handler
      input = bind(CREATE_POST_REQUEST)
      raise APIError.new(400, 'invalid_post') if input[:image].nil? || !valid_user_text?(input[:caption], 0, 1000)
      raise APIError.new(400, 'invalid_post') unless VISIBILITIES.include?(input[:visibility])

      location = {
        kind: input[:location_kind], latitude: input[:latitude],
        longitude: input[:longitude], locality: input[:locality],
      }
      raise APIError.new(400, 'invalid_post') unless PostLocation.valid?(**location)

      input[:image].rewind
      image_data = input[:image].read
      # [作問] 画像のバリデーションを全データを読んでから行なっている(改善するべき)
      image = JPEG.decode(image_data)
      raise APIError.new(400, 'invalid_post') if image.nil?
      raise APIError.new(400, 'invalid_post') if image.width > 4096 || image.height > 4096

      user_id = current_session.user_id
      args = [SecureRandom.uuid, user_id, image_data, nil, SecureRandom.uuid, input[:caption], input[:visibility],
              location[:kind], location[:latitude], location[:longitude], location[:locality]]
      row = nil
      # 投稿期間が切り替わる瞬間は、閉じた期間を飛ばして新しい期間がまだ見えないことがあるので 1 回だけ読み直す
      2.times do
        args[3] = Time.now.utc
        row = db.get(CREATE_POST_SQL, *args)
        raise NoRowsError if row.nil? || row[:status] != 'active'
        break unless row[:window_id].nil?
      end
      raise APIError.new(409, 'post_slot_unavailable') if row[:window_id].nil? || row[:post_id].nil?

      user = User.from_row(row).set_image_key
      post = Post.from_row(
        %w[id author_id posting_window_id image_id caption visibility location_kind latitude longitude locality posted_at]
          .to_h { |c| [c.to_sym, row[:"post_#{c}"]] }
          .merge(on_time_deadline: row[:window_on_time_deadline], window_ended_at: nil)
      )
      json_response(201, post_response(post, user))
    end

    # Post と DB の行の両方から生成できるよう、共通のキーで参照する。
    def post_response(post, user, author: relationship_user_response(user))
      posted_at = post[:posted_at]
      deadline = post[:on_time_deadline]
      on_time = posted_at <= deadline
      {
        id: post[:id], author:,
        postingWindowId: post[:posting_window_id],
        imageUrl: ImageSignature.signed_url(user, post[:image_id]),
        caption: post[:caption],
        visibility: post[:visibility],
        location: { kind: post[:location_kind], latitude: post[:latitude], longitude: post[:longitude],
                    locality: post[:locality] }.compact,
        postedAt: Response.format_time(posted_at),
        onTime: on_time,
        lateSeconds: on_time ? 0 : (posted_at.to_r - deadline.to_r).truncate,
      }
    end

    def get_my_current_post_handler
      user_id = current_session.user_id
      post_id = db.get_value(<<~SQL, user_id)
        SELECT p.id FROM posts p
        JOIN posting_windows w ON w.id = p.posting_window_id
        JOIN users u ON u.id = p.author_id
        JOIN posting_windows current ON current.region = u.region AND current.ended_at IS NULL
                                   AND current.local_date = w.local_date
        WHERE p.author_id = $1 AND p.deleted_at IS NULL
      SQL
      raise APIError.new(404, 'post_not_found') if post_id.nil?

      post = get_post(db, post_id)
      raise APIError.new(404, 'post_not_found') if post.nil?

      user = get_user(db, user_id) or raise NoRowsError
      json_response(200, post_response(post, user))
    end

    def get_post_handler
      input = bind(GET_POST_REQUEST)
      post = get_post_with_author(db, input[:post_id])
      raise APIError.new(404, 'post_not_found') if post.nil?

      viewer = load_viewer_context(db, current_session.user_id)
      raise APIError.new(404, 'post_not_found') if viewer.nil? || !viewer.can_view?(post)

      json_response(200, post_response(post, post.author))
    end

    def update_post_handler
      input = bind(UPDATE_POST_REQUEST)
      raise APIError.new(400, 'invalid_post') if input[:caption].nil? && input[:visibility].nil?
      raise APIError.new(400, 'invalid_post') if !input[:caption].nil? && !valid_user_text?(input[:caption], 0, 1000)
      raise APIError.new(400, 'invalid_post') if !input[:visibility].nil? && !VISIBILITIES.include?(input[:visibility])

      user_id = current_session.user_id
      user, post = db.transaction do |tx|
        tx.get_value!('SELECT id FROM users WHERE id = $1 FOR NO KEY UPDATE', user_id)
        post = get_post(tx, input[:post_id])
        raise APIError.new(404, 'post_not_found') if post.nil?
        raise APIError.new(403, 'post_not_editable') if post.author_id != user_id

        window = get_posting_window(tx, post.posting_window_id) or raise NoRowsError
        raise APIError.new(403, 'post_not_editable') unless window.ended_at.nil?

        tx.exec('UPDATE posts SET caption = $2 WHERE id = $1', post.id, input[:caption]) unless input[:caption].nil?
        tx.exec('UPDATE posts SET visibility = $2 WHERE id = $1', post.id, input[:visibility]) unless input[:visibility].nil?
        post = get_post(tx, post.id) or raise NoRowsError
        user = get_user(tx, user_id) or raise NoRowsError
        [user, post]
      end
      json_response(200, post_response(post, user))
    end

    def delete_post_handler
      input = bind(DELETE_POST_REQUEST)
      user_id = current_session.user_id
      db.transaction do |tx|
        tx.get_value!('SELECT id FROM users WHERE id = $1 FOR NO KEY UPDATE', user_id)
        post = get_post(tx, input[:post_id])
        raise APIError.new(404, 'post_not_found') if post.nil?
        raise APIError.new(403, 'post_not_editable') if post.author_id != user_id

        window = get_posting_window(tx, post.posting_window_id) or raise NoRowsError
        deletions = tx.get_value!(<<~SQL, user_id, window.local_date)
          SELECT count(*) FROM posts p JOIN posting_windows w ON w.id = p.posting_window_id
          WHERE p.author_id = $1 AND w.local_date = $2 AND p.deleted_at IS NOT NULL
        SQL
        raise APIError.new(409, 'post_slot_unavailable') if deletions >= 2

        tx.exec('UPDATE posts SET deleted_at = clock_timestamp() WHERE id = $1', post.id)
      end
      no_content(204)
    end
  end
end
