# frozen_string_literal: true

require "rails_helper"

RSpec.describe AppleAppLogin::NativeController do
  let(:bundle_id) { "io.xuxiaowei.www" }

  before do
    SiteSetting.apple_app_login_enabled = true
    SiteSetting.apple_app_login_native_enabled = true
    SiteSetting.apple_app_login_native_client_ids = bundle_id
    Discourse.cache.delete(AppleAppLogin::IdToken::JWKS_CACHE_KEY)
  end

  after do
    SiteSetting.apple_app_login_enabled = false
    SiteSetting.apple_app_login_native_enabled = false
    SiteSetting.apple_app_login_native_client_ids = ""
    Discourse.cache.delete(AppleAppLogin::IdToken::JWKS_CACHE_KEY)
  end

  describe "GET /apple-app-login/status" do
    it "reports the plugin and native support" do
      get "/apple-app-login/status.json"

      expect(response.status).to eq(200)
      json = JSON.parse(response.body)
      expect(json["plugin"]).to eq("discourse-apple-app-login")
      expect(json["enabled"]).to eq(true)
      expect(json["native"]).to eq(true)
      expect(json["bound_only"]).to eq(true)
    end

    it "keeps status available when the plugin is disabled" do
      SiteSetting.apple_app_login_enabled = false

      get "/apple-app-login/status.json"

      expect(response.status).to eq(200)
      expect(JSON.parse(response.body)["enabled"]).to eq(false)
      expect(JSON.parse(response.body)["native"]).to eq(false)
    end
  end

  describe "POST /apple-app-login/challenge" do
    it "returns a one-time nonce" do
      post "/apple-app-login/challenge.json"

      expect(response.status).to eq(200)
      json = JSON.parse(response.body)
      expect(json["nonce"]).to match(/\A[0-9a-f]{64}\z/)
      expect(json["expires_in"]).to eq(300)
      expect(Discourse.cache.read("apple_app_login:nonce:#{json["nonce"]}")).to eq(true)
    end

    it "returns 404 when native login is disabled" do
      SiteSetting.apple_app_login_native_enabled = false

      post "/apple-app-login/challenge.json"

      expect(response.status).to eq(404)
      expect(JSON.parse(response.body)["error"]).to eq("apple_app_login.disabled")
    end
  end

  describe "POST /apple-app-login/user-api-key" do
    let(:private_key) { OpenSSL::PKey::RSA.generate(2048) }
    let(:kid) { "test-kid" }
    let(:nonce) { SecureRandom.hex(32) }
    let(:jwks) do
      {
        keys: [
          {
            kty: "RSA",
            kid: kid,
            use: "sig",
            alg: "RS256",
            n: Base64.urlsafe_encode64(private_key.n.to_s(2), padding: false),
            e: Base64.urlsafe_encode64(private_key.e.to_s(2), padding: false),
          },
        ],
      }
    end

    def build_token(overrides = {})
      now = Time.now.to_i
      payload = {
        iss: AppleAppLogin::IdToken::ISSUER,
        aud: bundle_id,
        exp: now + 600,
        iat: now,
        nonce: Digest::SHA256.hexdigest(nonce),
        sub: "apple-subject",
      }.merge(overrides)
      JWT.encode(payload, private_key, "RS256", { kid: kid })
    end

    before do
      stub_request(:get, AppleAppLogin::IdToken::JWKS_URL).to_return(
        status: 200,
        body: jwks.to_json,
        headers: {
          "Content-Type" => "application/json",
        },
      )
      Discourse.cache.write("apple_app_login:nonce:#{nonce}", true, expires_in: 5.minutes)
    end

    it "returns not_linked when the Apple account has no forum user" do
      post "/apple-app-login/user-api-key.json", params: {
        id_token: build_token,
        nonce: nonce,
        public_key: private_key.public_key.to_pem,
        scopes: "read,write,session_info,notifications",
        client_id: "app-client-id",
        padding: "oaep",
      }

      expect(response.status).to eq(409)
      expect(JSON.parse(response.body)["error"]).to eq("apple_app_login.not_linked")
    end

    it "rejects a replayed nonce" do
      token = build_token
      params = {
        id_token: token,
        nonce: nonce,
        public_key: private_key.public_key.to_pem,
        scopes: "read,write,session_info,notifications",
        client_id: "app-client-id",
      }

      post "/apple-app-login/user-api-key.json", params: params
      post "/apple-app-login/user-api-key.json", params: params

      expect(response.status).to eq(422)
      expect(JSON.parse(response.body)["error"]).to eq("apple_app_login.nonce_mismatch")
    end

    it "rejects a token with the wrong audience" do
      post "/apple-app-login/user-api-key.json", params: {
        id_token: build_token(aud: "io.xuxiaowei.www.web"),
        nonce: nonce,
        public_key: private_key.public_key.to_pem,
        scopes: "read,write,session_info,notifications",
        client_id: "app-client-id",
      }

      expect(response.status).to eq(401)
      expect(JSON.parse(response.body)["error"]).to eq("apple_app_login.invalid_token")
    end
  end
end
