# frozen_string_literal: true

require 'openssl'

module Isureal
  class App
    GET_IMAGE_REQUEST = {
      image_id: { param: 'imageId' },
      exp: { query: 'exp' },
      sig: { query: 'sig' },
    }.freeze

    INT64_RANGE = (-(2**63)...(2**63))

    def parse_image_exp(value)
      return nil unless value.match?(/\A[+-]?\d+\z/)

      exp = value.to_i
      exp.to_s == value && INT64_RANGE.cover?(exp) ? exp : nil
    end

    CachedImage = Struct.new(:owner_user_id, :key, :media_type, :data)
    IMAGE_CACHE_LIMIT = 50_000
    IMAGE_CACHE_BYTES = 64 * 1024 * 1024
    @image_bytes = 0
    @image_cache = {}
    @image_cache_mutex = Mutex.new
    class << self
      attr_reader :image_cache, :image_cache_mutex
    end

    IMAGE_LIVE_SQL = <<~SQL
      SELECT true FROM users u
      WHERE u.id = $2 AND u.status = 'active' AND (
        u.profile_image_id = $1
        OR EXISTS (
          SELECT 1 FROM posts p
          WHERE p.image_id = $1 AND p.author_id = u.id AND p.deleted_at IS NULL
        )
        OR EXISTS (
          SELECT 1 FROM realmojis r
          JOIN posts p ON p.id = r.post_id AND p.deleted_at IS NULL
          JOIN users author ON author.id = p.author_id AND author.status = 'active'
          WHERE r.image_id = $1 AND r.reactor_id = u.id AND r.replaced_at IS NULL AND r.deleted_at IS NULL
        )
      )
    SQL

    def cached_image(image_id)
      cache = App.image_cache
      image = cache[image_id]
      return image if image

      # 読み込み前の画像はほとんどが走行中に作られたものなので、まず直近の分割だけを探す
      # （ID だけで探すと月ごとの分割を全部見るため）
      row = db.get(<<~SQL, image_id) || db.get(<<~SQL2, image_id)
        SELECT i.owner_user_id, i.media_type, i.data, u.secret_key_hash
        FROM image_objects i JOIN users u ON u.id = i.owner_user_id
        WHERE i.id = $1 AND i.created_at > now() - interval '2 days'
      SQL
        SELECT i.owner_user_id, i.media_type, i.data, u.secret_key_hash
        FROM image_objects i JOIN users u ON u.id = i.owner_user_id
        WHERE i.id = $1
      SQL2
      return nil if row.nil?

      image = CachedImage.new(row[:owner_user_id], ImageSignature.signing_key(row[:secret_key_hash]), row[:media_type], row[:data]).freeze
      App.store_cached_image(image_id, image)
    end

    def self.store_cached_image(image_id, image)
      image_cache_mutex.synchronize do
        return image if image.data.bytesize > IMAGE_CACHE_BYTES
        return image_cache[image_id] if image_cache.key?(image_id)

        # 読み込み順に必要な分だけ追い出し、上限到達時の全消去を避ける。
        while image_cache.size >= IMAGE_CACHE_LIMIT || @image_bytes + image.data.bytesize > IMAGE_CACHE_BYTES
          _, oldest = image_cache.shift
          @image_bytes -= oldest.data.bytesize
        end
        @image_bytes += image.data.bytesize
        image_cache[image_id] = image
      end
    end

    # IPBanFilter、ActionLog、AbuseGuard の内側で、発行済み URL の画像を直接返す。
    # 不一致や期限切れは通常のハンドラへ送り、署名エラーの判定と記録を共通化する。
    def issued_image_response(env)
      return if env['HTTP_TRANSFER_ENCODING'] || env['CONTENT_LENGTH'].to_i != 0

      path = env['PATH_INFO']
      id = path[%r{\A/api/images/([a-zA-Z0-9_-]+)\z}, 1]
      return unless id

      image = App.image_cache[id]
      return unless image

      exp = ImageSignature.issued_expiry(id, image.key, "#{path}?#{env['QUERY_STRING']}")
      return unless exp && exp > Time.now.to_i
      return unless db.get_value(IMAGE_LIVE_SQL, id, image.owner_user_id)
      return if exp <= Time.now.to_i

      env['sinatra.route'] = 'GET /api/images/:imageId'
      headers = { 'cache-control' => 'no-store', 'content-type' => image.media_type,
                  'content-length' => image.data.bytesize.to_s }
      [200, headers, [image.data]]
    end

    # 自分で発行した形式の URL は分割・URL デコードを省く。
    # 重複、順序違い、エスケープ、本文付きの要求は従来の構文解析で扱う。
    def image_request
      if request_body.empty? && (match = /\Aexp=([0-9]+)&sig=([A-Za-z0-9_-]{43})\z/.match(request.query_string))
        return { image_id: params['imageId'], exp: match[1], sig: match[2] }
      end

      input = begin
        bind(GET_IMAGE_REQUEST)
      rescue HTTPError
        raise APIError.new(403, 'image_forbidden')
      end
      query, error = parsed_query
      if error || query.fetch('exp', []).length != 1 || query.fetch('sig', []).length != 1
        raise APIError.new(403, 'image_forbidden')
      end

      input
    end

    def get_image_handler
      headers['cache-control'] = 'no-store'
      input = image_request
      exp = parse_image_exp(input[:exp])
      raise APIError.new(403, 'image_forbidden') if exp.nil? || exp <= Time.now.to_i

      sig = ImageSignature.decode(input[:sig])
      raise APIError.new(403, 'image_forbidden') if sig.nil? || sig.bytesize != 32

      # 画像の中身・持ち主・持ち主の鍵は変わらないので、プロセス内にキャッシュする。
      # 先読み前やキャッシュから追い出された画像は DB から取得する。
      image = cached_image(input[:image_id])
      raise APIError.new(403, 'image_forbidden') if image.nil?

      unless OpenSSL.fixed_length_secure_compare(sig, ImageSignature.cached_signature(image.key, input[:image_id], exp))
        env['isureal.abuse'] = 'invalid_signature'
        raise APIError.new(403, 'image_forbidden')
      end

      # 削除状態は毎回確認する（即時反映も5秒以内の許容範囲に含まれる）。画像の中身は読まず、
      # パーティション分割された image_objects も引かない
      live = db.get_value(IMAGE_LIVE_SQL, input[:image_id], image.owner_user_id)
      raise APIError.new(403, 'image_forbidden') unless live
      raise APIError.new(403, 'image_forbidden') if exp <= Time.now.to_i

      blob(200, image.media_type, image.data)
    end
  end
end
