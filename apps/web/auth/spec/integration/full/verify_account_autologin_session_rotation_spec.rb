# apps/web/auth/spec/integration/full/verify_account_autologin_session_rotation_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration (full mode)
# =============================================================================
#
# Verify-account autologin starts a new session id (#4466).
#
# Following the emailed verification key signs the new account in:
# verify_account_autologin? is Rodauth's default true (not overridden in
# apps/web/auth/config/features/account_management.rb), and the route calls
# autologin_session -> login_session -> update_session -> clear_session,
# which this app overrides to `session.destroy` (apps/web/auth/config/base.rb).
# These examples sign up, follow the key from the delivered email with an
# anonymous session already stored under the browser's cookie, and check the
# outcome: the signed-in session lives under a new id, the old id's blob is
# gone, and the old cookie is not signed in.
#
# "Signed in" here is Rodauth's: the autologin never fires after_login, so
# Auth::Operations::SyncSession does not write the app-level `authenticated`
# flag, and the session is served by the /auth routes (`account_id`, checked
# through Auth::SessionRecheck), not by the Otto `sessionauth` routes
# (apps/web/auth/session_recheck.rb, "Autologin sessions"). So the
# signed-in check is GET /auth/account.json.
#
# The lanes boot verify_account OFF (spec/support/auth_mode_helpers.rb
# MockAuthConfig), and Auth::Config is configured once per process. So, as in
# public_host_email_link_spec.rb, the examples run against a router subclass
# with the production verify-account modules applied, leaving the shared
# router untouched.
#
# Assertions follow spec/integration/full/active_sessions_spec.rb
# ('session rotation on HTTP signup (#4393)').
#
# RUN:
#   tests/lanes/run full-sqlite \
#     --only apps/web/auth/spec/integration/full/verify_account_autologin_session_rotation_spec.rb
# =============================================================================

require_relative '../../spec_helper'
require 'rack/test'
require 'auth/operations/customers/expire_unverified'

