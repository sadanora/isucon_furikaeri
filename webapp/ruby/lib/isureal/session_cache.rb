# frozen_string_literal: true

require 'pg'

module Isureal
  # ログインセッションの確認（全リクエストで 1 回、DB に 1 往復）をプロセス内にキャッシュする。
  #
  # 無効化の伝え方:
  # - DB のトリガーが、セッションが無効になったとき（ログアウト・再ログイン）と、ユーザーの状態・リージョンが
  #   変わったときに NOTIFY session_invalidation（ペイロードはユーザー ID）を出す。初期化では '*'（全部）を出す
  # - 各プロセスは専用の接続で LISTEN し、届いたらそのユーザーの項目を消す（コミットと同時に届く）
  # - 変更を処理したプロセスは、応答を返す前に共有メモリ上のファイル（INVALIDATION_LOG）にユーザー ID を追記する。
  #   同じサーバのプロセスは、キャッシュを引く前に毎回このファイルの大きさを確かめ、増えていれば読んで消す。
  #   通知は海外のサーバには 50ms 遅れて届くので、同じサーバのワーカー間はこちらで確実に伝える
  # - DB を読んでいる間に無効化があれば、読んだ結果は入れない（世代 @generation で判定）
  # - LISTEN の接続が切れている間はキャッシュを使わない
  class SessionCache
    TTL = 30
    CHANNEL = 'session_invalidation'
    INVALIDATION_LOG = ENV.fetch('ISUREAL_SESSION_INVALIDATION_LOG', '/dev/shm/isureal-session-invalidations')

    def initialize(config, invalidation_log: INVALIDATION_LOG)
      @invalidation_log = invalidation_log
      @config = config
      @mutex = Mutex.new
      @log_mutex = Mutex.new
      @by_token = {}
      @by_user = Hash.new { |h, k| h[k] = [] }
      @generation = 0
      @ready = false
      @pid = nil
    end

    attr_reader :generation

    def fetch(token_hash)
      return nil unless @ready

      sync_invalidation_log

      entry = @by_token[token_hash]
      return nil if entry.nil? || entry[1] < monotonic_now

      entry[0]
    end

    # generation は DB を読む前の値。その後に無効化があれば入れない
    def store(session, generation)
      @mutex.synchronize do
        return if !@ready || generation != @generation

        @by_token[session.token_hash] = [session, monotonic_now + TTL]
        @by_user[session.user_id] << session.token_hash
      end
    end

    # このプロセスで無効化した。同じサーバのほかのプロセスにも、応答を返す前に伝える
    def invalidated_here(user_id)
      File.open(@invalidation_log, File::WRONLY | File::APPEND | File::CREAT, 0o666) { |f| f.write("#{user_id}\n") }
      invalidate_user(user_id)
    rescue SystemCallError => e
      Log.error('failed to write session invalidation log', e.message)
      @ready = false
      clear
    end

    def invalidate_user(user_id)
      @mutex.synchronize do
        @generation += 1
        (@by_user.delete(user_id) || []).each { |token_hash| @by_token.delete(token_hash) }
      end
    end

    def clear
      @mutex.synchronize do
        @generation += 1
        @by_token = {}
        @by_user = Hash.new { |h, k| h[k] = [] }
      end
    end

    # Puma のワーカーごと（fork 後のプロセスごと）に LISTEN のスレッドを起こす
    def ensure_started
      return if @pid == Process.pid

      @mutex.synchronize do
        return if @pid == Process.pid

        @pid = Process.pid
        @ready = false
        @log_pos = File.exist?(@invalidation_log) ? File.size(@invalidation_log) : 0
        Thread.new { listen_loop }
      end
    end

    private

    # 同じサーバのほかのプロセスが追記した無効化を読んで消す
    def sync_invalidation_log
      size = File.size?(@invalidation_log) || 0
      return if size <= @log_pos

      # 待機中に別スレッドが処理した分を再確認し、無効化が完了してから位置を進める。
      @log_mutex.synchronize do
        return if size <= @log_pos

        data = File.open(@invalidation_log, 'rb') { |f| f.seek(@log_pos); f.read(size - @log_pos) }
        complete = data.rindex("\n")
        return if complete.nil?

        data[0..complete].split("\n").each { |user_id| invalidate_user(user_id) unless user_id.empty? }
        @log_pos += complete + 1
      end
    rescue SystemCallError => e
      Log.error('failed to read session invalidation log', e.message)
      @ready = false
      clear
    end

    def listen_loop
      loop do
        conn = nil
        begin
          conn = PG.connect(**@config.database_options)
          conn.exec("LISTEN #{CHANNEL}")
          clear
          @ready = true
          loop do
            conn.wait_for_notify(30) do |_channel, _pid, payload|
              payload == '*' ? clear : invalidate_user(payload)
            end
          end
        rescue StandardError => e
          @ready = false
          clear
          Log.error('session cache listener failed', e.message)
          sleep 1
        ensure
          conn&.close
        end
      end
    end

    def monotonic_now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
