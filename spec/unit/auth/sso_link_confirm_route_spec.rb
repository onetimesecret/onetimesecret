# spec/unit/auth/sso_link_confirm_route_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'sequel'
require 'json'
require 'roda'
require 'rack/test'
require 'auth/routes/sso_link_confirm'

# Route-level tests for Auth::Routes::SsoLinkConfirm (#3840 Phase 4).
#
# A minimal Roda app includes the route module and drives it with Rack::Test,
# against a REAL in-memory SQLite (accounts / account_identities) and a REAL
# Familia token — the same real-DB posture as the bind_sso_identity spec. Rodauth
# is a small fake exposing only the surface the route uses (db, account_from_login,
# login, session, respond_to?). This locks the request parsing and the
# op-result -> HTTP/JSON mapping. The success path's session-establishing
# rodauth.login is stubbed to return a login body (the real Rodauth THROWS it); the
# genuine throw + after_login wiring is exercised by the Wave 2 full-boot spec.
RSpec.describe Auth::Routes::SsoLinkConfirm, type: :rack do
  include Rack::Test::Methods

  let(:db)         { build_auth_db }
  let(:identities) { db[:account_identities] }

  let(:account_id) { 42 }
  # Unique per example: seed_account pairs a REAL Customer with this address, and the
  # test Customer email-index outlives delete! (same reason as confirm_sso_link_spec).
  let(:email)      { unique_email('route') }
  let(:provider)   { 'google' }
  let(:issuer)     { 'https://accounts.google.com' }
  let(:uid)        { 'sub-123' }
  let(:sid)        { 'a' * 64 }
  # The session of the request. The one that made the SSO sign-in, unless an
  # example names another.
  let(:current_sid) { sid }

  let(:tokens)    { [] }
  let(:customers) { [] }
  let(:otp)      { false }
  let(:account_found) { true }
  let(:rodauth)  { FakeRodauth.new(db: db, otp: otp, account_found: account_found) }

  # ── minimal Rodauth stand-in ──────────────────────────────────────────────
  class FakeRodauth
    attr_reader :db, :login_calls, :account_from_login_calls

    def initialize(db:, otp: false, account_found: true)
      @db                       = db
      @otp                      = otp
      @account_found            = account_found
      @login_calls              = []
      @account_from_login_calls = []
    end

    def respond_to?(name, include_all = false)
      return @otp if name == :otp_auth_route

      super
    end

    def account_from_login(login)
      @account_from_login_calls << login
      @account_found
    end

    def login(auth_type)
      @login_calls << auth_type
      { success: true } # real Rodauth THROWS this; returning it is fine for the mapping test
    end
  end

  def null_logger
    @null_logger ||= Class.new do
      def method_missing(*); nil; end
      def respond_to_missing?(*); true; end
    end.new
  end

  def app
    rd  = rodauth
    log = null_logger
    browser = Struct.new(:id).new(current_sid)
    Class.new(Roda) do
      plugin :json
      plugin :halt
      include Auth::Routes::SsoLinkConfirm
      define_method(:rodauth) { rd }
      define_method(:auth_logger) { log }
      define_method(:session) { browser }
      route do |r|
        handle_sso_link_confirm_routes(r)
      end
    end
  end

  def build_auth_db
    db = Sequel.sqlite
    db.create_table(:accounts) do
      primary_key :id, type: :Bignum
      String :email, null: false
      String :external_id
      Integer :status_id, null: false, default: 2
    end
    db.create_table(:account_identities) do
      primary_key :id, type: :Bignum
      foreign_key :account_id, :accounts, type: :Bignum, null: false
      String :provider, null: false
      String :issuer, null: false, default: ''
      String :uid, null: false
      index %i[provider issuer uid], unique: true
    end
    db
  end

  # Pairs a REAL Customer with the account by default. Any account that reaches the
  # watermark probe NEEDS one: the probe fails SECURE on an unresolvable Customer
  # (:link_error), so an unpaired account would map to 409 link_error instead of
  # whatever the example is actually asserting. Accounts that never reach the probe
  # (the rival owner in the conflict case) pass with_customer: false.
  def seed_account(id: account_id, account_email: email, external_id: nil, with_customer: true)
    external_id ||= customer_with_watermark(account_email, 0).extid if with_customer
    db[:accounts].insert(id: id, email: account_email, external_id: external_id, status_id: 2)
    id
  end

  # Unique email per example so Customer's unique email-index (which delete! does not
  # fully clear on the test DB) never collides across runs.
  def unique_email(prefix)
    "#{prefix}-#{SecureRandom.hex(4)}@example.com"
  end

  def customer_with_watermark(customer_email, watermark)
    customer = Onetime::Customer.create!(customer_email)
    customers << customer
    customer.last_password_update! watermark
    customer
  end

  def issue_token(**overrides)
    record = Onetime::SsoLinkVerification.issue(
      provider: provider,
      uid: uid,
      email: overrides.fetch(:email, email),
      account_id: overrides.fetch(:account_id, account_id),
      sid: sid,
      password_watermark: overrides.fetch(:password_watermark, 0),
      issuer: issuer,
    )
    tokens << record.token
    record.token
  end

  # Capture every audit event (name + payload) emitted during the block's request.
  def with_captured_events
    events = []
    allow(Auth::Logging).to receive(:log_auth_event).and_wrap_original do |orig, event, **kw|
      events << [event, kw]
      orig.call(event, **kw)
    end
    events
  end

  def json_post(token)
    post '/sso-link-confirm', JSON.generate({ token: token }), { 'CONTENT_TYPE' => 'application/json' }
  end

  def body
    JSON.parse(last_response.body)
  end

  after do
    tokens.each { |t| Onetime::SsoLinkVerification.load(t)&.delete! rescue nil }
    customers.each { |c| c.delete! rescue nil }
  end

  describe 'GET /sso-link-confirm/:token (consent display)' do
    it 'returns ONLY provider + claimed email and does NOT consume the token' do
      token = issue_token

      get "/sso-link-confirm/#{token}"

      expect(last_response.status).to eq(200)
      expect(body).to eq('provider' => provider, 'email' => email)
      # Display must never consume — the token is still loadable.
      expect(Onetime::SsoLinkVerification.load(token)).not_to be_nil
    end

    context 'from a browser session other than the one that made the SSO sign-in' do
      let(:current_sid) { 'b' * 64 }

      it 'answers 409 link_other_browser, shows nothing and keeps the token' do
        events = with_captured_events
        token  = issue_token

        get "/sso-link-confirm/#{token}"

        expect(last_response.status).to eq(409)
        expect(body.keys).to contain_exactly('error', 'error_code')
        expect(body['error_code']).to eq('link_other_browser')
        expect(last_response.body).not_to include(email)
        expect(Onetime::SsoLinkVerification.load(token)).not_to be_nil
        expect(events.map(&:first)).to eq([:sso_link_verification_other_session])
        expect(events.first.last.to_s).not_to include(token, sid, current_sid)
      end
    end

    it 'returns 404 link_expired for an unknown token' do
      get '/sso-link-confirm/nope'
      expect(last_response.status).to eq(404)
      expect(body['error_code']).to eq('link_expired')
    end
  end

  describe 'POST /sso-link-confirm (confirm)' do
    it 'rejects a missing token with 400 invalid_request' do
      post '/sso-link-confirm', JSON.generate({}), { 'CONTENT_TYPE' => 'application/json' }
      expect(last_response.status).to eq(400)
      expect(body['error_code']).to eq('invalid_request')
    end

    it 'rejects an already-consumed / unknown token with 401 link_expired' do
      json_post('does-not-exist')
      expect(last_response.status).to eq(401)
      expect(body['error_code']).to eq('link_expired')
    end

    it 'maps an identity owned by a different account to 409 link_conflict' do
      seed_account
      # The rival owner is never probed (the confirm targets account_id), so no
      # paired Customer — and none minted under a fixed, colliding address.
      other = seed_account(id: 999, account_email: 'other@example.com', with_customer: false)
      identities.insert(provider: provider, issuer: issuer, uid: uid, account_id: other)

      json_post(issue_token)
      expect(last_response.status).to eq(409)
      expect(body['error_code']).to eq('link_conflict')
    end

    it 'maps a credential-change watermark advance to 409 link_invalidated' do
      wm_email = "route-wm-#{SecureRandom.hex(4)}@example.com"
      customer = Onetime::Customer.create!(wm_email)
      customer.last_password_update! 200
      seed_account(account_email: wm_email, external_id: customer.extid)

      json_post(issue_token(email: wm_email, password_watermark: 100))
      expect(last_response.status).to eq(409)
      expect(body['error_code']).to eq('link_invalidated')
    ensure
      customer&.delete!
    end

    # An UNREADABLE watermark shares the 409 with a real credential change, so the
    # error_code is the ONLY thing that separates them — and it has to, because
    # link_invalidated's copy tells the user their credentials changed. Here they
    # did not: the probe simply could not read them.
    it 'maps an unreadable watermark to 409 link_error (NOT link_invalidated)' do
      seed_account

      # Stub scoped to this example only — the suite runs against a REAL datastore.
      allow(Onetime::Customer).to receive(:load_by_extid_or_email)
        .and_raise(StandardError.new('datastore unreachable'))

      token = issue_token
      json_post(token)

      expect(last_response.status).to eq(409)
      expect(body['error_code']).to eq('link_error')
      expect(body['error']).not_to include('credentials changed')
      # Nothing bound, and no session established.
      expect(identities.where(provider: provider, issuer: issuer, uid: uid).count).to eq(0)
      expect(rodauth.login_calls).to be_empty

      # 409 rather than a retryable 5xx is load-bearing: the op consumed the token
      # BEFORE probing, so replaying the same link can only ever be link_expired.
      json_post(token)
      expect(last_response.status).to eq(401)
      expect(body['error_code']).to eq('link_expired')
    end

    it 'on success binds, logs in via Rodauth, and returns the login response' do
      seed_account
      token = issue_token

      json_post(token)

      expect(last_response.status).to eq(200)
      expect(body).to eq('success' => true)
      # Session established through Rodauth's own machinery, as the passwordless account.
      expect(rodauth.account_from_login_calls).to eq([email])
      expect(rodauth.login_calls).to eq(['sso_link_confirm'])
      # The identity was actually bound.
      expect(identities.where(provider: provider, issuer: issuer, uid: uid).count).to eq(1)
    end

    context 'from a browser session other than the one that made the SSO sign-in' do
      let(:current_sid) { 'b' * 64 }

      it 'answers 409 link_other_browser, binds nothing, signs nobody in and keeps the token' do
        seed_account
        token = issue_token

        json_post(token)

        expect(last_response.status).to eq(409)
        expect(body['error_code']).to eq('link_other_browser')
        expect(identities.count).to eq(0)
        expect(rodauth.login_calls).to be_empty
        expect(Onetime::SsoLinkVerification.load(token)).not_to be_nil
      end
    end

    context 'when the account is no longer loginable at login time' do
      let(:account_found) { false } # rodauth.account_from_login returns nil/false

      it 'returns 401 link_expired (the op bound, but login cannot proceed)' do
        seed_account

        json_post(issue_token)
        expect(last_response.status).to eq(401)
        expect(body['error_code']).to eq('link_expired')
      end
    end
  end

  # ==========================================================================
  # Rate limiting (#3840 PR #3900 review)
  # ==========================================================================
  #
  # The guessable credential on this endpoint is the TOKEN itself, so the
  # throttle is keyed per CLIENT IP ("sso-link-confirm:{ip}" on the limiter's
  # global tier — a guessed token resolves to no record, so there is no email to
  # key on). REMOTE_ADDR is pinned per example so the locked subject and the
  # subject the route derives from request.ip are the same Redis keys.
  describe 'POST /sso-link-confirm rate limiting' do
    let(:limiter) { Object.new.extend(Onetime::Security::LoginRateLimiter) }

    def throttle_subject(ip)
      "sso-link-confirm:#{ip}"
    end

    def lock_subject(ip)
      Onetime::Security::LoginRateLimiter::GLOBAL_MAX_ATTEMPTS.times do
        limiter.record_failed_login_attempt!(throttle_subject(ip), nil)
      end
    end

    def json_post_from(ip, token)
      post '/sso-link-confirm', JSON.generate({ token: token }),
        { 'CONTENT_TYPE' => 'application/json', 'REMOTE_ADDR' => ip }
    end

    it 'refuses with 429 confirm_rate_limited once the client is locked, BEFORE consuming the token' do
      ip = '198.51.100.7'
      seed_account
      lock_subject(ip)

      token = issue_token
      json_post_from(ip, token)

      expect(last_response.status).to eq(429)
      expect(body['error_code']).to eq('confirm_rate_limited')
      expect(body['retry_after']).to be_a(Integer)
      expect(last_response.headers['Retry-After']).to eq(body['retry_after'].to_s)
      # Throttled BEFORE the op ran: the single-use token survives, no login.
      expect(Onetime::SsoLinkVerification.load(token)).not_to be_nil
      expect(rodauth.login_calls).to be_empty
    ensure
      limiter.clear_login_rate_limit!(throttle_subject(ip), nil)
    end

    it 'counts an unresolvable token as a failed guess (locks at the threshold)' do
      ip = '198.51.100.8'
      seed_account
      # One short of the threshold; the guessed-token 401 records the final one.
      (Onetime::Security::LoginRateLimiter::GLOBAL_MAX_ATTEMPTS - 1).times do
        limiter.record_failed_login_attempt!(throttle_subject(ip), nil)
      end

      json_post_from(ip, 'guessed-token')
      expect(last_response.status).to eq(401)
      expect(body['error_code']).to eq('link_expired')

      # That guess tripped the lockout: even a REAL token is now refused.
      token = issue_token
      json_post_from(ip, token)
      expect(last_response.status).to eq(429)
      expect(body['error_code']).to eq('confirm_rate_limited')
      expect(Onetime::SsoLinkVerification.load(token)).not_to be_nil
    ensure
      limiter.clear_login_rate_limit!(throttle_subject(ip), nil)
    end

    it 'clears the throttle on a successful confirm (verified credential)' do
      ip = '198.51.100.9'
      seed_account
      # One short of the threshold — a lockout away.
      (Onetime::Security::LoginRateLimiter::GLOBAL_MAX_ATTEMPTS - 1).times do
        limiter.record_failed_login_attempt!(throttle_subject(ip), nil)
      end

      json_post_from(ip, issue_token)
      expect(last_response.status).to eq(200)

      # Had the success not cleared, this single failure would be the one that
      # trips the lockout; after the clear it is failure #1 of a fresh window.
      limiter.record_failed_login_attempt!(throttle_subject(ip), nil)
      expect { limiter.check_login_rate_limit!(throttle_subject(ip), nil) }
        .not_to raise_error
    ensure
      limiter.clear_login_rate_limit!(throttle_subject(ip), nil)
    end
  end
end
