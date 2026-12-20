# spec/unit/onetime/paseto/oauth_access_token_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'onetime/paseto/oauth_access_token'

RSpec.describe Onetime::Paseto::OAuthAccessToken do
  let(:secret) { SecureRandom.hex(32) }
  let(:tokens) { described_class.new(secret: secret) }
  let(:issuer) { 'https://id.example.org/auth' }
  let(:now) { Time.utc(2026, 12, 20, 12) }
  let(:token) do
    tokens.issue(
      issuer: issuer,
      subject: '42',
      grant_id: 51,
      scope: 'openid email',
      client_id: 'desktop',
      ttl: ttl,
      now: now,
    )
  end

  def ttl
    3600
  end

  def verify(bearer, **)
    tokens.verify(bearer, issuer: issuer, ttl: ttl, now: now, **)
  end

  it 'round trips the OAuth subject, application and grant across issuer processes', :aggregate_failures do
    verifier = described_class.new(secret: secret)
    payload  = verifier.verify(token, issuer: issuer, ttl: ttl, now: now)
    expect(payload).to include(
      'iss' => issuer,
      'aud' => 'onetimesecret:oauth:userinfo',
      'sub' => '42',
      'client_id' => 'desktop',
      'grant_id' => 51,
      'scope' => 'openid email',
      'iat' => now.iso8601,
      'nbf' => now.iso8601,
      'exp' => (now + ttl).iso8601,
    )
    expect(payload.fetch('jti')).not_to be_empty
  end

  it 'enforces issuer, maximum lifetime and exact validity boundaries', :aggregate_failures do
    expect(verify(token, issuer: 'https://other.example.org/auth')).to be_nil
    expect(verify(token, ttl: ttl - 1)).to be_nil
    expect(verify(token, now: now - 1)).to be_nil
    expect(verify(token, now: now + ttl - 1)).not_to be_nil
    expect(verify(token, now: now + ttl)).to be_nil
  end

  it 'refuses a short installation secret when enabled' do
    expect { described_class.new(secret: 'x' * 31) }.to raise_error(ArgumentError, /SECRET/)
  end

  it 'rejects tokens after SECRET rotation' do
    rotated = described_class.new(secret: SecureRandom.hex(32))
    expect(rotated.verify(token, issuer: issuer, ttl: ttl, now: now)).to be_nil
  end

  it 'isolates OAuth and API v3 even on the same installation', :aggregate_failures do
    keyring    = Onetime::Paseto::Keyring.derive(secret)
    api_token, = Onetime::Paseto::AccessToken.issue(
      subject: 'user',
      keyring: keyring,
      issuer: issuer,
      audience: Onetime::Paseto::V3_AUDIENCE,
      now: now,
    )
    expect(verify(api_token)).to be_nil
    expect do
      Onetime::Paseto::AccessToken.verify(
        token,
        keyring: keyring,
        issuer: issuer,
        audience: Onetime::Paseto::V3_AUDIENCE,
        now: now,
      )
    end.to raise_error(Onetime::Paseto::UnknownKey)
  end
end
