# frozen_string_literal: true

require "base64"
require "digest"
require "json"
require "net/http"
require "openssl"
require "uri"

module AppleAppLogin
  # 校验 iOS Sign in with Apple 返回的 identityToken。
  #
  # 只做本地验签：从 Apple JWKS 取公钥，校验 iss / aud / exp / iat / nonce，再取出 sub。
  # 不换授权码，因此插件不需要 client_secret，也不需要在论坛保存 Apple 的 .p8 私钥；
  # 同一个论坛可以服务多个 iOS 应用（生产 / 开发等），只要把 Bundle ID 加进 aud 白名单。
  #
  # nonce 的编码是 Apple 的特殊约定：App 在 ASAuthorizationAppleIDRequest.nonce 里放的是
  # **SHA-256 十六进制字符串**，Apple 原样写进 identityToken 的 nonce claim；插件拿 challenge
  # 的原始 nonce 再做一次 SHA-256，与 claim 比对。不要直接比较原始 nonce。
  class IdToken
    class Error < StandardError
      attr_reader :reason

      def initialize(reason, message = nil)
        @reason = reason
        super(message || reason.to_s)
      end
    end

    JWKS_URL = "https://appleid.apple.com/auth/keys"
    JWKS_CACHE_KEY = "apple_app_login:jwks"
    ISSUER = "https://appleid.apple.com"
    ALLOWED_ALGORITHMS = %w[RS256].freeze

    # Apple 的 identityToken 有效期很短（约 10 分钟）。这里只接受最近 5 分钟签发的 token，
    # 配合一次性 nonce 与 token 哈希缓存，避免旧 token 被重放。
    MAX_IAT_AGE = 5.minutes
    # 允许客户端与本机最多 60 秒时钟偏差。
    CLOCK_SKEW = 60

    class << self
      # 校验一个 Apple identityToken。
      #
      # @param token [String] App 拿到的 identityToken（三段 JWT）
      # @param client_ids [Array<String>] 允许的 aud（iOS Bundle ID）
      # @param nonce [String] 论坛 challenge 返回的原始 nonce（64 位 hex）
      # @return [Hash] 验签通过的 payload
      # @raise [Error] 校验失败
      def verify(token, client_ids:, nonce:)
        header, payload, signing_input, signature = decode(token)
        alg = header["alg"].to_s
        raise Error.new(:unsupported_algorithm) if ALLOWED_ALGORITHMS.exclude?(alg)

        key = public_key_for(header["kid"].to_s)
        raise Error.new(:signature) unless verify_signature(key, signing_input, signature)

        raise Error.new(:issuer) unless payload["iss"].to_s == ISSUER

        audiences = Array(payload["aud"]).map(&:to_s)
        if (audiences & Array(client_ids).map(&:to_s)).empty?
          # 把实际 aud 带进日志：生产 / 开发 Bundle ID 混用时只看 invalid_token 无法定位。
          raise Error.new(:audience, "aud=#{audiences.inspect}")
        end

        now = Time.now.to_i
        exp = payload["exp"].to_i
        iat = payload["iat"].to_i
        raise Error.new(:expired) if exp <= now
        raise Error.new(:issued_at) if iat <= 0 || iat > now + CLOCK_SKEW
        raise Error.new(:issued_at) if iat < now - MAX_IAT_AGE.to_i

        token_nonce = payload["nonce"].to_s
        raise Error.new(:nonce) if token_nonce.empty? || token_nonce == "default"

        expected_nonce = Digest::SHA256.hexdigest(nonce.to_s)
        raise Error.new(:nonce) unless token_nonce == expected_nonce

        raise Error.new(:subject) if payload["sub"].to_s.empty?

        payload
      end

      private

      def decode(token)
        parts = token.to_s.split(".")
        raise Error.new(:format) unless parts.length == 3

        header = JSON.parse(base64url_decode(parts[0]))
        payload = JSON.parse(base64url_decode(parts[1]))
        signature = base64url_decode(parts[2])
        [header, payload, "#{parts[0]}.#{parts[1]}", signature]
      rescue JSON::ParserError, ArgumentError
        raise Error.new(:format)
      end

      def base64url_decode(value)
        value = value.to_s.tr("-_", "+/")
        value += "=" * ((4 - value.length % 4) % 4)
        Base64.strict_decode64(value)
      end

      def public_key_for(kid)
        jwk = jwks["keys"].to_a.find { |item| item["kid"].to_s == kid }
        if jwk.nil?
          # Apple 轮换公钥时，旧缓存里可能没有新的 kid：强制刷新一次。
          jwk = jwks(force: true)["keys"].to_a.find { |item| item["kid"].to_s == kid }
        end
        raise Error.new(:unknown_key) if jwk.nil?

        rsa_from_jwk(jwk)
      end

      def jwks(force: false)
        Discourse.cache.delete(JWKS_CACHE_KEY) if force
        Discourse.cache.fetch(JWKS_CACHE_KEY, expires_in: 1.day) do
          uri = URI(JWKS_URL)
          request = FinalDestination::HTTP::Get.new(uri)
          response =
            FinalDestination::HTTP.start(
              uri.hostname,
              uri.port,
              use_ssl: uri.scheme == "https",
              open_timeout: 3,
              read_timeout: 5,
              write_timeout: 5,
            ) { |http| http.request(request) }
          raise Error.new(:jwks) unless response.is_a?(Net::HTTPSuccess)

          JSON.parse(response.body)
        end
      rescue FinalDestination::RequestError, JSON::ParserError
        raise Error.new(:jwks)
      end

      def rsa_from_jwk(jwk)
        n = OpenSSL::BN.new(base64url_decode(jwk["n"]), 2)
        e = OpenSSL::BN.new(base64url_decode(jwk["e"]), 2)
        sequence = OpenSSL::ASN1::Sequence.new(
          [OpenSSL::ASN1::Integer.new(n), OpenSSL::ASN1::Integer.new(e)],
        )
        OpenSSL::PKey::RSA.new(sequence.to_der)
      rescue OpenSSL::OpenSSLError, ArgumentError
        raise Error.new(:unknown_key)
      end

      def verify_signature(key, signing_input, signature)
        key.verify(OpenSSL::Digest.new("SHA256"), signature, signing_input)
      rescue OpenSSL::OpenSSLError
        false
      end
    end
  end
end
