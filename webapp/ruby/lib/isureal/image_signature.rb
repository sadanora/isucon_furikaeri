# frozen_string_literal: true

require 'openssl'

# 署名計算の C 拡張（ext/isureal_sig、Ruby 版の約 33 倍速く、計算中は GVL を手放す）。
# ビルドされていなければ Ruby 版で計算する
begin
  require_relative '../isureal_sig'
rescue LoadError
  nil
end

module Isureal
  module ImageSignature
    IMAGE_URL_LIFETIME = 24 * 60 * 60
    IMAGE_SIGNATURE_ITERATIONS = 1000
    # exp をこの秒数単位に切り捨てる。同じ画像なら 1 時間は同じ URL・同じ署名になり、
    # キャッシュと事前計算（SignatureStore）が効く。
    # exp は常に「23 時間後〜24 時間後」で、仕様（現在より後で 24 時間以内）を満たす
    IMAGE_URL_EXP_GRANULARITY = 60 * 60
    # 署名（HMAC-SHA256 を 1000 回重ねる、1 回約 8ms）のキャッシュ。プロセスごとに持ち、
    # 2 世代（current / previous）で古いものから捨てる
    SIGNATURE_CACHE_LIMIT = 50_000
    @signature_cache_mutex = Mutex.new
    @signature_cache_current = {}
    @signature_cache_previous = {}
    # 事前計算された署名（exp => { 画像 ID => 署名 }）。SignatureStore が DB から読み込んで入れる
    @precomputed = {}
    @signed_urls = {}

    module_function

    def signing_key(secret_key_hash)
      raise ArgumentError, 'invalid image signing key' unless secret_key_hash.is_a?(String) && secret_key_hash.match?(/\A\h{64}\z/)

      [secret_key_hash].pack('H*')
    end

    def current_exp(now = Time.now.to_i)
      (now + IMAGE_URL_LIFETIME) / IMAGE_URL_EXP_GRANULARITY * IMAGE_URL_EXP_GRANULARITY
    end

    def store_precomputed(exp, image_id, sig)
      (@precomputed[exp] ||= {})[image_id] = sig
    end

    def prune_precomputed(now)
      @precomputed.delete_if { |exp, _| exp <= now }
    end

    # signature と同じ値を返す。事前計算されていればそれを、(鍵, 画像, 期限) が同じなら前回の結果を使う。
    # 画像の持ち主と持ち主の鍵は変わらないので、事前計算の署名は (画像, 期限) だけで引いてよい
    def cached_signature(key, image_id, exp)
      precomputed = @precomputed[exp]&.[](image_id)
      return precomputed if precomputed

      cache_key = "#{exp}:#{image_id}:".b << key
      cached = @signature_cache_mutex.synchronize do
        @signature_cache_current[cache_key] ||
          ((value = @signature_cache_previous[cache_key]) && (@signature_cache_current[cache_key] = value))
      end
      return cached if cached

      value = signature(key, image_id, exp)
      @signature_cache_mutex.synchronize do
        if @signature_cache_current.size >= SIGNATURE_CACHE_LIMIT
          @signature_cache_previous = @signature_cache_current
          @signature_cache_current = {}
        end
        @signature_cache_current[cache_key] = value
      end
      value
    end

    def signature(key, image_id, exp)
      value = "#{exp}:#{image_id}".b
      return SigExt.iterated_hmac(key, value, IMAGE_SIGNATURE_ITERATIONS) if defined?(SigExt)

      mac = OpenSSL::HMAC.new(key, 'SHA256')
      IMAGE_SIGNATURE_ITERATIONS.times { value = mac.reset.update(value).digest }
      value
    end

    def encode(signature)
      [signature].pack('m0').tr('+/', '-_').delete('=')
    end

    def decode(text)
      return nil unless text.match?(/\A[A-Za-z0-9_-]*\z/) && (text.length % 4) != 1

      decoded = (text.tr('-_', '+/') + ('=' * (-text.length % 4))).unpack1('m0')
      encode(decoded) == text ? decoded : nil
    rescue ArgumentError
      nil
    end

    # このプロセスで発行した URL と完全一致するときだけ、署名の再計算・復号を省く。
    def issued_expiry(image_id, key, url)
      cached = @signed_urls[image_id]
      return unless cached && cached[1] == key && cached[2].bytesize == url.bytesize
      return unless OpenSSL.fixed_length_secure_compare(cached[2], url)

      cached[0]
    end

    def signed_url(user, image_id)
      exp = current_exp
      cached = @signed_urls[image_id]
      return cached[2] if cached && cached[0] == exp && cached[1] == user.image_key

      sig = encode(cached_signature(user.image_key, image_id, exp))
      url = "/api/images/#{escape_path(image_id)}?exp=#{exp}&sig=#{sig}".freeze
      @signature_cache_mutex.synchronize do
        @signed_urls.clear if @signed_urls.size >= SIGNATURE_CACHE_LIMIT
        @signed_urls[image_id] = [exp, user.image_key, url].freeze
      end
      url
    end

    def escape_path(value)
      value.b.gsub(%r{[^A-Za-z0-9\-_.~$&+,;=:@]}) { |char| format('%%%02X', char.ord) }
    end
  end
end
