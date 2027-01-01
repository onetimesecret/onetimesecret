# apps/web/auth/spec/integration/full/sign_in_during_second_factor_setup_on_postgres_spec.rb
#
# frozen_string_literal: true

# A password sign-in at the same moment as the setup of the first second
# factor, in both orders. Either the sign-in is asked for the new factor, or
# the setup ends its session. Only PostgreSQL can show this: SQLite runs the
# transactions one at a time.
#
# The full-pg lane starts the app without the MFA features, so this builds a
# small app from the production modules, as
# regenerate_recovery_codes_on_postgres_spec.rb does.
#
# Run: tests/lanes/run full-pg --only apps/web/auth/spec/integration/full/sign_in_during_second_factor_setup_on_postgres_spec.rb

require_relative '../../spec_helper'
require 'rack/test'
require 'rotp'
require 'webauthn'
require 'webauthn/fake_client'

RSpec.describe 'Sign-in during the setup of a second factor, on PostgreSQL',
  :postgres_database, type: :integration do
  before(:all) { boot_onetime_app }

  let(:db) { test_db }
  let(:password) { AuthTestConstants::TEST_PASSWORD }
  let(:email) { "setup-during-sign-in-#{SecureRandom.hex(6)}@example.com" }
  let!(:account_id) do
    id = db[:accounts].insert(email: email, status_id: AuthTestConstants::STATUS_VERIFIED)
    db[:account_password_hashes].insert(id: id, password_hash: BCrypt::Password.create(password, cost: 4))
    id
  end

  let(:app) do
    app_db = db

    Class.new(Roda) do
      plugin :sessions, secret: SecureRandom.hex(64)
      plugin :json
      plugin :json_parser, content_type_regexp: %r{\Aapplication/json\b}i
      plugin :halt

      plugin :rodauth do
        db app_db
        enable :base, :json, :login, :logout
        RodauthTestHelper.configure_defaults(self)
        only_json? true
        login_column :email

        Auth::Config::Features::ActiveSessions.configure(self)
        Auth::Config::Features::MFA.configure(self)
        Auth::Config::Features::WebAuthn.configure(self)
        send_email { |_| nil }
        webauthn_rp_id 'example.org'
        webauthn_origin 'http://example.org'
        Auth::Config::Features::AuditLogging.configure(self)
        Auth::Config::Hooks::Login.configure(self)
        Auth::Config::Hooks::MFA.configure(self)
        Auth::Config::Hooks::WebAuthn.configure(self)
        Auth::Config::Hooks::TwoFactor.configure(self)
        before_logout { Auth::Logging.log_auth_event(:before_logout) }
      end

      route(&:rodauth)
    end
  end

  # The browser that sets the factor up, and the one that signs in meanwhile.
  let(:owner) { Rack::Test::Session.new(app) }
  let(:other) { Rack::Test::Session.new(app) }

  before { allow(Onetime::Jobs::Publisher).to receive(:enqueue_email).and_return(true) }

  def post_json(browser, path, **body)
    browser.post(path, body.to_json, 'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'application/json')
    JSON.parse(browser.last_response.body)
  end

  def sign_in(browser)
    post_json(browser, '/login', login: email, password: password).tap do
      expect(browser.last_response.status).to eq(200), browser.last_response.body
    end
  end

  def session_rows
    db[:account_active_session_keys].where(account_id: account_id).select_map(:session_id)
  end

  # The first request that reaches `event` waits there, inside its transaction,
  # while the block runs its own request.
  def while_held_at(event, request)
    reached = Queue.new
    held    = false
    allow(Auth::Logging).to receive(:log_auth_event).and_wrap_original do |original, name, **args|
      original.call(name, **args)
      if name == event && !held
        held = true
        reached << true
        sleep 0.7
      end
    end
    # rubocop:disable-next ThreadSafety/NewThread -- the second connection is the subject
    first = Thread.new do
      request.call
    ensure
      reached << false
    end
    expect(reached.pop).to be(true), "the first request did not reach #{event}"
    result = yield
    first.value
    result
  end

  def authenticator_setup
    setup  = post_json(owner, '/otp-setup')
    secret = setup.fetch('otp_setup')
    lambda do
      post_json(
        owner,
        '/otp-setup',
        otp_setup: secret,
        otp_raw_secret: setup.fetch('otp_raw_secret'),
        otp_code: ROTP::TOTP.new(secret).now,
        password: password,
      )
    end
  end

  def passkey_setup
    setup     = post_json(owner, '/webauthn-setup', password: password)
    challenge = setup.fetch('webauthn_setup_challenge')
    passkey   = WebAuthn::FakeClient.new('http://example.org').create(challenge: challenge, rp_id: 'example.org')
    lambda do
      post_json(
        owner,
        '/webauthn-setup',
        webauthn_setup: passkey,
        webauthn_setup_challenge: challenge,
        webauthn_setup_challenge_hmac: setup.fetch('webauthn_setup_challenge_hmac'),
        password: password,
      )
    end
  end

  # The event is one that the setup logs after the factor is stored and before
  # the commit.
  { authenticator: :mfa_setup_success, passkey: :session_rotation_skipped }.each do |factor, end_of_setup|
    context "with #{factor == :passkey ? 'a passkey' : 'an authenticator app'}" do
      let!(:setup) do
        sign_in(owner)
        send(:"#{factor}_setup")
      end

      it 'asks a sign-in that comes during the setup for the new factor', :aggregate_failures do
        answer = while_held_at(end_of_setup, setup) { sign_in(other) }

        expect(owner.last_response.status).to eq(200), owner.last_response.body
        expect(answer['mfa_required']).to be(true)
      end

      it 'ends the session of a sign-in that the setup overtakes', :aggregate_failures do
        owner_row = session_rows
        expect(owner_row.length).to eq(1)

        while_held_at(:session_sync_start, -> { sign_in(other) }) { setup.call }

        expect(owner.last_response.status).to eq(200), owner.last_response.body
        expect(JSON.parse(other.last_response.body)['mfa_required']).to be_nil
        expect(session_rows).to eq(owner_row)
      end

      # The sign-out has deleted its session row when it writes the audit log,
      # whose row refers to the account.
      it 'completes when another browser signs out at the same moment', :aggregate_failures do
        owner_row = session_rows
        sign_in(other)

        while_held_at(:before_logout, -> { post_json(other, '/logout') }) { setup.call }

        expect(owner.last_response.status).to eq(200), owner.last_response.body
        expect(other.last_response.status).to eq(200), other.last_response.body
        expect(session_rows).to eq(owner_row)
      end
    end
  end

  # The passkey is the first factor by the time that it is stored, and not yet
  # when its request begins.
  it 'leaves no session without a factor when the authenticator is removed at the same moment', :aggregate_failures do
    sign_in(owner)
    authenticator_setup.call
    expect(owner.last_response.status).to eq(200), owner.last_response.body
    setup     = passkey_setup
    owner_row = session_rows
    answer    = nil
    requests  = []

    db.transaction do
      db[:accounts].where(id: account_id).for_update.get(:id)
      db[:account_otp_keys].where(id: account_id).delete
      db[:account_recovery_codes].where(id: account_id).delete
      [-> { answer = sign_in(other) }, setup].each do |request|
        # rubocop:disable-next ThreadSafety/NewThread -- the second connection is the subject
        requests << Thread.new(&request)
        sleep 0.5 # it reaches the account row and waits there
      end
    end
    requests.each(&:join)

    expect(owner.last_response.status).to eq(200), owner.last_response.body
    expect(answer['mfa_required']).to be_nil
    expect(session_rows).to eq(owner_row)
  end
end
