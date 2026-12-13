# frozen_string_literal: true

require 'digest'
require 'securerandom'

module Isureal
  Session = Struct.new(:region, :token, :user_id, :token_hash, :created_at, keyword_init: true)

  class App
    def current_session = env['isureal.session']

    def session_from_header
      auth_header = env['HTTP_AUTHORIZATION']
      return nil if auth_header.nil? || auth_header.empty?

      unless auth_header.start_with?('Bearer ')
        Log.warn('Invalid authorization header format(not started with Bearer)')
        raise APIError.new(401, 'invalid_session')
      end

      token = auth_header.delete_prefix('Bearer ')
      token_hash = Digest::SHA256.hexdigest(token)
      cache = Isureal.session_cache
      if cache
        cached = cache.fetch(token_hash)
        return cached if cached

        generation = cache.generation
      end
      row = db.get(<<~SQL, token_hash)
        SELECT s.user_id, s.token_hash, s.created_at, u.region
        FROM login_sessions s JOIN users u ON u.id = s.user_id
        WHERE s.token_hash = $1
          AND s.active = true AND u.status = 'active'
      SQL
      return nil if row.nil?

      session = Session.new(**row).freeze
      # 自分のリージョンのセッションだけを入れる。リージョンを変えたユーザーは、元のリージョンのサーバ
      # （変更を処理したサーバ）ではその場で消され、移った先のサーバにはもともと入っていない
      cache&.store(session, generation) if session.region == config.region
      session
    end

    def session_middleware(auth_required)
      session = session_from_header
      raise APIError.new(401, 'invalid_session') if session.nil? && auth_required

      env['isureal.session'] = session
      yield
    end

    def invalidate_login_session(user_id, token_hash)
      # 再ログインと競合しても、ログアウト対象のトークンだけを無効にする。
      db.exec(<<~SQL, user_id, token_hash)
        UPDATE login_sessions
        SET active = false, invalidated_at = clock_timestamp(), reason = 'logout'
        WHERE user_id = $1 AND active = true AND token_hash = $2
      SQL
      Isureal.session_cache&.invalidated_here(user_id)
    end
  end

  class Connection
    # 接続専用の関数で認証からセッション作成までを 1 往復で行う。
    # 同時ログイン時は先行トランザクションのコミット後に作られたセッションも
    # 無効化できるよう、ロックと UPDATE を VOLATILE 関数内の別の文にする。
    INSTALL_LOGIN_FUNCTION = <<~SQL
      CREATE FUNCTION pg_temp.isureal_login(p_name text, p_secret_hash text, p_token_hash text)
      RETURNS SETOF users LANGUAGE plpgsql VOLATILE AS $$
      DECLARE
        account users%ROWTYPE;
      BEGIN
        SELECT * INTO account FROM users
        WHERE username = p_name AND secret_key_hash = p_secret_hash AND status = 'active'
        FOR NO KEY UPDATE;
        IF NOT FOUND THEN
          RETURN;
        END IF;

        UPDATE login_sessions
        SET active = false, invalidated_at = clock_timestamp(), reason = 'replaced'
        WHERE user_id = account.id AND active;
        INSERT INTO login_sessions (id, user_id, token_hash)
        VALUES (gen_random_uuid()::text, account.id, p_token_hash);
        RETURN NEXT account;
      END;
      $$
    SQL

    def login(username, secret_hash, token_hash)
      unless @login_function_installed
        @raw.exec(INSTALL_LOGIN_FUNCTION)
        @login_function_installed = true
      end

      get(<<~SQL, username, secret_hash, token_hash)
        SELECT id, username, display_name, bio, region, account_type, status
        FROM pg_temp.isureal_login($1, $2, $3)
      SQL
    end
  end
end
