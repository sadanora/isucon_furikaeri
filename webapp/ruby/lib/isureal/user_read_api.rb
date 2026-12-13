# frozen_string_literal: true

module Isureal
  class App
    SEARCH_USERS_REQUEST = {
      q: { query: 'q' },
      before_username: { query: 'beforeUsername' },
      before_id: { query: 'beforeId' },
    }.freeze

    GET_USER_REQUEST = {
      user_id: { param: 'userId' },
    }.freeze

    @user_directory = UserDirectory.new
    class << self
      attr_reader :user_directory
    end

    def search_users_handler
      input = bind(SEARCH_USERS_REQUEST)
      raise APIError.new(400, 'invalid_relationship') unless valid_user_text?(input[:q], 1, 100)
      raise APIError.new(400, 'invalid_pagination') if input[:before_username].empty? != input[:before_id].empty?

      viewer = current_session.user_id
      # 一覧はプロセス内のもの（UserDirectory）を使い、一致した（最大 51 人の）全項目だけを DB から読む
      query = UserDirectory.normalize(input[:q])
      entries = App.user_directory.candidates(db, query)
      start = 0
      unless input[:before_username].empty?
        cursor = [input[:before_username], input[:before_id]]
        start = entries.bsearch_index { |entry| ([entry.username, entry.id] <=> cursor).positive? } || entries.length
      end
      blocked = get_blocked_user_ids(db, viewer)
      matched = []
      (start...entries.length).each do |index|
        entry = entries[index]
        next if !entry.active || entry.id == viewer
        # username は小文字 ASCII のみ。表示名は一覧更新時に正規化済み。
        next unless entry.username.include?(query) || entry.search_name.include?(query)
        next if blocked[entry.id]

        matched << entry.id
        break if matched.length == 51
      end
      users = {}
      unless matched.empty?
        db.select("SELECT #{USER_COLUMNS.join(', ')} FROM users WHERE id = ANY($1::text[]) AND status='active'", Isureal.pg_text_array(matched))
          .each { |row| users[row[:id]] = row }
      end
      items = []
      matched.each do |id|
        next unless (row = users[id])

        user = User.from_row(row)
        user.set_image_key
        user.bio = '' if user.account_type != 'certified_public'
        items << relationship_user_response(user)
      end
      has_more = items.length > 50
      items = items.first(50) if has_more
      json_response(200, { items:, hasMore: has_more })
    end

    def get_user_handler
      input = bind(GET_USER_REQUEST)
      viewer = current_session.user_id
      user = get_user(db, input[:user_id])
      raise APIError.new(404, 'relationship_not_found') if user.nil?
      raise APIError.new(404, 'relationship_not_found') if blocked?(db, viewer, user.id)

      friends = get_friend_ids(db, viewer)
      user.bio = '' if user.account_type != 'certified_public' && !friends.include?(user.id)
      json_response(200, relationship_user_response(user))
    end

    def relationship_user_response(user)
      {
        id: user.id, username: user.username, displayName: user.display_name,
        profileImageUrl: profile_image_url(user), bio: user.bio, accountType: user.account_type,
      }
    end
  end
end
