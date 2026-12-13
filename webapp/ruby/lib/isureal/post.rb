# frozen_string_literal: true

module Isureal
  POST_FIELDS = %i[id author_id posting_window_id image_id caption visibility location_kind latitude longitude locality
                   posted_at on_time_deadline window_ended_at].freeze

  Post = Struct.new(*POST_FIELDS, :author, keyword_init: true) do
    def self.from_row(row)
      new(**row.slice(*POST_FIELDS))
    end
  end

  module PostLocation
    module_function

    def valid?(kind:, latitude:, longitude:, locality:)
      case kind
      when 'none'
        latitude.nil? && longitude.nil? && locality.nil?
      when 'exact'
        !latitude.nil? && !longitude.nil? && locality.nil? &&
          latitude >= -90 && latitude <= 90 && longitude >= -180 && longitude <= 180
      when 'approximate'
        latitude.nil? && longitude.nil? && !locality.nil? && UserValidation.valid_user_text?(locality, 1, 100)
      else
        false
      end
    end
  end

  ViewerContext = Struct.new(:user, :has_posted_today, :friends, :friends_of_friends, :mutual_friends, :blocked,
                             keyword_init: true) do
    def id = user.id

    def region = user.region

    def can_view?(post)
      return true if post.author_id == id
      return false if !post.window_ended_at.nil? || !has_posted_today || blocked[post.author_id]

      case post.visibility
      when 'public' then true
      when 'friends' then friends[post.author_id]
      when 'friends_of_friends' then friends[post.author_id] || friends_of_friends[post.author_id]
      else false
      end
    end
  end

  class App
    POST_COLUMNS = <<~SQL.chomp
      p.id, p.author_id, p.posting_window_id, p.image_id, p.caption, p.visibility,
        p.location_kind, p.latitude, p.longitude, p.locality, p.posted_at,
        w.on_time_deadline, w.ended_at AS window_ended_at
    SQL

    def in_placeholders(start, count)
      (start...(start + count)).map { |i| "$#{i}" }.join(', ')
    end

    def get_post(db, post_id)
      row = db.get(<<~SQL, post_id)
        SELECT #{POST_COLUMNS}
        FROM posts p JOIN posting_windows w ON w.id = p.posting_window_id
        WHERE p.id = $1 AND p.deleted_at IS NULL
      SQL
      row && Post.from_row(row)
    end

    POSTS_WITH_AUTHOR_SQL = <<~SQL
      SELECT #{POST_COLUMNS}, #{USER_COLUMNS.map { |c| %(u.#{c} AS "author.#{c}") }.join(', ')}
      FROM posts p
      JOIN posting_windows w ON w.id = p.posting_window_id
      JOIN users u ON u.id = p.author_id AND u.status = 'active'
      WHERE p.deleted_at IS NULL
    SQL

    def select_posts_with_author(db, conditions, *args)
      rows = db.select(POSTS_WITH_AUTHOR_SQL + conditions, *args)
      rows.map { |row| Post.from_row(row).tap { |post| post.author = User.from_row(row, 'author').set_image_key } }
    end

    def get_post_with_author(db, post_id)
      select_posts_with_author(db, 'AND p.id = $1', post_id).first
    end

    # 閲覧者の情報（本人・今日投稿したか・ブロック・友達・友達どうしの友達関係）を 1 回の問い合わせで取る。
    # 以前は 5 往復で、フィードを読むたび（ゲート通過の最後の一歩）にかかっていた
    VIEWER_CONTEXT_SQL = <<~SQL
      WITH f AS (
        SELECT ARRAY(
          SELECT CASE WHEN user_low_id = $1 THEN user_high_id ELSE user_low_id END
          FROM friendships WHERE user_low_id = $1 OR user_high_id = $1
        ) AS ids
      )
      SELECT #{USER_COLUMNS.map { |c| "u.#{c}" }.join(', ')},
        EXISTS(
          SELECT 1 FROM posts p
          JOIN posting_windows posted ON posted.id = p.posting_window_id
          JOIN posting_windows current ON current.region = u.region AND current.ended_at IS NULL
                                      AND current.local_date = posted.local_date
          WHERE p.author_id = u.id AND p.deleted_at IS NULL
        ) AS has_posted_today,
        ARRAY(
          SELECT CASE WHEN blocker_id = $1 THEN blocked_id ELSE blocker_id END
          FROM block_relations WHERE blocker_id = $1 OR blocked_id = $1
        ) AS blocked_ids,
        (SELECT ids FROM f) AS friend_ids,
        -- 友達からたどれる相手だけを返す。共通の友達の人数を数えるため重複を残す。
        ARRAY(
          SELECT user_high_id FROM friendships WHERE user_low_id = ANY((SELECT ids FROM f)::varchar[])
          UNION ALL
          SELECT user_low_id FROM friendships WHERE user_high_id = ANY((SELECT ids FROM f)::varchar[])
        ) AS second_degree_ids
      FROM users u
      WHERE u.id = $1 AND u.status = 'active'
    SQL

    def load_viewer_context(db, viewer_id)
      row = db.get(VIEWER_CONTEXT_SQL, viewer_id)
      return nil if row.nil?

      user = User.from_row(row).set_image_key
      viewer = ViewerContext.new(user:, friends: {}, friends_of_friends: {}, mutual_friends: Hash.new(0))
      viewer.has_posted_today = row[:has_posted_today]
      viewer.blocked = row[:blocked_ids].to_h { |id| [id, true] }
      row[:friend_ids].each { |id| viewer.friends[id] = true }
      return viewer if viewer.friends.empty?

      row[:second_degree_ids].each do |id|
        viewer.friends_of_friends[id] = true
        viewer.mutual_friends[id] += 1 if id != viewer_id
      end
      viewer
    end

    def can_view_post?(db, viewer_id, post_id)
      post = get_post_with_author(db, post_id)
      return false if post.nil?

      viewer = load_viewer_context(db, viewer_id)
      return false if viewer.nil?

      viewer.can_view?(post)
    end

    def get_friend_ids(db, user_id)
      db.select('SELECT user_low_id, user_high_id FROM friendships WHERE user_low_id = $1 OR user_high_id = $1', user_id).map do |friendship|
        friendship[:user_low_id] == user_id ? friendship[:user_high_id] : friendship[:user_low_id]
      end
    end

    def get_blocked_user_ids(db, user_id)
      db.select_values(<<~SQL, user_id).to_h { |id| [id, true] }
        SELECT CASE WHEN blocker_id = $1 THEN blocked_id ELSE blocker_id END
        FROM block_relations WHERE blocker_id = $1 OR blocked_id = $1
      SQL
    end
  end
end
