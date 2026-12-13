# frozen_string_literal: true

require 'securerandom'

module Isureal
  class App
    CREATE_FRIEND_REQUEST_REQUEST = {
      recipient_id: { json: 'recipientId' },
    }.freeze

    TRANSITION_FRIEND_REQUEST_REQUEST = {
      request_id: { param: 'requestId' },
      action: { param: 'action' },
    }.freeze

    FRIEND_REQUEST_TRANSITIONS = {
      'accept' => 'accepted',
      'reject' => 'rejected',
      'cancel' => 'cancelled',
    }.freeze

    FRIEND_REQUEST_COLUMNS = 'id, requester_id, recipient_id, status, created_at, updated_at'

    # ペアのロック取得後、別の文で最新の状態を確認する。逆向きの申請は自動承認する。
    CREATE_FRIEND_REQUEST_SQL = <<~SQL
      WITH allowed AS (
        SELECT 1 WHERE NOT EXISTS (
          SELECT 1 FROM block_relations
          WHERE (blocker_id = $1 AND blocked_id = $2) OR (blocker_id = $2 AND blocked_id = $1)
        ) AND NOT EXISTS (
          SELECT 1 FROM friendships WHERE user_low_id = $3 AND user_high_id = $4
        )
      ), pending AS (
        SELECT id, requester_id FROM friend_requests
        WHERE status = 'pending' AND ((requester_id = $1 AND recipient_id = $2) OR (requester_id = $2 AND recipient_id = $1))
        LIMIT 1
      ), created AS (
        INSERT INTO friend_requests (#{FRIEND_REQUEST_COLUMNS})
        SELECT $5, $1, $2, 'pending', clock_timestamp(), clock_timestamp()
        FROM allowed WHERE NOT EXISTS (SELECT 1 FROM pending)
        RETURNING #{FRIEND_REQUEST_COLUMNS}
      ), accepted AS (
        UPDATE friend_requests SET status = 'accepted', updated_at = clock_timestamp()
        WHERE id = (SELECT id FROM pending WHERE requester_id = $2) AND EXISTS (SELECT 1 FROM allowed)
        RETURNING #{FRIEND_REQUEST_COLUMNS}
      ), linked AS (
        INSERT INTO friendships (id, user_low_id, user_high_id, source_request_id)
        SELECT gen_random_uuid()::text, $3, $4, id FROM accepted
      )
      SELECT * FROM created UNION ALL SELECT * FROM accepted
    SQL

    # pending から遷移した行だけを友達登録の対象にする。ブロック中の承認は 409。
    TRANSITION_FRIEND_REQUEST_SQL = <<~SQL
      WITH pending AS (
        SELECT id, EXISTS (
          SELECT 1 FROM block_relations
          WHERE (blocker_id = $3 AND blocked_id = $4) OR (blocker_id = $4 AND blocked_id = $3)
        ) AS blocked
        FROM friend_requests WHERE id = $1 AND status = 'pending'
      ), changed AS (
        UPDATE friend_requests SET status = $2, updated_at = clock_timestamp()
        WHERE id = (SELECT id FROM pending WHERE $2 <> 'accepted' OR NOT blocked)
        RETURNING #{FRIEND_REQUEST_COLUMNS}
      ), linked AS (
        INSERT INTO friendships (id, user_low_id, user_high_id, source_request_id)
        SELECT gen_random_uuid()::text, $3, $4, id FROM changed WHERE status = 'accepted'
      )
      SELECT changed.* FROM pending LEFT JOIN changed ON changed.id = pending.id
    SQL

    def friend_request_response(request)
      { relationId: request.id, status: request.status, updatedAt: Response.format_time(request.updated_at) }
    end

    def create_friend_request_handler
      input = bind(CREATE_FRIEND_REQUEST_REQUEST)
      actor = current_session.user_id
      recipient_id = input[:recipient_id]
      raise APIError.new(400, 'invalid_relationship') if actor == recipient_id || recipient_id.to_s.empty?

      low, high = [actor, recipient_id].minmax
      row = db.with { |conn| conn.create_friend_request(actor, recipient_id, low, high) }
      raise APIError.new(409, 'relationship_conflict') unless row

      request = FriendRequest.new(**row)
      json_response(201, friend_request_response(request))
    end

    def transition_friend_request_handler
      input = bind(TRANSITION_FRIEND_REQUEST_REQUEST)
      status = FRIEND_REQUEST_TRANSITIONS[input[:action]]
      raise APIError.new(403, 'relationship_action_forbidden') if status.nil?

      actor = current_session.user_id
      request = get_friend_request(db, input[:request_id])
      raise APIError.new(404, 'relationship_not_found') if request.nil?
      if (status == 'cancelled' && actor != request.requester_id) || (status != 'cancelled' && actor != request.recipient_id)
        raise APIError.new(403, 'relationship_action_forbidden')
      end

      low, high = [request.requester_id, request.recipient_id].minmax
      row = db.with { |conn| conn.transition_friend_request(request.id, status, low, high) }
      raise APIError.new(403, 'relationship_action_forbidden') unless row
      raise APIError.new(409, 'relationship_conflict') unless row[:id]

      request = FriendRequest.new(**row)
      json_response(200, friend_request_response(request))
    end
  end

  class Connection
    # トランザクションとロックを DB 内で完結させる。ロック待ち後に最新の状態を
    # 読むため、VOLATILE 関数内でロックと更新を別々の文として実行する。
    INSTALL_FRIEND_FUNCTIONS = <<~SQL
      CREATE FUNCTION pg_temp.lock_friend_pair(text, text)
      RETURNS void LANGUAGE plpgsql VOLATILE AS $$
      DECLARE
        active_count bigint;
      BEGIN
        SELECT active INTO active_count FROM (#{App::RELATIONSHIP_LOCK}) pair;
        IF active_count <> 2 THEN
          RAISE NO_DATA_FOUND;
        END IF;
      END;
      $$;

      CREATE FUNCTION pg_temp.create_friend_request(text, text, text, text, text)
      RETURNS SETOF friend_requests LANGUAGE plpgsql VOLATILE AS $$
      BEGIN
        PERFORM pg_temp.lock_friend_pair($3, $4);
        RETURN QUERY #{App::CREATE_FRIEND_REQUEST_SQL};
      END;
      $$;

      CREATE FUNCTION pg_temp.transition_friend_request(text, text, text, text)
      RETURNS SETOF friend_requests LANGUAGE plpgsql VOLATILE AS $$
      BEGIN
        PERFORM pg_temp.lock_friend_pair($3, $4);
        RETURN QUERY #{App::TRANSITION_FRIEND_REQUEST_SQL};
      END;
      $$;
    SQL

    def create_friend_request(actor, recipient, low, high)
      install_friend_functions
      get('SELECT * FROM pg_temp.create_friend_request($1,$2,$3,$4,$5)', actor, recipient, low, high, SecureRandom.uuid)
    rescue PG::NoDataFound
      raise APIError.new(404, 'relationship_not_found')
    end

    def transition_friend_request(id, status, low, high)
      install_friend_functions
      get('SELECT * FROM pg_temp.transition_friend_request($1,$2,$3,$4)', id, status, low, high)
    rescue PG::NoDataFound
      raise APIError.new(404, 'relationship_not_found')
    end

    private

    def install_friend_functions
      return if @friend_functions_installed

      @raw.exec(INSTALL_FRIEND_FUNCTIONS)
      @friend_functions_installed = true
    end
  end
end
