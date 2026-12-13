# frozen_string_literal: true

require 'io/wait'
require 'time'

module Isureal
  # Puma ワーカーごとに 1 本のスレッドで SSE 接続を管理する。
  # 投稿期間と通知は同じトランザクションで作られるので、期間が変わったら全員を確認する。
  class NotificationHub
    POLL_INTERVAL = 0.05
    RECHECK_INTERVAL = 5
    BATCH_SIZE = 256
    Subscription = Data.define(:stream, :user_id, :region, :connected_at)

    # 同じユーザーの複数接続も、接続時刻と配列の位置で区別する。
    CHECK = <<~SQL
      SELECT s.pos, u.region AS user_region, n.id, n.posting_window_id, n.region, n.created_at
      FROM unnest($1::varchar[], $2::timestamptz[]) WITH ORDINALITY AS s(user_id, connected_at, pos)
      LEFT JOIN users u ON u.id = s.user_id AND u.status = 'active'
      LEFT JOIN LATERAL (
        SELECT n.id, n.posting_window_id, w.region, n.created_at
        FROM notifications n JOIN posting_windows w ON w.id = n.posting_window_id
        WHERE n.user_id = u.id AND n.created_at > s.connected_at AND w.ended_at IS NULL
        ORDER BY n.created_at, n.id LIMIT 1
      ) n ON true
    SQL

    def initialize(db)
      @db = db
      @mutex = Mutex.new
      @pending = []
    end

    def subscribe(stream, user_id, region, connected_at)
      @mutex.synchronize do
        @pending << Subscription.new(stream, user_id, region, connected_at)
        @worker = Thread.new { watch } unless @worker&.alive?
      end
    end

    private

    def watch
      waiting = []
      last = nil
      deadline = 0
      loop do
        begin
          pending = @mutex.synchronize { @pending.shift(@pending.size) }
          latest = @db.get_value('SELECT max(created_at) FROM posting_windows')
          now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          # 新規接続は登録までに発生した通知も拾う。既存接続は退会・地域移動も定期確認する。
          if latest != last || now >= deadline
            pending.concat(waiting)
            waiting.clear
            last = latest
            deadline = now + RECHECK_INTERVAL
          end
          pending.each_slice(BATCH_SIZE) { |batch| check(batch, waiting) }
        rescue StandardError => e
          Log.error('failed to watch posting windows', e.message)
          pending.each { |sub| close_stream(sub.stream) }
          waiting.each { |sub| close_stream(sub.stream) }
          waiting.clear
          sleep 1
        end
        sleep POLL_INTERVAL
      end
    end

    def check(batch, waiting)
      ids = Isureal.pg_text_array(batch.map(&:user_id))
      times = Isureal.pg_text_array(batch.map { |s| s.connected_at.getutc.iso8601(6) })
      @db.select(CHECK, ids, times).each do |row|
        sub = batch.fetch(row[:pos] - 1)
        waiting << sub if keep_open?(sub, row)
      end
    end

    def keep_open?(sub, row)
      stream = sub.stream
      if row[:user_region] == sub.region && !stream.wait_readable(0)
        return true unless row[:id]

        data = Response.encode_json({
          id: row[:id], postingWindowId: row[:posting_window_id],
          region: row[:region], createdAt: Response.format_time(row[:created_at]),
        }).chomp
        stream.write("data: #{data}\n\n")
      end
      close_stream(stream)
      false
    rescue IOError, SystemCallError
      close_stream(stream)
      false
    end

    def close_stream(stream)
      stream.close
    rescue IOError, SystemCallError
      nil
    end
  end
end
