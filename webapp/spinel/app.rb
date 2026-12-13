# frozen_string_literal: true

require "tep"
require "tep/pg"

module SessionDigest
  ffi_func :sp_crypto_sha256_hex, [:str], :str
end

# Tep の型推論用の空接続が本物の DB で動かないよう、アプリ接続だけホストを指定する。
DB = PG::Pool.new("connect_timeout=3 host=" + ENV["ISUREAL_DB_HOST"], 4)
REGION = ENV["ISUREAL_REGION"]

# 署名の事前計算が終わっていない画像は Ruby 側に処理を戻す。
ME_SQL = "
  SELECT CASE
    WHEN banned THEN 403
    WHEN u.id IS NULL THEN 401
    WHEN u.region <> $2 THEN 403
    WHEN u.profile_image_id IS NOT NULL AND sig.sig IS NULL THEN 503
    ELSE 200 END AS status,
    json_build_object('id', u.id, 'username', u.username, 'displayName', u.display_name,
      'bio', u.bio, 'region', u.region, 'accountType', u.account_type, 'status', u.status,
      'profileImageUrl', '/api/images/' || u.profile_image_id || '?exp=' || sig.exp || '&sig=' || sig.sig)::text,
    banned
  FROM (SELECT EXISTS (SELECT 1 FROM ip_bans WHERE ip = $3 AND banned_until > now()) AS banned) AS client
  LEFT JOIN login_sessions s ON s.token_hash = $1 AND s.active
  LEFT JOIN users u ON u.id = s.user_id AND u.status = 'active'
  LEFT JOIN image_signatures sig ON sig.image_id = u.profile_image_id
    AND sig.exp = (floor(extract(epoch FROM now()) / 3600) * 3600 + 86400)::bigint
"

get '/healthz' do
  health = "unavailable"
  DB.with do |conn|
    if conn.connected?
      result = conn.exec("SELECT 1")
      health = "ok" if result.ok?
      result.clear
    end
  end
  res.set_status(503) if health != "ok"
  health
end

get '/api/me' do
  res.headers["Content-Type"] = "application/json"
  auth = req.req_headers["authorization"]
  auth = "" if auth.nil?
  ip = req.req_headers["x-client-ip"]
  ip = "" if ip.nil?
  token_hash = ""
  if auth.length > 7 && auth[0, 7] == "Bearer "
    token_hash = SessionDigest.sp_crypto_sha256_hex(auth[7, auth.length - 7])
  end
  status_code = 503
  payload = '{"error":"unavailable"}'
  DB.with do |conn|
    result = conn.exec_params(ME_SQL, [token_hash, REGION, ip])
    if result.ok? && result.ntuples == 1
      status_code = result.getvalue(0, 0).to_i
      if status_code == 200
        payload = result.getvalue(0, 1)
      elsif status_code == 401
        payload = '{"error":"invalid_session"}'
      elsif status_code == 403
        payload = result.getvalue(0, 2) == "t" ? '{"error":"ip_banned"}' : '{"error":"region_mismatch"}'
      end
    end
    result.clear
  end
  res.set_status(status_code)
  payload + "\n"
end
