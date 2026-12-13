#!/bin/bash
set -euo pipefail
routes.sh

# 転送の設定。ISUREAL_OFFLOAD_MEMORIES / ISUREAL_OFFLOAD_EXPORT に転送先（http://<サーバの IP>）があれば、
# Memories・エクスポートをそのサーバへ送る。転送先がリージョンの一致を確かめないよう、
# 共有の合言葉（ISUREAL_OFFLOAD_SECRET）を付ける
mkdir -p /etc/nginx/isureal-offload /etc/nginx/isureal-http.d
rm -f /etc/nginx/isureal-offload/*.conf /etc/nginx/isureal-http.d/10-isureal-offload.conf
offload() {
  local name=$1 target=$2 location=$3
  [ -n "$target" ] && [ -n "${ISUREAL_OFFLOAD_SECRET:-}" ] || return 0
  printf 'upstream offload_%s {\n  server %s;\n  keepalive 32;\n}\n' "$name" "${target#http://}" \
    >>/etc/nginx/isureal-http.d/10-isureal-offload.conf
  printf '%s\n' \
    "location ${location} {" \
    "  proxy_pass http://offload_${name};" \
    '  proxy_http_version 1.1;' \
    '  proxy_set_header Connection "";' \
    '  proxy_set_header Host $host;' \
    "  proxy_set_header X-Isureal-Offload ${ISUREAL_OFFLOAD_SECRET};" \
    '  proxy_read_timeout 60s;' \
    '}' >/etc/nginx/isureal-offload/${name}.conf
}
offload memories "${ISUREAL_OFFLOAD_MEMORIES:-}" '^~ /api/memories'
offload export "${ISUREAL_OFFLOAD_EXPORT:-}" '= /api/me/export'
isureal &
api_pid=$!
# 管理者 API（投稿期間を開くなど）専用の Puma。一般ユーザーの行列に並ばないよう別プロセスで受ける。
# 投稿期間を開く要求の送信時刻からゲート通過時間が測られるため、ここが遅れると全員の通過が遅れる
ISUREAL_PORT=8081 ISUREAL_WORKERS=0 ISUREAL_THREADS=4 ISUREAL_DB_POOL_SIZE=4 ISUREAL_STACKPROF=0 ISUREAL_PRELOAD_IMAGES=0 isureal &
admin_pid=$!
extra_pids=()
if [ -x /usr/local/bin/start-spinel ]; then
  /usr/local/bin/start-spinel &
  extra_pids+=("$!")
fi
nginx -g 'daemon off;' &
nginx_pid=$!
cleanup() {
  trap - EXIT TERM INT
  kill -TERM "$api_pid" "$admin_pid" "$nginx_pid" "${extra_pids[@]}" 2>/dev/null || true
  wait "$api_pid" "$admin_pid" "$nginx_pid" "${extra_pids[@]}" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 0' TERM INT
wait -n "$api_pid" "$admin_pid" "$nginx_pid" "${extra_pids[@]}"
