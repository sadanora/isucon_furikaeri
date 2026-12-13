# frozen_string_literal: true

require 'securerandom'

module Isureal
  FriendRequest = Struct.new(:id, :requester_id, :recipient_id, :status, :created_at, :updated_at, keyword_init: true)

  class App
    def get_friend_request(db, id)
      row = db.get('SELECT id, requester_id, recipient_id, status, created_at, updated_at FROM friend_requests WHERE id=$1', id)
      row && FriendRequest.new(**row)
    end

    # 2人のユーザーの関係を変えるトランザクション。
    # - 両ユーザーの行は FOR KEY SHARE（最も弱い行ロック）でロックする。投稿・ログイン・コメントなどが取る
    #   FOR NO KEY UPDATE とは止め合わない（以前は FOR SHARE で、投稿などと待ち合っていた）。
    #   退会だけは FOR UPDATE を取るので、退会とは従来どおり排他になる（認定は取り消せない一方向の変更なので排他は不要）。
    # - 同じ2人の組み合わせへの操作だけは advisory lock で直列化する（逆向きの申請の同時実行などを防ぐ）。
    # - ロックと「両者が active か」の確認を1回の往復で済ませる（以前は2往復）。
    RELATIONSHIP_LOCK = <<~SQL
      SELECT (SELECT count(*) FROM (
                SELECT id FROM users WHERE id IN ($1, $2) AND status = 'active' ORDER BY id FOR KEY SHARE
              ) u) AS active,
             pg_advisory_xact_lock(hashtextextended('relationship:' || $1 || ':' || $2, 0))
    SQL

    def relationship_transaction(actor, target)
      raise APIError.new(400, 'invalid_relationship') if actor == target || target.to_s.empty?

      low, high = [actor, target].minmax
      db.transaction do |tx|
        raise APIError.new(404, 'relationship_not_found') if tx.get_value!(RELATIONSHIP_LOCK, low, high) != 2

        yield tx
      end
    end

    def blocked?(db, actor, target)
      db.get_value!('SELECT EXISTS(SELECT 1 FROM block_relations WHERE (blocker_id=$1 AND blocked_id=$2) OR (blocker_id=$2 AND blocked_id=$1))', actor, target)
    end

    def require_relationship_change(count, status, code)
      raise APIError.new(status, code) if count.zero?
    end
  end
end
