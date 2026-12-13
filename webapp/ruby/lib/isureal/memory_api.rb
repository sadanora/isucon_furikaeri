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

      response = list_memories(db, current_session.user_id, start, start >> 1, input[:before_posted_at], input[:before_id])
      json_response(200, response)
    end

    def get_memories_by_date_handler
      input = bind(GET_MEMORIES_BY_DATE_REQUEST)
      start = parse_date(input[:date])
      raise APIError.new(400, 'invalid_memory_period') if start.nil?

      response = list_memories(db, current_session.user_id, start, start + 1, input[:before_posted_at], input[:before_id])
      json_response(200, response)
    end

    def list_memories(db, user_id, start, finish, before_at, before_id)
      raise APIError.new(400, 'invalid_pagination') if before_at.nil? != before_id.empty?

      rows = db.select(<<~SQL, user_id, start, finish, before_at, before_id)
        SELECT #{POST_COLUMNS}, #{user_columns_as('u', 'author')}
        FROM posts p
        JOIN posting_windows w ON w.id = p.posting_window_id
        JOIN users u ON u.id = p.author_id AND u.status = 'active'
        WHERE p.deleted_at IS NULL
        AND p.author_id = $1 AND w.local_date >= $2 AND w.local_date < $3
        AND ($4::timestamptz IS NULL OR (p.posted_at, p.id) < ($4, $5))
        ORDER BY p.posted_at DESC, p.id DESC LIMIT 51
      SQL
      # 全件同じ投稿者。51 件目は次ページの判定にだけ使う。
      return { items: [], hasMore: false } if rows.empty?

      author = User.from_row(rows.first, 'author').set_image_key
      author_info = relationship_user_response(author)
      items = rows.first(50).map do |row|
        post_response(row, author, author: author_info).merge!(realmojis: [], comments: [])
      end
      load_memory_interactions(db, items)
      { items:, hasMore: rows.length > 50 }
    end

    # 反応とコメントはUNION ALL でまとめ、1 回の問い合わせで取得する。
    # 投稿ごとの並びは RealMoji が新しい順、コメントが古い順。
    MEMORY_INTERACTIONS_SQL = <<~SQL
      SELECT i.*, u.username, u.display_name, u.profile_image_id, u.bio, u.account_type, u.secret_key_hash
      FROM (
        SELECT r.post_id, r.id, r.created_at, r.image_id, r.reaction_type,
               NULL::text AS body, r.reactor_id AS user_id
        FROM realmojis r
        WHERE r.post_id = ANY($1::varchar[]) AND r.replaced_at IS NULL AND r.deleted_at IS NULL
        UNION ALL
        SELECT c.post_id, c.id, c.created_at, NULL, NULL, c.body, c.author_id
        FROM comments c
        WHERE c.post_id = ANY($1::varchar[]) AND c.deleted_at IS NULL
      ) i JOIN users u ON u.id = i.user_id AND u.status = 'active'
      ORDER BY CASE WHEN i.image_id IS NOT NULL THEN i.created_at END DESC,
               CASE WHEN i.image_id IS NOT NULL THEN i.id END DESC,
               i.created_at, i.id
    SQL

    def load_memory_interactions(db, items)
      by_post = items.to_h { |item| [item[:id], item] }
      users = {}
      db.select(MEMORY_INTERACTIONS_SQL, Isureal.pg_text_array(by_post.keys)).each do |row|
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