RSpec.describe 'Verify-account autologin starts a new session id (#4466)', type: :integration do
  include Rack::Test::Methods

  before(:all) { boot_onetime_app }

  let(:password) { 'VerifyRotation-Password123!' }
  let(:passkey_subflag) { false }
  let(:account_email) { unique_test_email('verify-rotation') }
  let(:store) { Onetime::Operations::Sessions::Store }
  let(:db) { Familia.dbclient }

  before do
    allow(Onetime.auth_config).to receive(:verify_account_enabled?).and_return(true)
    allow(Onetime.auth_config).to receive(:webauthn_enabled?).and_return(false)
    allow(Onetime.auth_config).to receive(:webauthn_verify_account_enabled?).and_return(passkey_subflag)
    router = Class.new(Auth::Router)
    router.plugin :rodauth do
      Auth::Config::Features::AccountManagement.configure(self)
      Auth::Config::Email::VerifyAccount.configure(self)
      Auth::Config::Hooks::Account.configure(self)
    end
    allow_any_instance_of(Auth::Application).to receive(:build_router).and_return(router) # rubocop:disable RSpec/AnyInstance
    @verify_app = build_rack_app

    # The delivery seam: the rendered verification email, as the publisher
    # would receive it.
    @delivered = []
    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email_raw) do |email, **_kwargs|
      @delivered << email
      true
    end
  end

  after do
    Onetime::Customer.find_by_email(OT::Utils.normalize_email(account_email))&.destroy!
  rescue StandardError
    nil
  end

  def app
    @verify_app || super
  end

  def current_sid
    rack_mock_session.cookie_jar['onetime.session']
  end

  def blob_for(sid)
    key = store.find_key(db, sid)
    key && store.load_data(db, key, codec: Onetime::Session::Codec.from_config)
  end

  # Status of GET /auth/account.json (a Rodauth login-required route) for the
  # given cookie, on a fresh cookie jar so the current one is untouched.
  def rodauth_account_status_for(sid)
    other = Rack::Test::Session.new(Rack::MockSession.new(app))
    other.set_cookie "onetime.session=#{sid}"
    other.get '/auth/account.json', {}, { 'HTTP_ACCEPT' => 'application/json' }
    other.last_response.status
  end

  # The key from the one delivered verification email.
  def emailed_verify_key
    expect(@delivered.size).to eq(1), "expected one delivered email, got #{@delivered.size}"
    link = @delivered.first[:body].to_s[%r{https?://\S+?/verify-account\?key=\S+}]
    expect(link).not_to be_nil, 'missing /verify-account link in the delivered email'
    Rack::Utils.parse_query(URI.parse(link).query).fetch('key')
  end

  def sign_up!(submitted_password: nil)
    clear_cookies
    payload = { login: account_email }
    payload[:password] = submitted_password if submitted_password
    csrf_json_post('/auth/create-account', payload)
    expect(last_response.status).to eq(200), last_response.body
    expect(json_body['next_action']).to eq('verify_email')

    account = auth_db[:accounts].where(email: OT::Utils.normalize_email(account_email)).first
    expect(account[:status_id]).to eq(AuthTestConstants::STATUS_UNVERIFIED)
    expect(auth_db[:account_password_hashes].where(id: account[:id]).count).to eq(0)
    account
  end

  it 'keeps the account pending and key valid until the mailbox holder supplies a password' do
    account = sign_up!
    key     = emailed_verify_key
    csrf_json_post('/auth/verify-account', key: key)
    expect(last_response.status).to eq(422)
    expect(auth_db[:accounts].where(id: account[:id]).get(:status_id)).to eq(AuthTestConstants::STATUS_UNVERIFIED)
    expect(auth_db[:account_verification_keys].where(id: account[:id]).count).to eq(1)

    csrf_json_post('/auth/verify-account', key: key, password: password)
    expect(last_response.status).to eq(200), last_response.body
    expect(auth_db[:account_password_hashes].where(id: account[:id]).count).to eq(1)
  end

  it 'accepts only the password chosen by the mailbox holder after verification' do
    sign_up!(submitted_password: password)
    csrf_json_post('/auth/verify-account', key: emailed_verify_key, password: 'MailboxOwner-Password123!')
    expect(last_response.status).to eq(200), last_response.body

    clear_cookies
    csrf_json_post('/auth/login', login: account_email, password: password)
    expect(last_response.status).not_to eq(200)

    clear_cookies
    csrf_json_post('/auth/login', login: account_email, password: 'MailboxOwner-Password123!')
    expect(last_response.status).to eq(200), last_response.body
  end

  it 'replaces a password that release 0.27.0 stored at sign-up', :aggregate_failures do
    account = sign_up!
    auth_db[:account_password_hashes].insert(
      id: account[:id],
      password_hash: Argon2::Password.new(t_cost: 1, m_cost: 5, p_cost: 1).create(password),
    )

    csrf_json_post('/auth/verify-account', key: emailed_verify_key, password: 'MailboxOwner-Password123!')
    expect(last_response.status).to eq(200), last_response.body

    clear_cookies
    csrf_json_post('/auth/login', login: account_email, password: password)
    expect(last_response.status).to eq(401)

    clear_cookies
    csrf_json_post('/auth/login', login: account_email, password: 'MailboxOwner-Password123!')
    expect(last_response.status).to eq(200), last_response.body
  end

  it 'drops a password that release 0.27.0 stored at sign-up when an operator verifies', :aggregate_failures do
    require 'auth/operations/customers/set_verification'
    account  = sign_up!
    auth_db[:account_password_hashes].insert(
      id: account[:id],
      password_hash: Argon2::Password.new(t_cost: 1, m_cost: 5, p_cost: 1).create(password),
    )
    # The login route falls back to a password on the customer record.
    customer = Onetime::Customer.find_by_extid(account[:external_id])
    customer.update_passphrase(password, algorithm: :argon2)
    customer.save

    operation = Auth::Operations::Customers::SetVerification.new(
      customer: customer, verified: true, actor: 'spec', verified_by: 'colonel_admin',
    )
    expect(operation.call).to eq(:success)
    expect(operation.sign_up_password_removed?).to be(true)
    expect(Onetime::Customer.find_by_extid(account[:external_id]).has_passphrase?).to be(false)
    expect(auth_db[:accounts].where(id: account[:id]).get(:status_id)).to eq(AuthTestConstants::STATUS_VERIFIED)
    # The operator is told that the owner needs the password reset.
    expect(operation.no_sign_in_method?).to be(true)

    clear_cookies
    csrf_json_post('/auth/login', login: account_email, password: password)
    expect(last_response.status).to eq(401)
  end

  # The bodies the verification page branches on (VerifyAccount.vue through
  # useAuth.verifyAccount). Rodauth answers every failure on this route with
  # the same message, so the page tells them apart by the rest of the body:
  # `reason` for a key that matches no pending account, `field-error` for a
  # password that fails the rules.
  describe 'failure responses' do
    let(:invalid_key_body) do
      { 'error' => 'Unable to verify account', 'reason' => 'invalid_verify_account_key' }
    end

    it 'names the reason when the key matches no pending account', :aggregate_failures do
      account = sign_up!
      csrf_json_post('/auth/verify-account', key: "#{account[:id]}_not-the-emailed-key", password: password)
      expect(last_response.status).to eq(401)
      expect(json_body).to eq(invalid_key_body)
      expect(auth_db[:accounts].where(id: account[:id]).get(:status_id)).to eq(AuthTestConstants::STATUS_UNVERIFIED)
    end

    it 'answers a key that was already used like any other invalid key', :aggregate_failures do
      sign_up!
      key = emailed_verify_key
      csrf_json_post('/auth/verify-account', key: key, password: password)
      expect(last_response.status).to eq(200), last_response.body

      # The link opened again, in the same browser and in another one.
      csrf_json_post('/auth/verify-account', key: key, password: password)
      expect(last_response.status).to eq(401)
      expect(json_body).to eq(invalid_key_body)

      clear_cookies
      csrf_json_post('/auth/verify-account', key: key, password: password)
      expect(last_response.status).to eq(401)
      expect(json_body).to eq(invalid_key_body)
    end

    it 'reports a password that fails the rules as a field error, without the key reason', :aggregate_failures do
      account = sign_up!
      csrf_json_post('/auth/verify-account', key: emailed_verify_key, password: 'short')
      expect(last_response.status).to eq(422)
      expect(json_body).to eq(
        'error' => 'Unable to verify account',
        'field-error' => ['password', 'invalid password, does not meet requirements (minimum 8 characters)'],
      )
      expect(auth_db[:accounts].where(id: account[:id]).get(:status_id)).to eq(AuthTestConstants::STATUS_UNVERIFIED)
      expect(auth_db[:account_verification_keys].where(id: account[:id]).count).to eq(1)
    end

    # The unverified deadline (Customer::Features::UnverifiedExpiration) is
    # the moment the account is due for removal. The emailed key stops
    # working then, whether or not the scheduled job has removed the account
    # yet (it runs hourly, and an install can run without a scheduler).
    describe 'at the unverified deadline' do
      def customer_of(account)
        Onetime::Customer.find_by_extid(account[:external_id])
      end

      after { Onetime::Customer.cancel_unverified_expiration(@deadline_objid) if @deadline_objid }

      it 'refuses the emailed key like any other invalid key', :aggregate_failures do
        account         = sign_up!
        key             = emailed_verify_key
        customer        = customer_of(account)
        @deadline_objid = customer.objid
        expect(customer.unverified_expiration_at).to be > Familia.now.to_i

        Onetime::Customer.schedule_unverified_expiration(customer.objid, Familia.now.to_i - 1)

        csrf_json_post('/auth/verify-account', key: key, password: password)
        expect(last_response.status).to eq(401)
        expect(json_body).to eq(invalid_key_body)
        expect(auth_db[:accounts].where(id: account[:id]).get(:status_id)).to eq(AuthTestConstants::STATUS_UNVERIFIED)
        expect(auth_db[:account_password_hashes].where(id: account[:id]).count).to eq(0)
        expect(customer_of(account).account_verified?).to be(false)
      end

      # A removal that does not complete is tried again RETRY_AFTER later
      # (Auth::Operations::Customers::ExpireUnverified). The wait must not
      # move the deadline the key is judged by: the key would work again
      # until the next attempt, each time a removal is put off (review
      # finding G05-C1).
      it 'still refuses the key after the scheduled removal was put off', :aggregate_failures do
        account         = sign_up!
        key             = emailed_verify_key
        customer        = customer_of(account)
        @deadline_objid = customer.objid
        deadline        = Familia.now.to_i - 60
        Onetime::Customer.schedule_unverified_expiration(customer.objid, deadline)

        # The run is for this account alone: the lane datastore can have due
        # accounts of other examples (review finding G05-V2-3).
        allow(Onetime::Customer).to receive(:unverified_expirations_due).and_wrap_original do |original, now:, **|
          original.call(now: now, limit: 10_000) & [customer.objid]
        end
        allow(Auth::Operations::Customers::Purge).to receive(:new).and_raise(StandardError, 'the purge stopped')
        removal = Auth::Operations::Customers::ExpireUnverified.new(dry_run: false).call
        expect(removal.results).to contain_exactly(include(objid: customer.objid, status: :deferred))
        expect(auth_db[:accounts].where(id: account[:id]).count).to eq(1)
        expect(customer.unverified_expiration_at).to eq(deadline)

        csrf_json_post('/auth/verify-account', key: key, password: password)
        expect(last_response.status).to eq(401)
        expect(json_body).to eq(invalid_key_body)
        expect(auth_db[:accounts].where(id: account[:id]).get(:status_id)).to eq(AuthTestConstants::STATUS_UNVERIFIED)
        expect(auth_db[:account_password_hashes].where(id: account[:id]).count).to eq(0)
      end

      it 'accepts the key of an account that has no deadline' do
        account  = sign_up!
        key      = emailed_verify_key
        customer = customer_of(account)
        Onetime::Customer.cancel_unverified_expiration(customer.objid)

        csrf_json_post('/auth/verify-account', key: key, password: password)
        expect(last_response.status).to eq(200), last_response.body
        expect(auth_db[:accounts].where(id: account[:id]).get(:status_id)).to eq(AuthTestConstants::STATUS_VERIFIED)
      end
    end

    # The key has a deadline of its own (review finding G06-V1-1), so the
    # emailed link of an account with no unverified deadline stops working
    # too: expiry turned off, or an account un-verified later. It runs from
    # requested_at and is compared by the database, so these examples run on
    # both SQLite and PostgreSQL.
    describe 'at the deadline of the key' do
      def age_key(account, seconds)
        auth_db[:account_verification_keys].where(id: account[:id])
          .update(requested_at: Sequel.date_sub(Sequel::CURRENT_TIMESTAMP, seconds: seconds))
      end

      def sign_up_without_account_deadline(ttl)
        allow(Onetime::Customer).to receive(:unverified_account_ttl).and_return(ttl)
        sign_up!.tap do |account|
          customer = Onetime::Customer.find_by_extid(account[:external_id])
          Onetime::Customer.cancel_unverified_expiration(customer.objid)
        end
      end

      def expect_key_refused(account)
        csrf_json_post('/auth/verify-account', key: emailed_verify_key, password: password)
        expect(last_response.status).to eq(401)
        expect(json_body).to eq(invalid_key_body)
        expect(auth_db[:accounts].where(id: account[:id]).get(:status_id)).to eq(AuthTestConstants::STATUS_UNVERIFIED)
        expect(auth_db[:account_password_hashes].where(id: account[:id]).count).to eq(0)
      end

      it 'refuses the key seven days after it was issued when unverified accounts do not expire', :aggregate_failures do
        account = sign_up_without_account_deadline(0)
        age_key(account, (7 * 86_400) + 60)

        expect_key_refused(account)
      end

      it 'accepts the key until then' do
        account = sign_up_without_account_deadline(0)
        age_key(account, (7 * 86_400) - 60)

        csrf_json_post('/auth/verify-account', key: emailed_verify_key, password: password)
        expect(last_response.status).to eq(200), last_response.body
        expect(auth_db[:accounts].where(id: account[:id]).get(:status_id)).to eq(AuthTestConstants::STATUS_VERIFIED)
      end

      it 'uses the configured account period when there is one', :aggregate_failures do
        account = sign_up_without_account_deadline(3600)
        age_key(account, 3660)

        expect_key_refused(account)
      end

      it 'gives a resent key a deadline of its own', :aggregate_failures do
        account = sign_up_without_account_deadline(0)
        first   = emailed_verify_key
        age_key(account, (7 * 86_400) + 60)
        auth_db[:account_verification_keys].where(id: account[:id]).update(email_last_sent: Time.now - 3600)
        Onetime::Security::VerificationEmailWindow.reset!(account_email)
        @delivered.clear

        clear_cookies
        csrf_json_post('/auth/verify-account-resend', login: account_email)
        expect(last_response.status).to eq(200), last_response.body

        csrf_json_post('/auth/verify-account', key: first, password: password)
        expect(last_response.status).to eq(401)
        csrf_json_post('/auth/verify-account', key: emailed_verify_key, password: password)
        expect(last_response.status).to eq(200), last_response.body
      end
    end
  end

  context 'when the passkey verification subflag is set but WebAuthn is disabled' do
    let(:passkey_subflag) { true }

    it 'still writes the password only when the mailbox holder verifies' do
      account = sign_up!
      csrf_json_post('/auth/verify-account', key: emailed_verify_key, password: password)
      expect(last_response.status).to eq(200), last_response.body
      expect(auth_db[:account_password_hashes].where(id: account[:id]).count).to eq(1)
    end
  end

  it 'signs the verified account in under a new id and ends the old one', :aggregate_failures do
    account = sign_up!
    key     = emailed_verify_key

    # The anonymous session the browser holds when it follows the link,
    # stored server-side and not signed in.
    fetch_csrf_token
    old_sid = current_sid
    expect(old_sid).not_to be_nil
    expect(blob_for(old_sid)).not_to be_nil
    expect(blob_for(old_sid)['authenticated']).not_to be(true)

    csrf_json_post('/auth/verify-account', key: key, password: password)
    expect(last_response.status).to eq(200), last_response.body
    expect(auth_db[:accounts].where(id: account[:id]).get(:status_id)).to eq(AuthTestConstants::STATUS_VERIFIED)

    new_sid = current_sid
    expect(new_sid).not_to be_nil
    expect(new_sid).not_to eq(old_sid)
    expect(store.find_key(db, old_sid)).to be_nil
    expect(Onetime::Session::Ended.ended?(old_sid)).to be(true)

    blob = blob_for(new_sid)
    expect(blob).to include('account_id' => account[:id], 'autologin_type' => 'verify_account')
    expect(blob['active_session_id_hmac']).not_to be_nil

    expect(rodauth_account_status_for(new_sid)).to eq(200)
    expect(rodauth_account_status_for(old_sid)).to eq(401)
  end

  # The autologin session reaches the router as :not_authenticated, before
  # the evaluator's suspension check, so Auth::SessionRecheck asks for the
  # account's suspension itself. A suspended account that follows its
  # verification link must not reach the login-required routes (account,
  # change-password, passkeys, close-account) on the session it gets.
  it 'does not let a suspended account use its autologin session', :aggregate_failures do
    sign_up!
    key      = emailed_verify_key
    customer = Onetime::Customer.find_by_email(OT::Utils.normalize_email(account_email))
    expect(customer).not_to be_nil
    Auth::Operations::Customers::SetSuspension.new(
      customer: customer, suspended: true, actor: 'verify-autologin-spec',
    ).call

    fetch_csrf_token
    csrf_json_post('/auth/verify-account', key: key, password: password)
    expect(last_response.status).to eq(200), last_response.body
    new_sid = current_sid

    expect(rodauth_account_status_for(new_sid)).to eq(401)
    # The router destroyed the session on that request, as it does for every
    # suspended session.
    expect(blob_for(new_sid).to_h['account_id']).to be_nil
  end

  # An account created before the external_id backfill is matched by email,
  # as Hooks::Account.resolve_customer matches it.
  it 'does not let a suspended account with no external_id use its autologin session', :aggregate_failures do
    account  = sign_up!
    key      = emailed_verify_key
    customer = Onetime::Customer.find_by_email(OT::Utils.normalize_email(account_email))
    expect(customer).not_to be_nil
    Auth::Operations::Customers::SetSuspension.new(
      customer: customer, suspended: true, actor: 'verify-autologin-spec',
    ).call
    Auth::Database.connection[:accounts].where(id: account[:id]).update(external_id: nil)

    fetch_csrf_token
    csrf_json_post('/auth/verify-account', key: key, password: password)
    expect(last_response.status).to eq(200), last_response.body
    new_sid = current_sid

    expect(rodauth_account_status_for(new_sid)).to eq(401)
    expect(blob_for(new_sid).to_h['account_id']).to be_nil
  end

  # useAuth.verifyAccount sends the browser to /signin, and the password
  # login posts on the autologin cookie. Rodauth counts that session as
  # logged in, so `already_logged_in` (config/base.rb) is consulted; it must
  # not refuse a session the app has not marked authenticated.
  it 'lets the password login the SPA sends next complete on the autologin cookie', :aggregate_failures do
    account = sign_up!
    fetch_csrf_token
    csrf_json_post('/auth/verify-account', key: emailed_verify_key, password: password)
    expect(last_response.status).to eq(200), last_response.body
    expect(blob_for(current_sid)).to include('account_id' => account[:id])
    expect(blob_for(current_sid)['authenticated']).not_to be(true)

    csrf_json_post('/auth/login', login: account_email, password: password)
    expect(last_response.status).to eq(200), last_response.body
    expect(blob_for(current_sid)).to include('account_id' => account[:id], 'authenticated' => true)
  end
end
