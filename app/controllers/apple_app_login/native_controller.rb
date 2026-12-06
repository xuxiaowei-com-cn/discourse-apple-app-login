# frozen_string_literal: true

require "digest"
require "securerandom"

module AppleAppLogin
  # 原生 iOS App（Sign in with Apple）使用的登录接口。
  #
  # 与网页 OAuth 的区别：App 不打开浏览器，直接用系统 Apple 账号拿到 identityToken；
  # 插件本地验签后，按 sub 找**已经绑定 Apple** 的论坛用户，再签发用户 API Key。
  #
  # 不自动注册、不自动按邮箱关联：未绑定时返回 not_linked，由 App 引导用户先在论坛
  # 完成注册 / 绑定。绑定关系由网页 Apple 登录（Discourse 内置的 discourse-apple-auth）
  # 或「偏好设置 → 关联账号」写入 user_associated_accounts：
  #   provider_name = "apple"，provider_uid = identityToken 的 sub。
  #
  # 刻意不使用 requires_plugin：它会让 status 也 404，App 就无法区分「没装插件」与
  # 「装了但没开」。status 始终返回 200；challenge / create 在未开启时返回 404。
  class NativeController < ::ApplicationController
    PLUGIN_NAME = "discourse-apple-app-login"
    VERSION = "0.1.0"

    skip_before_action :verify_authenticity_token, raise: false
    skip_before_action :check_xhr, raise: false
    skip_before_action :preload_json, raise: false
    # 这些接口本来就是给未登录的原生 App 调用的：login_required 站点也必须能取
    # status / challenge，否则 App 无法完成登录。真正的身份校验在 create 里按 sub
    # 查已绑定用户并检查账号状态。
    skip_before_action :redirect_to_login_if_required, raise: false
    skip_before_action :block_if_requires_login, raise: false
    skip_before_action :redirect_to_profile_if_required, raise: false

    before_action :ensure_native_enabled, only: %i[challenge create]

    def status
      render json: {
        plugin: PLUGIN_NAME,
        version: VERSION,
        enabled: SiteSetting.apple_app_login_enabled?,
        native: native_enabled?,
        bound_only: true,
        # 网页 Apple 登录（discourse-apple-auth）是否开启，供 App 在 not_linked 时
        # 决定是否引导用户去网页注册 / 绑定。
        web: web_enabled?,
      }
    end

    def challenge
      return render_error("apple_app_login.rate_limited", 429) if challenge_rate_limited?

      nonce = SecureRandom.hex(32)
      Discourse.cache.write(nonce_cache_key(nonce), true, expires_in: 5.minutes)
      render json: { nonce: nonce, expires_in: 300 }
    end

    def create
      return render_error("apple_app_login.rate_limited", 429) if create_rate_limited?

      nonce = params[:nonce].to_s
      unless valid_nonce?(nonce) && Discourse.cache.read(nonce_cache_key(nonce))
        return render_error("apple_app_login.nonce_mismatch", 422)
      end
      # 一次性消费：验签失败也不允许同一个 nonce 再试。
      Discourse.cache.delete(nonce_cache_key(nonce))

      token = params[:id_token].to_s
      return render_error("apple_app_login.invalid_token", 401) if token.empty?

      replay_key = token_replay_cache_key(token)
      return render_error("apple_app_login.token_replayed", 409) if Discourse.cache.read(replay_key)

      payload =
        AppleAppLogin::IdToken.verify(
          token,
          client_ids: allowed_client_ids,
          nonce: nonce,
        )
      # Token 验签通过后按哈希做一次性缓存；即使后面 not_linked / 限流，也不允许同一
      # 个 Token 再试。
      Discourse.cache.write(replay_key, true, expires_in: 10.minutes)

      subject = payload["sub"].to_s
      return render_error("apple_app_login.rate_limited", 429) if subject_rate_limited?(subject)

      association =
        UserAssociatedAccount.find_by(provider_name: "apple", provider_uid: subject)
      return render_error("apple_app_login.not_linked", 409) if association.nil? || association.user.nil?

      user = association.user
      return render_error("apple_app_login.suspended", 403) if user.respond_to?(:suspended?) && user.suspended?

      unless user.active? && (!user.respond_to?(:approved?) || user.approved?)
        return render_error("apple_app_login.pending_approval", 403)
      end

      # Discourse 的 2FA 判断在 SecondFactorManager：User 没有 second_factor_enabled?，
      # 旧写法会被 respond_to? 跳过，等于不校验 2FA。
      second_factor_enabled =
        if user.respond_to?(:has_any_second_factor_methods_enabled?)
          user.has_any_second_factor_methods_enabled?
        elsif user.respond_to?(:second_factor_enabled?)
          user.second_factor_enabled?
        else
          false
        end
      if second_factor_enabled
        return render_error("apple_app_login.second_factor_required", 403)
      end

      encrypted = AppleAppLogin::UserApiKeyIssuer.new(user: user, params: params).issue
      render json: { payload: encrypted }
    rescue AppleAppLogin::IdToken::Error => e
      Rails.logger.warn("[apple-app-login] identity token rejected: #{e.reason} #{e.message}")
      if e.reason == :nonce
        render_error("apple_app_login.nonce_mismatch", 422)
      else
        render_error("apple_app_login.invalid_token", 401)
      end
    rescue AppleAppLogin::UserApiKeyIssuer::Error => e
      Rails.logger.warn("[apple-app-login] API key issue failed: #{e.reason}")
      render_error("apple_app_login.#{e.reason}", 422)
    rescue StandardError => e
      Rails.logger.error("[apple-app-login] native login failed: #{e.class}: #{e.message}")
      render_error("apple_app_login.internal", 500)
    end

    private

    def native_enabled?
      SiteSetting.apple_app_login_enabled? &&
        SiteSetting.apple_app_login_native_enabled? &&
        allowed_client_ids.any?
    end

    def web_enabled?
      SiteSetting.respond_to?(:sign_in_with_apple_enabled) &&
        SiteSetting.sign_in_with_apple_enabled == true
    end

    def ensure_native_enabled
      render_error("apple_app_login.disabled", 404) unless native_enabled?
    end

    # iOS 原生 App 的 aud 是 Bundle ID（生产 / 开发各一个）。网页 Apple 登录的
    # Services ID 不要加到这里，那是网页 token 的 aud，不是原生 token 的。
    def allowed_client_ids
      Array(SiteSetting.apple_app_login_native_client_ids)
        .flat_map { |value| value.to_s.split(/[,\s|]+/) }
        .map(&:strip)
        .reject(&:blank?)
        .uniq
    end

    def valid_nonce?(nonce)
      nonce.match?(/\A[0-9a-f]{64}\z/)
    end

    def nonce_cache_key(nonce)
      "apple_app_login:nonce:#{nonce}"
    end

    def token_replay_cache_key(token)
      "apple_app_login:token:#{Digest::SHA256.hexdigest(token)}"
    end

    # 每个 IP 每分钟最多取 30 个 challenge；缓存不可用时只记一次、不阻断登录。
    def challenge_rate_limited?
      bucket = Time.now.to_i / 60
      key = "apple_app_login:challenge_rate:#{request.remote_ip}:#{bucket}"
      count = Discourse.cache.read(key).to_i + 1
      Discourse.cache.write(key, count, expires_in: 1.minute)
      count > 30
    rescue StandardError
      false
    end

    # 每个 IP 每 10 分钟最多 20 次 create，防止被用来刷 Apple 验签 / 签发。
    def create_rate_limited?
      bucket = Time.now.to_i / 600
      key = "apple_app_login:create_rate:#{request.remote_ip}:#{bucket}"
      count = Discourse.cache.read(key).to_i + 1
      Discourse.cache.write(key, count, expires_in: 10.minutes)
      count > 20
    rescue StandardError
      false
    end

    # 同一个 Apple sub 每 10 分钟最多 10 次；防止拿到有效 Token 后反复签发。
    def subject_rate_limited?(subject)
      return false if subject.empty?

      bucket = Time.now.to_i / 600
      key = "apple_app_login:create_rate_subject:#{Digest::SHA256.hexdigest(subject)}:#{bucket}"
      count = Discourse.cache.read(key).to_i + 1
      Discourse.cache.write(key, count, expires_in: 10.minutes)
      count > 10
    rescue StandardError
      false
    end

    def render_error(code, status)
      render json: { error: code }, status: status
    end
  end
end
