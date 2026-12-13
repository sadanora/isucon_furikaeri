# frozen_string_literal: true

require 'date'

module Isureal
  class App
    GET_MEMORIES_REQUEST = {
      month: { query: 'month' },
      before_posted_at: { query: 'beforePostedAt', type: :time },
      before_id: { query: 'beforeId' },
    }.freeze

    GET_MEMORIES_BY_DATE_REQUEST = {
      date: { param: 'date' },
      before_posted_at: { query: 'beforePostedAt', type: :time },
      before_id: { query: 'beforeId' },
    }.freeze

    def parse_month(value)
      match = /\A(\d{4})-(\d{2})\z/.match(value)
      match && Date.valid_date?(match[1].to_i, match[2].to_i, 1) ? Date.new(match[1].to_i, match[2].to_i, 1) : nil
    end

    def parse_date(value)
      match = /\A(\d{4})-(\d{2})-(\d{2})\z/.match(value)
      date = match&.captures&.map(&:to_i)
      date && Date.valid_date?(*date) ? Date.new(*date) : nil
    end

    def get_memories_handler
      input = bind(GET_MEMORIES_REQUEST)
      start = parse_month(input[:month])
      raise APIError.new(400, 'invalid_memory_period') if start.nil?

      response = memories_json(db, current_session.user_id, start, start >> 1, input[:before_posted_at], input[:before_id])
      blob(200, 'application/json', response)
    end

    def get_memories_by_date_handler
      input = bind(GET_MEMORIES_BY_DATE_REQUEST)
      start = parse_date(input[:date])
      raise APIError.new(400, 'invalid_memory_period') if start.nil?

      response = memories_json(db, current_session.user_id, start, start + 1, input[:before_posted_at], input[:before_id])
      blob(200, 'application/json', response)
    end

    # 同じ月の先頭ページを再表示するときだけ、整形済みの JSON を再利用する。
    # 署名期限と、表示順に並べた ID・各行の更新元トランザクション (xmin) を照合する。
    # プロフィールや反応の変更を検出しつつ、取得行全体をメモリに残さない。
    MemoryPage = Data.define(:exp, :versions, :json)
    MEMORY_PAGES = {}
    MEMORY_PAGES_MUTEX = Mutex.new
    MEMORY_PAGE_LIMIT = 1024

    def memories_json(db, user_id, start, finish, before_at, before_id)
      raise APIError.new(400, 'invalid_pagination') if before_at.nil? != before_id.empty?

      rows = db.select_result(<<~SQL, user_id, start, finish, before_at, before_id)
        SELECT #{POST_COLUMNS}, #{user_columns_as('u', 'author')},
               concat_ws(':', p.id, p.xmin, w.xmin, u.xmin) AS version
        FROM posts p
        JOIN posting_windows w ON w.id = p.posting_window_id
        JOIN users u ON u.id = p.author_id AND u.status = 'active'
        WHERE p.deleted_at IS NULL
        AND p.author_id = $1 AND w.local_date >= $2 AND w.local_date < $3
        AND ($4::timestamptz IS NULL OR (p.posted_at, p.id) < ($4, $5))
        ORDER BY p.posted_at DESC, p.id DESC LIMIT 51
      SQL
      # 全件同じ投稿者。51 件目は次ページの判定にだけ使う。
      return Response.encode_json({ items: [], hasMore: false }) if rows.ntuples.zero?

      # キャッシュが一致すれば、本文・日時・ユーザー情報を Ruby のオブジェクトに変換せずに済む。
      ids = rows.column_values(rows.fnumber('id')).first(50)
      interactions = db.select_result(MEMORY_INTERACTIONS_SQL, Isureal.pg_text_array(ids))
      if before_at.nil? && finish == (start >> 1) && interactions.ntuples <= 100
        key = [user_id, start]
        exp = ImageSignature.current_exp
        versions = rows.column_values(rows.fnumber('version'))
        versions << nil
        versions.concat(interactions.column_values(interactions.fnumber('version')))
        page = MEMORY_PAGES_MUTEX.synchronize { MEMORY_PAGES[key] }
        return page.json if page && page.exp == exp && page.versions == versions
      end

      posts = rows.first(50)
      author = User.from_row(posts.first, 'author').set_image_key
      author_info = relationship_user_response(author)
      items = posts.map do |row|
        post_response(row, author, author: author_info).merge!(realmojis: [], comments: [])
      end
      append_memory_interactions(interactions, items)
      json = Response.encode_json({ items:, hasMore: rows.ntuples > 50 })
      if key && json.bytesize <= 64 * 1024
        page = MemoryPage.new(exp, versions, json.freeze)
        MEMORY_PAGES_MUTEX.synchronize do
          MEMORY_PAGES.delete(key)
          MEMORY_PAGES.shift if MEMORY_PAGES.size >= MEMORY_PAGE_LIMIT
          MEMORY_PAGES[key] = page
        end
      end
      json
    end

    # 反応とコメントはUNION ALL でまとめ、1 回の問い合わせで取得する。
    # 投稿ごとの並びは RealMoji が新しい順、コメントが古い順。
    MEMORY_INTERACTIONS_SQL = <<~SQL
      SELECT i.*, concat_ws(':', i.id, i.rev, u.xmin) AS version,
             u.username, u.display_name, u.profile_image_id, u.bio, u.account_type, u.secret_key_hash
      FROM (
        SELECT r.post_id, r.id, r.created_at, r.image_id, r.reaction_type,
               NULL::text AS body, r.reactor_id AS user_id, 'r' || r.xmin::text AS rev
        FROM realmojis r
        WHERE r.post_id = ANY($1::varchar[]) AND r.replaced_at IS NULL AND r.deleted_at IS NULL
        UNION ALL
        SELECT c.post_id, c.id, c.created_at, NULL, NULL, c.body, c.author_id, 'c' || c.xmin::text
        FROM comments c
        WHERE c.post_id = ANY($1::varchar[]) AND c.deleted_at IS NULL
      ) i JOIN users u ON u.id = i.user_id AND u.status = 'active'
      ORDER BY CASE WHEN i.image_id IS NOT NULL THEN i.created_at END DESC,
               CASE WHEN i.image_id IS NOT NULL THEN i.id END DESC,
               i.created_at, i.id
    SQL

    def append_memory_interactions(interactions, items)
      by_post = items.to_h { |item| [item[:id], item] }
      users = {}
      interactions.each do |row|
        item = by_post.fetch(row[:post_id])
        target = row[:image_id] ? item[:realmojis] : item[:comments]
        next if target.length >= 50

        user = users[row[:user_id]] ||= User.new(
          id: row[:user_id], username: row[:username], display_name: row[:display_name],
          profile_image_id: row[:profile_image_id], bio: row[:bio], account_type: row[:account_type],
          secret_key_hash: row[:secret_key_hash]
        ).set_image_key
        target << (row[:image_id] ? realmoji_response(row, user) : comment_response(row, user))
      end
    end
  end
end
