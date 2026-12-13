# syntax=docker/dockerfile:1.10
FROM ruby:4.0.9-slim-trixie@sha256:88f0d8f1f2f7829c8c85c5cfee774f7ac936a7ba460e904e8c873b6a7f96c311 AS ruby-build
RUN apt-get update && apt-get install -y --no-install-recommends build-essential libssl-dev && rm -rf /var/lib/apt/lists/*
ENV BUNDLE_WITHOUT=test
WORKDIR /app/ruby
COPY webapp/ruby/Gemfile webapp/ruby/Gemfile.lock ./
RUN bundle install
# 署名計算の C 拡張（webapp/ruby/ext/isureal_sig）
COPY webapp/ruby/ext/isureal_sig /tmp/isureal_sig
RUN cd /tmp/isureal_sig && ruby extconf.rb && make && cp isureal_sig.so /usr/local/lib/isureal_sig.so

FROM node:24.14.1-alpine AS frontend-build
WORKDIR /src
COPY frontend/package.json frontend/package-lock.json ./
RUN npm ci
COPY frontend/ ./
ENV VITE_API_PREFIX=/api
RUN npm run build

FROM ruby:4.0.9-slim-trixie@sha256:88f0d8f1f2f7829c8c85c5cfee774f7ac936a7ba460e904e8c873b6a7f96c311 AS ruby-runtime
RUN apt-get update \
  && apt-get install -y --no-install-recommends ca-certificates curl iproute2 iputils-ping libturbojpeg0 nginx postgresql-client tzdata \
  && rm -rf /var/lib/apt/lists/* /etc/nginx/sites-enabled/default
ENV BUNDLE_WITHOUT=test
WORKDIR /app/ruby
COPY --from=ruby-build /usr/local/bundle /usr/local/bundle
COPY webapp/ruby/Gemfile webapp/ruby/Gemfile.lock webapp/ruby/config.ru ./
COPY webapp/ruby/config ./config
COPY webapp/ruby/lib ./lib
COPY --from=ruby-build /usr/local/lib/isureal_sig.so ./lib/isureal_sig.so
COPY --from=frontend-build /src/dist /usr/share/nginx/html
COPY webapp/sql/init.sh webapp/sql/reset.sql /app/sql/
COPY deploy/dev/nginx.conf /etc/nginx/conf.d/default.conf
COPY deploy/dev/routes.sh deploy/dev/app-entrypoint.sh /usr/local/bin/
COPY deploy/dev/isureal-ruby.sh /usr/local/bin/isureal
RUN chmod +x /usr/local/bin/routes.sh /usr/local/bin/app-entrypoint.sh /usr/local/bin/isureal /app/sql/init.sh
EXPOSE 80
ENTRYPOINT ["app-entrypoint.sh"]

# compose.spinel.yaml でのみビルドする実験用ターゲット。
FROM ruby-build AS spinel-build
RUN apt-get update && apt-get install -y --no-install-recommends git curl libpq-dev libsqlite3-dev pkg-config
WORKDIR /opt
ARG SPINEL_REV=2814693f6e86b5c0427d9e7a0a7464eba462c64f
ARG TEP_REV=b69aebbcbb79dc197f21301ddf5516d8c936a6cd
RUN git init spinel && cd spinel && git fetch --depth 1 https://github.com/matz/spinel.git "$SPINEL_REV" && git checkout FETCH_HEAD \
    && make deps && make -j4
RUN git init tep && cd tep && git fetch --depth 1 https://github.com/OriPekelman/tep.git "$TEP_REV" && git checkout FETCH_HEAD \
    && gem install --no-document spinel_kit -v 0.3.1
COPY webapp/spinel/app.rb ./
RUN SPINEL=/opt/spinel/spinel ruby tep/bin/tep build app.rb -o /opt/isureal-spinel

FROM ruby-runtime AS spinel
COPY --from=spinel-build /opt/isureal-spinel /usr/local/bin/
COPY --chmod=755 webapp/spinel/start.sh /usr/local/bin/start-spinel
COPY webapp/spinel/nginx.conf /etc/nginx/isureal-spinel.conf
RUN sed -i '/^server {/a\  include /etc/nginx/isureal-spinel.conf;' /etc/nginx/conf.d/default.conf \
    && ldd /usr/local/bin/isureal-spinel | grep libpq

# 指定がないときは従来どおり Ruby だけを起動する。
FROM ruby-runtime AS ruby
