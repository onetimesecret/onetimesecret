# apps/web/auth/spec/integration/full_webauthn_verify/legacy_password_modification_gate_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration (full mode, passkey lane, MFA off)
# =============================================================================
#
# An install that moved from simple to full mode has accounts whose password is
# still on the customer record in Redis (config/overrides/password_migration.rb
# moves it at the first use). Rodauth's has_password? reads
# account_password_hashes only, so to it such an account has no password, and
# an account with no password is not asked for one. The routes that change the
# account must ask for the password in Redis all the same, whichever features
# the install has on.
#
# The person is signed in by something other than the password: a password
# sign-in would have moved it.
#
# WHY THIS LANE: it boots with MFA off, the default of an install
# (etc/defaults/auth.defaults.yaml). In the other full-mode lanes
# AuthModeHelpers::MockAuthConfig has it on.
#
# RUN:
#   tests/lanes/run full-webauthn-verify \
#     --only apps/web/auth/spec/integration/full_webauthn_verify/legacy_password_modification_gate_spec.rb
# =============================================================================

require_relative '../../spec_helper'
require_relative '../../support/domains_enabled_context'
require_relative '../../support/webauthn_flow_helper'

RSpec.describe 'Account changes with a password that is still in Redis',
  :full_auth_mode, type: :integration,
  lane_env: { 'AUTH_WEBAUTHN_VERIFY_ACCOUNT' => 'true', 'AUTH_MFA_ENABLED' => 'false' } do
  include WebauthnFlowHelper

  before(:all) { boot_onetime_app }

  include_context 'domains enabled'

  let(:email) { unique_test_email('legacy-gate') }
  let(:password) { AuthTestConstants::TEST_PASSWORD }
  let(:new_password) { "Changed-#{SecureRandom.hex(8)}" }
  let(:account_id) { seed_account_with_password(email) }
  let(:hashes) { auth_db[:account_password_hashes].where(id: account_id) }
  let(:customer) { Onetime::Customer.find_by_email(OT::Utils.normalize_email(email)) }

  after do
    Onetime::Customer.find_by_email(OT::Utils.normalize_email(email))&.destroy!
  rescue StandardError
    nil
  end

  # A signed-in session on an account without a row in account_password_hashes.
  def sign_in_without_a_password_hash
    csrf_login(email)
    hashes.delete
  end

  def status_id
    auth_db[:accounts].where(id: account_id).get(:status_id)
  end

  it 'boots without MFA' do
    expect(Auth::Config.features).not_to include(:otp, :recovery_codes)
  end

  context 'when the password is on the customer record' do
    before do
      account_id
      customer.update_passphrase!(password)
      sign_in_without_a_password_hash
    end

    [{}, { password: 'not-the-password' }].each do |given|
      sent = given.empty? ? 'no password' : 'a wrong password'

      it "refuses a password change with #{sent}", :aggregate_failures do
        csrf_json_post('/auth/change-password', given.merge('new-password': new_password))

        expect(last_response.status).to eq(401), last_response.body
        expect(json_body['field-error']&.first).to eq('password')
        expect(hashes.count).to eq(0)
        expect(customer.passphrase?(password)).to be(true)
      end

      it "refuses to close the account with #{sent}", :aggregate_failures do
        csrf_json_post('/auth/close-account', given)

        expect(last_response.status).to eq(401), last_response.body
        expect(status_id).to eq(AuthTestConstants::STATUS_VERIFIED)
      end

      it "refuses to start a passkey registration with #{sent}", :aggregate_failures do
        csrf_json_post('/auth/webauthn-setup', given)

        expect(last_response.status).to eq(401), last_response.body
        expect(json_body['field-error']&.first).to eq('password')
      end
    end

    it 'changes the password when the current one is given', :aggregate_failures do
      csrf_json_post('/auth/change-password', password: password, 'new-password': new_password)

      expect(last_response.status).to eq(200), last_response.body
      expect(hashes.count).to eq(1)

      clear_cookies
      csrf_json_post('/auth/login', login: email, password: password)
      expect(last_response.status).to eq(401), last_response.body
      csrf_login(email, password: new_password)
    end

    it 'closes the account when the password is given', :aggregate_failures do
      csrf_json_post('/auth/close-account', password: password)

      expect(last_response.status).to eq(200), last_response.body
      expect(status_id).not_to eq(AuthTestConstants::STATUS_VERIFIED)
    end

    it 'removes a passkey only when the password is given', :aggregate_failures do
      # Registering the passkey and signing in with it take the password, which
      # moves it. Without the row it is on the customer record only, again.
      clear_cookies
      passkey  = register_passkey(canonical_host, email: email)
      login_with_password_and_passkey(canonical_host, email: email, passkey: passkey)
      passkeys = auth_db[:account_webauthn_keys].where(account_id: account_id)
      hashes.delete

      csrf_json_post('/auth/webauthn-remove', webauthn_remove: passkey.webauthn_id)
      expect(last_response.status).to eq(401), last_response.body
      expect(passkeys.count).to eq(1)

      csrf_json_post('/auth/webauthn-remove', webauthn_remove: passkey.webauthn_id, password: password)
      expect(last_response.status).to eq(200), last_response.body
      expect(passkeys.count).to eq(0)
    end

    # The web app shows the field for the current password by this flag.
    it 'reports that the account has a password', :aggregate_failures do
      clear_body_headers
      get '/auth/account', {}, 'HTTP_ACCEPT' => 'application/json'
      expect(json_body).to include('has_password' => true)

      get '/bootstrap/me', {}, 'HTTP_ACCEPT' => 'application/json'
      expect(json_body).to include('authenticated' => true, 'has_password' => true)
    end
  end

  context 'when the account has no password at all' do
    before do
      account_id
      sign_in_without_a_password_hash
    end

    it 'sets a first password without asking for one', :aggregate_failures do
      csrf_json_post('/auth/change-password', 'new-password': new_password)

      expect(last_response.status).to eq(200), last_response.body
      expect(hashes.count).to eq(1)
    end

    # An outage must not read as "no password".
    it 'refuses a password change when Redis cannot say whether there is one', :aggregate_failures do
      allow(Onetime::Customer).to receive(:email_exists?).and_raise(Redis::CannotConnectError)
      csrf_json_post('/auth/change-password', 'new-password': new_password)

      expect(last_response.status).to eq(401), last_response.body
      expect(hashes.count).to eq(0)
    end

    # Nothing vouches for the new sign-in method, and it would start a new
    # admin session.
    context 'when the admin session limit has passed' do
      around do |example|
        original                             = OT.conf.get('site.admin.session')
        OT.conf.get('site.admin')['session'] = { 'enabled' => true, 'absolute_timeout' => 1 }
        example.run
      ensure
        OT.conf.get('site.admin')['session'] = original
      end

      before { sleep 2.1 }

      def add_passkey
        clear_body_headers
        header 'Host', canonical_host
        csrf_json_post('/auth/webauthn-setup')
        options     = json_body
        attestation = WebAuthn::FakeClient.new(passkey_origin(canonical_host)).create(
          challenge: options.fetch('webauthn_setup_challenge'),
          rp_id: options.fetch('webauthn_setup').fetch('rp').fetch('id'),
        )
        csrf_json_post(
          '/auth/webauthn-setup',
          webauthn_setup: attestation,
          webauthn_setup_challenge: options.fetch('webauthn_setup_challenge'),
          webauthn_setup_challenge_hmac: options.fetch('webauthn_setup_challenge_hmac'),
        )
      end

      it 'adds no password and no passkey for a colonel', :aggregate_failures do
        customer.role! 'colonel'

        csrf_json_post('/auth/change-password', 'new-password': new_password)
        expect(last_response.status).to eq(403), last_response.body
        expect(hashes.count).to eq(0)

        add_passkey
        expect(last_response.status).to eq(403), last_response.body
        expect(auth_db[:account_webauthn_keys].where(account_id: account_id).count).to eq(0)
      end

      it 'adds both for a customer', :aggregate_failures do
        add_passkey
        expect(last_response.status).to eq(200), last_response.body

        csrf_json_post('/auth/change-password', 'new-password': new_password)
        expect(last_response.status).to eq(200), last_response.body
      end
    end

    it 'reports that the account has no password', :aggregate_failures do
      clear_body_headers
      get '/auth/account', {}, 'HTTP_ACCEPT' => 'application/json'
      expect(json_body).to include('has_password' => false)

      get '/bootstrap/me', {}, 'HTTP_ACCEPT' => 'application/json'
      expect(json_body).to include('authenticated' => true, 'has_password' => false)
    end
  end
end
