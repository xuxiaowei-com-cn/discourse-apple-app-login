# frozen_string_literal: true

require "rails_helper"

RSpec.describe AppleAppLogin::IdToken do
  let(:private_key) { OpenSSL::PKey::RSA.generate(2048) }
  let(:kid) { "test-kid" }
  let(:bundle_id) { "io.xuxiaowei.www" }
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

  before do
    Discourse.cache.delete(described_class::JWKS_CACHE_KEY)
    stub_request(:get, described_class::JWKS_URL).to_return(
      status: 200,
      body: jwks.to_json,
      headers: {
        "Content-Type" => "application/json",
      },
    )
  end

  after { Discourse.cache.delete(described_class::JWKS_CACHE_KEY) }

  def build_token(overrides = {}, key: private_key, header_kid: kid, **extra_overrides)
    overrides = overrides.merge(extra_overrides)
    now = Time.now.to_i
    payload = {
      iss: described_class::ISSUER,
      aud: bundle_id,
      exp: now + 600,
      iat: now,
      nonce: Digest::SHA256.hexdigest(nonce),
      sub: "apple-subject",
    }.merge(overrides)

    JWT.encode(payload, key, "RS256", { kid: header_kid })
  end

  it "accepts a valid Apple identity token" do
    payload = described_class.verify(build_token, client_ids: [bundle_id], nonce: nonce)

    expect(payload["sub"]).to eq("apple-subject")
    expect(payload["aud"]).to eq(bundle_id)
  end

  it "rejects a token whose audience is not allowed" do
    token = build_token(aud: "io.xuxiaowei.www.web")

    expect { described_class.verify(token, client_ids: [bundle_id], nonce: nonce) }
      .to raise_error(AppleAppLogin::IdToken::Error) { |error| expect(error.reason).to eq(:audience) }
  end

  it "rejects a token whose nonce does not match the challenge" do
    token = build_token(nonce: Digest::SHA256.hexdigest("another-nonce"))

    expect { described_class.verify(token, client_ids: [bundle_id], nonce: nonce) }
      .to raise_error(AppleAppLogin::IdToken::Error) { |error| expect(error.reason).to eq(:nonce) }
  end

  it "rejects a token without a nonce" do
    token = build_token(nonce: nil)

    expect { described_class.verify(token, client_ids: [bundle_id], nonce: nonce) }
      .to raise_error(AppleAppLogin::IdToken::Error) { |error| expect(error.reason).to eq(:nonce) }
  end

  it "rejects an expired token" do
    token = build_token(exp: Time.now.to_i - 1)

    expect { described_class.verify(token, client_ids: [bundle_id], nonce: nonce) }
      .to raise_error(AppleAppLogin::IdToken::Error) { |error| expect(error.reason).to eq(:expired) }
  end

  it "rejects a token issued too long ago" do
    token = build_token(iat: Time.now.to_i - 10.minutes.to_i)

    expect { described_class.verify(token, client_ids: [bundle_id], nonce: nonce) }
      .to raise_error(AppleAppLogin::IdToken::Error) { |error| expect(error.reason).to eq(:issued_at) }
  end

  it "rejects a token without a subject" do
    token = build_token(sub: "")

    expect { described_class.verify(token, client_ids: [bundle_id], nonce: nonce) }
      .to raise_error(AppleAppLogin::IdToken::Error) { |error| expect(error.reason).to eq(:subject) }
  end

  it "rejects a token signed by an unrelated key" do
    token = build_token({}, key: OpenSSL::PKey::RSA.generate(2048))

    expect { described_class.verify(token, client_ids: [bundle_id], nonce: nonce) }
      .to raise_error(AppleAppLogin::IdToken::Error) { |error| expect(error.reason).to eq(:signature) }
  end

  it "rejects an unknown kid" do
    token = build_token({}, header_kid: "another-kid")

    expect { described_class.verify(token, client_ids: [bundle_id], nonce: nonce) }
      .to raise_error(AppleAppLogin::IdToken::Error) { |error| expect(error.reason).to eq(:unknown_key) }
  end

  it "rejects a malformed token" do
    expect { described_class.verify("not-a-jwt", client_ids: [bundle_id], nonce: nonce) }
      .to raise_error(AppleAppLogin::IdToken::Error) { |error| expect(error.reason).to eq(:format) }
  end
end
