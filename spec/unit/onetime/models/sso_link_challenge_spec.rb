# spec/unit/onetime/models/sso_link_challenge_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'

# Unit tests for Onetime::SsoLinkChallenge, the single-use token behind the
# password interstitial of an SSO sign-in to an existing account (#3840 Phase 3).
#
# These exercise the real Familia-backed record on the test database (port
# 2163): which session a challenge answers to, and what it stores to know.
RSpec.describe Onetime::SsoLinkChallenge do
  let(:issued) { [] }
  let(:sid) { 'a' * 64 }

  def issue(**overrides)
    record = described_class.issue(
      provider: 'oidc',
      uid: 'sub-123',
      email: 'user@example.com',
      account_id: 42,
      issuer: 'https://issuer.example.com',
      **{ sid: sid }.merge(overrides),
    )
    issued << record
    record
  end

  after do
    issued.each { |r| r.delete! rescue nil }
  end

  describe '.issue' do
    it 'persists a loadable record with a TTL no greater than five minutes' do
      record = issue
      loaded = described_class.load(record.token)

      expect(loaded).not_to be_nil
      expect(loaded.uid).to eq('sub-123')
      expect(Familia.dbclient.ttl(record.dbkey)).to be_between(1, 300)
    end

    it 'refuses to mint a challenge that names no session' do
      expect { issue(sid: nil) }.to raise_error(ArgumentError, /needs the session/)
      expect { issue(sid: '') }.to raise_error(ArgumentError, /needs the session/)
    end

    it 'stores a digest of the session id, never the id' do
      loaded = described_class.load(issue.token)

      expect(loaded.session_digest).to eq(Digest::SHA256.hexdigest(sid))
      expect(Familia.dbclient.hgetall(loaded.dbkey).values.join).not_to include(sid)
    end
  end

  describe '#issued_to?' do
    it 'is true for the session the challenge was minted for' do
      expect(described_class.load(issue.token).issued_to?(sid)).to be(true)
    end

    it 'is false for any other session' do
      loaded = described_class.load(issue.token)

      expect(loaded.issued_to?('b' * 64)).to be(false)
      expect(loaded.issued_to?(sid.upcase)).to be(false)
      expect(loaded.issued_to?("#{sid}0")).to be(false)
    end

    it 'is false without a session id' do
      loaded = described_class.load(issue.token)

      expect(loaded.issued_to?(nil)).to be(false)
      expect(loaded.issued_to?('')).to be(false)
    end

    it "takes the session's own id object as well as the plain id" do
      session_id = Rack::Session::SessionId.new(sid)
      record     = issue(sid: session_id)
      loaded     = described_class.load(record.token)

      expect(loaded.session_digest).to eq(Digest::SHA256.hexdigest(sid))
      expect(loaded.issued_to?(session_id)).to be(true)
      expect(loaded.issued_to?(sid)).to be(true)
      expect(loaded.issued_to?(Rack::Session::SessionId.new('b' * 64))).to be(false)
    end

    it 'is false for a record that names no session' do
      record                = issue
      record.session_digest = nil
      record.save

      loaded = described_class.load(record.token)
      expect(loaded.issued_to?(sid)).to be(false)
      expect(loaded.issued_to?(nil)).to be(false)
      expect(loaded.issued_to?('')).to be(false)
    end
  end

  describe '.load_for_session' do
    it 'returns the challenge only to the session it was minted for' do
      token = issue.token

      expect(described_class.load_for_session(token, sid)&.token).to eq(token)
      expect(described_class.load_for_session(token, 'b' * 64)).to be_nil
      expect(described_class.load_for_session(token, nil)).to be_nil
      expect(described_class.load_for_session('no-such-token', sid)).to be_nil
    end

    it 'gives a block the challenge another session presented, and nothing else' do
      token   = issue.token
      refused = []

      described_class.load_for_session(token, sid) { |challenge| refused << challenge.token }
      described_class.load_for_session('no-such-token', sid) { |challenge| refused << challenge.token }
      expect(refused).to be_empty

      expect(described_class.load_for_session(token, 'b' * 64) { |challenge| refused << challenge.token }).to be_nil
      expect(refused).to eq([token])
    end
  end

  describe '#to_display' do
    it 'shows the provider and the email only' do
      expect(issue.to_display).to eq(provider: 'oidc', email: 'user@example.com')
    end
  end
end
