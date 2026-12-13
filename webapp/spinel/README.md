# Spinel でユーザー取得を処理する

ローカルの Docker Compose で、3 地域の nginx が `GET /api/me` を Spinel でコンパイルした Tep アプリに転送する。Ruby 版も同じコンテナで動作し、ログインや `PATCH /api/me` など残りの処理を担当する。

## 起動と切り戻し

通常の開発環境を起動した状態で、リポジトリのルートから実行する。初回ビルドは GitHub から Dockerfile で指定したリビジョンの Spinel と Tep を取得する。

```sh
docker compose -f compose.yaml -f compose.override.yaml -f compose.spinel.yaml \
  up -d --build --wait --no-deps app-asia app-europe app-america

docker compose exec -T app-asia curl -i http://127.0.0.1/api/me
```

未認証の場合は 401 と `X-Isureal-Runtime: spinel` が返る。コンテナ内の `http://127.0.0.1:8082/healthz` は Spinel から DB への接続を確認する。

Ruby 版に戻すには次を実行する。

```sh
ISUREAL_WEBAPP_LANGUAGE=ruby docker compose up -d --build --wait --no-deps app-asia app-europe app-america
```

## 移植範囲と制約

- Spinel は 1 ワーカーで DB 接続プールのサイズは 4。Tep の初期化時に空の接続文字列でアプリ DB に接続するのを防ぐため、起動スクリプトで既定のソケットを無効にし、アプリの接続だけホストを明示する。
- プロフィール画像の署名が未計算のときは 503 を返す。nginx は 500、502、503、504 を受けると Ruby 版で再処理する。この場合、上記の Spinel ヘッダーは付かない。
- Spinel が処理したリクエストは Ruby のミドルウェアを通らない。認証、IP 制限、地域判定、レスポンス項目や画像署名の有効期限を変更するときは両実装を確認する。
