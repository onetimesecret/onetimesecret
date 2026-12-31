# apps/web/auth/spec/integration/full_mfa/remove_unproven_access_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration (full mode, full-mfa lane)
# =============================================================================
#
# An SSO sign-in whose provider says it did not verify the address opens an
# account for that address all the same. Whoever signed in can set up sign-in
# methods on it. When the owner of the mailbox first uses a link that was mailed
# there, those go (Auth::Operations::RemoveUnprovenAccess).
#
# WHY THIS LANE: the sign-in link, the second factors and passkeys are loaded
# together only here (tests/lanes/full-mfa/env).
#
# RUN:
#   tests/lanes/run full-mfa \
#     --only apps/web/auth/spec/integration/full_mfa/remove_unproven_access_spec.rb
# =============================================================================

ENV['AUTH_EMAIL_AUTH_ENABLED'] = 'true'

require_relative '../../spec_helper'
require_relative '../../support/mfa_flow_helper'
require_relative '../../support/sso_link_flow_helper'

RSpec.describe 'First mailed link on an account opened without a verified address', :full_auth_mode, type: :integration do
  include MfaFlowHelper
  include SsoLinkFlowHelper

  let(:email) { unique_test_email('unproven-access') }
  let(:first_uid) { "first-#{SecureRandom.hex(8)}" }
  let(:new_password) { 'Chosen-By-Mailbox-Owner1!' }
  let(:mails) { [] }
  let(:notices) { [] }

  before do
    enable_platform_fallback
    allow(Onetime.auth_config).to receive(:trust_email_for_linking?).and_return(false)
    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email_raw) { |mail, **| mails << mail }
    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email) do |template, data, **|
      notices << data if template == :sign_in_methods_removed
      true
    end
  end

  after { teardown_mock_auth }

  # ---------------------------------------------------------------- the account

  # Read each time: a customer loaded earlier would save its old fields.
  def row
    auth_db[:accounts].where(email: email).first
  end

  def customer
    Onetime::Customer.find_by_extid(row[:external_id])
  end

  def sso_sign_in(uid, email_verified:)
    setup_mock_auth(email: email, uid: uid)
    auth = OmniAuth.config.mock_auth[:oidc]
    auth.info.email_verified           = email_verified
    auth.extra.raw_info.email_verified = email_verified
    clear_body_headers
    post '/auth/sso/oidc/callback'
    last_response
  end

  def session_cookie
    current_session.cookie_jar['onetime.session']
  end

  def signed_in?(cookie = session_cookie)
    other = Rack::Test::Session.new(Rack::MockSession.new(app))
    other.get '/api/account/', {}, { 'HTTP_ACCEPT' => 'application/json', 'HTTP_COOKIE' => "onetime.session=#{cookie}" }
    other.last_response.status == 200
  end

  # Opens the account and leaves a session, which is returned.
  def open_account(email_verified: false)
    expect(sso_sign_in(first_uid, email_verified: email_verified).status).to eq(302), last_response.body
    cookie = session_cookie
    expect(signed_in?(cookie)).to be(true)
    clear_cookies
    cookie
  end

  # What a signed-in person can set up, written as the features store it.
  def set_up_sign_in_methods
    id = row[:id]
    auth_db[:account_identities].insert(account_id: id, provider: 'oidc', issuer: 'https://other.example.com', uid: "second-#{first_uid}")
    auth_db[:account_webauthn_user_ids].insert(id: id, webauthn_id: SecureRandom.hex(16))
    auth_db[:account_webauthn_keys].insert(account_id: id, webauthn_id: SecureRandom.hex(16), public_key: 'key', sign_count: 0)
    auth_db[:account_otp_keys].insert(id: id, key: ROTP::Base32.random)
    auth_db[:account_recovery_codes].insert(id: id, code: SecureRandom.hex(8))
    customer.tap(&:regenerate_apitoken).save
  end

  def sign_in_methods
    id = row[:id]
    {
      identities: auth_db[:account_identities].where(account_id: id).select_map(:uid),
      passkeys: auth_db[:account_webauthn_keys].where(account_id: id).count,
      otp: auth_db[:account_otp_keys].where(id: id).count,
      recovery_codes: auth_db[:account_recovery_codes].where(id: id).count,
      api_key: !customer.apitoken.to_s.empty?,
    }
  end

  def nothing_left(identities: [])
    { identities: identities, passkeys: 0, otp: 0, recovery_codes: 0, api_key: false }
  end

  # ------------------------------------------------------------------ the links

  def mailed_key(path)
    link = mails.last[:body].to_s[%r{/#{path}\?key=([^\s"<]+)}, 1]
    expect(link).not_to be_nil, "no #{path} link in the mail"
    CGI.unescape(link)
  end

  def reset_password(password: new_password)
    clear_cookies
    csrf_json_post('/auth/reset-password-request', login: email)
    csrf_json_post('/auth/reset-password', key: mailed_key('reset-password'), password: password)
    last_response
  end

  def use_sign_in_link
    clear_cookies
    csrf_json_post('/auth/email-login-request', login: email)
    csrf_json_post('/auth/email-login', key: mailed_key('email-login'))
    last_response
  end

  def confirm_sso_link(uid)
    clear_cookies
    token = mint_verification(email: email, uid: uid, account_id: row[:id], password_watermark: customer.last_password_update.to_i).token
    post_confirm(token: token)
  end

  # ------------------------------------------------------------------- examples

  context 'with sign-in methods from before' do
    let!(:earlier_session) { open_account.tap { set_up_sign_in_methods } }

    def expect_owner_told(*also)
      expect(notices.size).to eq(1)
      expect(notices.first).to include(
        email_address: email,
        removed: contain_exactly('sso', 'passkeys', 'two_factor', 'api_key', *also),
      )
    end

    # No verification: that still takes an operator.
    def expect_hold_kept
      expect(row[:email_verified_at]).to be_nil
      expect(customer.verification_hold).to eq('idp_unverified')
      expect(customer.account_verified?).to be(false)
    end

    it 'removes them at a password reset, and the new password signs in alone', :aggregate_failures do
      expect(reset_password.status).to eq(200), last_response.body

      expect(sign_in_methods).to eq(nothing_left)
      expect(signed_in?(earlier_session)).to be(false)
      expect_owner_told
      expect_hold_kept

      sleep 1.1 # a sign-in in the second of the reset is refused
      clear_cookies
      csrf_json_post('/auth/login', login: email, password: new_password)
      expect(last_response.status).to eq(200), last_response.body
      expect(json_body['mfa_required']).to be_nil
      expect(signed_in?).to be(true)
    end

    it 'removes them at an emailed sign-in link, which signs in without a second factor', :aggregate_failures do
      expect(use_sign_in_link.status).to eq(200), last_response.body

      expect(json_body['mfa_required']).to be_nil
      expect(signed_in?).to be(true)
      expect(auth_db[:account_active_session_keys].where(account_id: row[:id]).count).to eq(1)
      expect(sign_in_methods).to eq(nothing_left)
      expect(signed_in?(earlier_session)).to be(false)
      expect_owner_told
      expect_hold_kept
    end

    it 'removes them at an emailed SSO link, and connects the identity of that sign-in', :aggregate_failures do
      expect(confirm_sso_link('owner-uid').status).to eq(200), last_response.body

      expect(json_body['mfa_required']).to be_nil
      expect(signed_in?).to be(true)
      expect(sign_in_methods).to eq(nothing_left(identities: ['owner-uid']))
      expect(signed_in?(earlier_session)).to be(false)
      expect_owner_told
      expect_hold_kept
    end

    it 'does not sign in the provider that opened the account any more' do
      reset_password
      clear_cookies

      response = sso_sign_in(first_uid, email_verified: false)

      expect(response.location.to_s).to match(%r{/link-sso/[^/]+\z})
      expect(signed_in?).to be(false)
    end

    it 'removes a password from before at an emailed sign-in link' do
      require 'argon2'
      hash = Argon2::Password.new(t_cost: 1, m_cost: 5, p_cost: 1).create(AuthTestConstants::TEST_PASSWORD)
      auth_db[:account_password_hashes].insert(id: row[:id], password_hash: hash)

      expect(use_sign_in_link.status).to eq(200), last_response.body

      expect(auth_db[:account_password_hashes].where(id: row[:id]).count).to eq(0)
      expect_owner_told('password')
    end

    it 'cancels an email change that waits for its confirmation' do
      customer.pending_email_change.value = 'secret-id'

      expect(reset_password.status).to eq(200), last_response.body

      expect(customer.pending_email_change.value.to_s).to eq('')
    end

    it 'leaves alone what the owner sets up afterwards', :aggregate_failures do
      reset_password
      set_up_sign_in_methods
      before = sign_in_methods

      expect(reset_password(password: 'Another-Good-Password2!').status).to eq(200), last_response.body

      # A reset always removes the API key.
      expect(sign_in_methods).to eq(before.merge(api_key: false))
      expect(notices.size).to eq(1)
    end

    it 'does it again for an address the account got later' do
      customer.record_unproven_access_removed!('earlier-address@example.com')

      reset_password

      expect(sign_in_methods).to eq(nothing_left)
    end

    it 'does it again when it could not be recorded' do
      allow_any_instance_of(Onetime::Customer).to receive(:record_unproven_access_removed!).and_raise(Redis::BaseError, 'down')
      expect(reset_password.status).to eq(200), last_response.body
      set_up_sign_in_methods

      reset_password(password: 'Another-Good-Password2!')

      expect(sign_in_methods).to eq(nothing_left)
    end

    it 'changes nothing on the accounts database when a step fails', :aggregate_failures do
      before = sign_in_methods.except(:api_key)
      allow(Auth::Operations::DiscardUnprovenCredentials).to receive(:call).and_raise(Redis::BaseError, 'down')

      expect(reset_password.status).to eq(500)
      expect(use_sign_in_link.status).to eq(500)
      expect(signed_in?).to be(false)
      expect(confirm_sso_link('owner-uid').status).to eq(500)
      expect(signed_in?).to be(false)

      expect(sign_in_methods.except(:api_key)).to eq(before)
      expect(auth_db[:account_password_hashes].where(id: row[:id]).count).to eq(0)
      expect(notices).to be_empty
    end

    it 'leaves no API key that a session from before makes during the removal', :aggregate_failures do
      statuses = []
      allow(Auth::Operations::DiscardUnprovenApiKey).to receive(:call).and_wrap_original do |original, **args|
        original.call(**args)
        other = Rack::Test::Session.new(Rack::MockSession.new(app))
        other.set_cookie("onetime.session=#{earlier_session}")
        other.get '/auth', {}, { 'HTTP_ACCEPT' => 'application/json' }
        other.post '/api/account/apitoken', '{}', {
          'HTTP_ACCEPT' => 'application/json',
          'CONTENT_TYPE' => 'application/json',
          'HTTP_X_CSRF_TOKEN' => other.last_response.headers['X-CSRF-Token'].to_s,
        }
        statuses << other.last_response.status
      end

      expect(use_sign_in_link.status).to eq(200), last_response.body

      expect(statuses).to eq([401])
      expect(sign_in_methods[:api_key]).to be(false)
    end

    # The removal comes after the request has read the credential and before it
    # writes. It runs here on the one connection there is, so what it deleted
    # comes back with the rollback of the request; the two orders on two
    # connections are in full/remove_unproven_access_concurrency_spec.rb.
    context 'when a request is overtaken by the removal' do
      def overtake_at_next_check
        done = false
        allow(described_operation).to receive(:refuse_overtaken!).and_wrap_original do |original, **args|
          unless done
            done = true
            described_operation.call(db: auth_db, account_id: row[:id], link: 'email_auth')
          end
          original.call(**args)
        end
        yield
        expect(done).to be(true)
      end

      # So that a sign-in is complete, and can set up what comes next.
      def remove_second_factors
        %i[account_otp_keys account_recovery_codes account_webauthn_keys].each { |table| auth_db[table].delete }
      end

      let(:described_operation) { Auth::Operations::RemoveUnprovenAccess }

      it 'refuses the SSO sign-in of the provider that opened the account', :aggregate_failures do
        overtake_at_next_check { sso_sign_in(first_uid, email_verified: false) }

        expect(last_response.status).to eq(503)
        expect(signed_in?).to be(false)
      end

      it 'connects no identity for a session from before', :aggregate_failures do
        account_id = row[:id]
        sso_sign_in(first_uid, email_verified: false)
        Onetime::Session::Sidecar.write(session_cookie, 'sso_connect_intent', {
          'account_id' => account_id, 'surface' => Onetime::Session::Surface.for_env(last_request.env), 'at' => Time.now.utc.to_i
        })

        overtake_at_next_check { sso_sign_in('connected-late', email_verified: false) }

        expect(last_response.status).to eq(503)
        expect(sign_in_methods[:identities]).not_to include('connected-late')
      end

      it 'refuses a password sign-in and the identity that comes with it', :aggregate_failures do
        require 'argon2'
        hash = Argon2::Password.new(t_cost: 1, m_cost: 5, p_cost: 1).create(AuthTestConstants::TEST_PASSWORD)
        remove_second_factors
        auth_db[:account_password_hashes].insert(id: row[:id], password_hash: hash)
        token = mint_link_challenge(email: email, uid: 'linked-late', account_id: row[:id]).token

        overtake_at_next_check { post_link_sso(token: token, password: AuthTestConstants::TEST_PASSWORD) }

        expect(last_response.status).to eq(503)
        expect(sign_in_methods[:identities]).not_to include('linked-late')
        expect(signed_in?).to be(false)
      end

      # The hash is back after the rollback of the request, and is the old one.
      it 'refuses the new password that a session from before chooses', :aggregate_failures do
        require 'argon2'
        old_password = AuthTestConstants::TEST_PASSWORD
        old_hash     = Argon2::Password.new(t_cost: 1, m_cost: 5, p_cost: 1).create(old_password)
        remove_second_factors
        hashes = auth_db[:account_password_hashes].where(id: row[:id])
        hashes.delete
        auth_db[:account_password_hashes].insert(id: row[:id], password_hash: old_hash)
        sso_sign_in(first_uid, email_verified: false)

        overtake_at_next_check do
          csrf_json_post('/auth/change-password', password: old_password, 'new-password': new_password)
        end

        expect(last_response.status).to eq(503)
        expect(hashes.select_map(:password_hash)).to eq([old_hash])
      end

      it 'refuses the setup of an authenticator', :aggregate_failures do
        remove_second_factors
        sso_sign_in(first_uid, email_verified: false)
        csrf_json_post('/auth/otp-setup', {})
        secret = json_body['otp_setup']

        overtake_at_next_check do
          csrf_json_post(
            '/auth/otp-setup',
            otp_setup: secret,
            otp_raw_secret: json_body['otp_raw_secret'],
            otp_code: ROTP::TOTP.new(secret).now,
          )
        end

        expect(last_response.status).to eq(503)
        expect(sign_in_methods[:otp]).to eq(0)
      end

      it 'refuses new recovery codes', :aggregate_failures do
        remove_second_factors
        sso_sign_in(first_uid, email_verified: false)
        csrf_json_post('/auth/otp-setup', {})
        setup = json_body
        csrf_json_post(
          '/auth/otp-setup',
          otp_setup: setup['otp_setup'],
          otp_raw_secret: setup['otp_raw_secret'],
          otp_code: ROTP::TOTP.new(setup['otp_setup']).now,
        )
        expect(last_response.status).to eq(200), last_response.body
        codes = auth_db[:account_recovery_codes].where(id: row[:id]).select_order_map(:code)

        overtake_at_next_check { csrf_json_post('/auth/recovery-codes', add: 'true') }

        expect(last_response.status).to eq(503), last_response.body
        expect(json_body).not_to have_key('codes')
        # The rollback brings back what the removal deleted (see above).
        expect(auth_db[:account_recovery_codes].where(id: row[:id]).select_order_map(:code)).to eq(codes)
      end
    end

    it 'keeps the removal when the identity of an emailed SSO link belongs to another account', :aggregate_failures do
      other = seed_existing_account(unique_test_email('other-owner'))
      identities.insert(account_id: other, provider: 'oidc', issuer: 'https://issuer.example.com', uid: 'taken-uid')

      expect(confirm_sso_link('taken-uid').status).to eq(409)

      expect(signed_in?).to be(false)
      expect(sign_in_methods).to eq(nothing_left)
      expect_owner_told
    end

    it 'keeps them when an operator has verified the account', :aggregate_failures do
      Auth::Operations::Customers::SetVerification.new(
        customer: customer, verified: true, actor: 'spec', verified_by: 'cli_provision',
      ).call
      before = sign_in_methods

      expect(reset_password.status).to eq(200), last_response.body

      expect(sign_in_methods).to eq(before.merge(api_key: false))
      expect(notices).to be_empty
    end
  end

  it 'keeps the sign-in methods of an account whose provider vouched for the address', :aggregate_failures do
    open_account(email_verified: true)
    set_up_sign_in_methods
    before = sign_in_methods

    expect(reset_password.status).to eq(200), last_response.body

    expect(sign_in_methods).to eq(before.merge(api_key: false))
    expect(notices).to be_empty
  end
end
