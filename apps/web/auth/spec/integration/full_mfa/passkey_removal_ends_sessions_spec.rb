# apps/web/auth/spec/integration/full_mfa/passkey_removal_ends_sessions_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration (full mode, full-mfa lane)
# =============================================================================
#
# The removal of a passkey ends every other session of the account
# (after_webauthn_remove and after_two_factor_disable,
# config/hooks/webauthn.rb), as a password change does.
# Both use Auth::Config::Hooks::CredentialChange.
#
# Two browsers: one signed in with the passkey alone, one with the password and
# the passkey. The second one removes the passkey.
#
# RUN:
#   tests/lanes/run full-mfa \
#     --only apps/web/auth/spec/integration/full_mfa/passkey_removal_ends_sessions_spec.rb
# =============================================================================

require_relative '../../spec_helper'
require_relative '../../support/mfa_flow_helper'
require_relative '../../support/webauthn_flow_helper'

RSpec.describe 'Passkey removal ends the other sessions', :full_auth_mode, type: :integration do
  include MfaFlowHelper
  include WebauthnFlowHelper

  include_context 'domains enabled'

  let(:email) { unique_test_email('passkey-removal') }
  let!(:account_id) { seed_account_with_password(email) }
  let!(:passkey) { register_passkey(canonical_host, email: email) }

  # The sids of the two browsers, in the order of their sign-in.
  let!(:other_sid) { sign_in_with_passkey_alone.tap { clear_cookies } }
  let!(:own_sid) do
    login_with_password_and_passkey(canonical_host, email: email, passkey: passkey)
    current_sid
  end

  def current_sid
    rack_mock_session.cookie_jar['onetime.session']
  end

  def customer
    Onetime::Customer.find_by_extid(auth_db[:accounts].where(id: account_id).get(:external_id))
  end

  def sign_in_with_passkey_alone
    header 'Host', canonical_host
    csrf_json_post('/auth/webauthn-login', login: email)
    options = json_body
    csrf_json_post(
      '/auth/webauthn-login',
      login: email,
      webauthn_auth: passkey.assert(challenge: options['webauthn_auth_challenge']),
      webauthn_auth_challenge: options['webauthn_auth_challenge'],
      webauthn_auth_challenge_hmac: options['webauthn_auth_challenge_hmac'],
    )
    expect(last_response.status).to eq(200), "webauthn-login: #{last_response.status} #{last_response.body}"
    current_sid
  end

  def remove_passkey
    csrf_json_post(
      '/auth/webauthn-remove',
      webauthn_remove: passkey.webauthn_id,
      password: AuthTestConstants::TEST_PASSWORD,
    )
    last_response
  end

  def passkeys
    auth_db[:account_webauthn_keys].where(account_id: account_id).count
  end

  # GET /api/account/ with the given cookie, on a cookie jar of its own.
  def account_status_for(sid)
    other = Rack::Test::Session.new(Rack::MockSession.new(app))
    other.get(
      '/api/account/',
      {},
      {
        'HTTP_ACCEPT' => 'application/json',
        'HTTP_HOST' => canonical_host,
        'HTTP_COOKIE' => "onetime.session=#{sid}",
      },
    )
    other.last_response.status
  end

  before do
    expect(account_status_for(other_sid)).to eq(200), 'Precondition failed: the passkey session is not signed in'
    expect(account_status_for(own_sid)).to eq(200), 'Precondition failed: the removing session is not signed in'
  end

  it 'signs out the session that the passkey opened and keeps the one that removes it', :aggregate_failures do
    expect(remove_passkey.status).to eq(200), last_response.body
    expect(passkeys).to eq(0)

    expect(account_status_for(other_sid)).to eq(401)
    expect(auth_db[:account_active_session_keys].where(account_id: account_id).count).to eq(1)

    new_sid = current_sid
    expect(new_sid).not_to eq(own_sid)
    expect(account_status_for(own_sid)).to eq(401)
    expect(account_status_for(new_sid)).to eq(200)
    expect(customer.active_sessions.revrange(0, -1)).to eq([new_sid])
  end

  # The deletion finds sessions through an index and can fail. The watermark
  # does not depend on either.
  it 'refuses the other session when its deletion fails', :aggregate_failures do
    allow(Onetime::Operations::Sessions::RevokeAllForCustomerExceptCurrent)
      .to receive(:new).and_raise(Redis::CannotConnectError)
    allow(Auth::Logging).to receive(:log_auth_event).and_call_original

    expect(remove_passkey.status).to eq(200), last_response.body

    expect(account_status_for(other_sid)).to eq(401)
    expect(account_status_for(current_sid)).to eq(200)
    expect(Auth::Logging).to have_received(:log_auth_event)
      .with(:sessions_revoke_FAILED, hash_including(level: :error, hook: :after_webauthn_remove))
  end

  it 'keeps the passkey when the other sessions cannot be refused', :aggregate_failures do
    allow_any_instance_of(Auth::Operations::UpdatePasswordMetadata)
      .to receive(:call).and_raise(Redis::CannotConnectError)

    expect(remove_passkey.status).to eq(500), last_response.body
    expect(passkeys).to eq(1)
    expect(account_status_for(current_sid)).to eq(200)
  end

  describe 'the removal of every second factor' do
    def disable_every_factor
      csrf_json_post('/auth/multifactor-disable', password: AuthTestConstants::TEST_PASSWORD)
      last_response
    end

    it 'signs out the session that the passkey opened', :aggregate_failures do
      expect(disable_every_factor.status).to eq(200), last_response.body
      expect(passkeys).to eq(0)

      expect(account_status_for(other_sid)).to eq(401)
      expect(current_sid).not_to eq(own_sid)
      expect(account_status_for(current_sid)).to eq(200)
    end

    it 'keeps the passkey when the other sessions cannot be refused', :aggregate_failures do
      allow_any_instance_of(Auth::Operations::UpdatePasswordMetadata)
        .to receive(:call).and_raise(Redis::CannotConnectError)

      expect(disable_every_factor.status).to eq(500), last_response.body
      expect(passkeys).to eq(1)
    end

    it 'leaves the sessions of an account without a passkey alone', :aggregate_failures do
      auth_db[:account_webauthn_keys].where(account_id: account_id).delete
      expect(auth_db[:account_recovery_codes].where(id: account_id).count).to be > 0

      expect(disable_every_factor.status).to eq(200), last_response.body
      expect(account_status_for(other_sid)).to eq(200)
      expect(account_status_for(own_sid)).to eq(200)
    end
  end

  it 'leaves the API key as it is' do
    customer.regenerate_apitoken
    key = customer.apitoken
    expect(key.to_s).not_to be_empty

    expect(remove_passkey.status).to eq(200), last_response.body
    expect(customer.apitoken?(key)).to be(true)
  end
end
