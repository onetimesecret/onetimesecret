# apps/web/auth/spec/integration/full_webauthn_verify/passkey_second_factor_challenge_expiry_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration (full mode, passkey lane, MFA off)
# =============================================================================
#
# A sign-in that still owes its passkey ends with its challenge, also for an
# account whose only sign-in method is the passkey.
#
# after_login (config/hooks/login.rb) asks for a second factor by the factors
# the account has stored: a passkey is one. The session it leaves carries
# Rodauth's account_id, not the app's `authenticated` flag, and a 15-minute
# awaiting_mfa marker. Once the marker is gone the router has to tell that
# session from a verify-account autologin, and it asks Rodauth
# (Auth::Router#mfa_challenge_abandoned?). Rodauth answers by counting the
# account's sign-in methods (two_factor_authentication_setup?), and an account
# with a passkey and no password has one: with no magic links and no recovery
# codes, 'webauthn' is the whole list. The session then read as a completed
# Rodauth login and reached the account, session, identity and passkey routes
# without the passkey.
#
# The account here is that one: it has a passkey registered through Rodauth's
# own ceremony and no password. The first factor is the emailed SSO linking
# confirmation (POST /auth/sso-link-confirm), which signs in on proof of the
# mailbox and is the one sign-in such an account has besides its passkey and
# SSO itself.
#
# WHY THIS LANE: the account has one sign-in method only where neither
# email_auth nor recovery_codes is loaded. tests/lanes/full-webauthn-verify
# boots with webauthn on and MFA off (its first process, this directory), and
# magic links are off outside the full-mfa lane. In full-mfa the same account
# has ['email_auth', 'webauthn'], which Rodauth already counts as two.
#
# RUN:
#   tests/lanes/run full-webauthn-verify
#   tests/lanes/run full-webauthn-verify \
#     --only apps/web/auth/spec/integration/full_webauthn_verify/passkey_second_factor_challenge_expiry_spec.rb
# =============================================================================

require_relative '../../spec_helper'
require_relative '../../support/domains_enabled_context'
require_relative '../../support/webauthn_flow_helper'
require_relative '../../support/sso_link_flow_helper'

RSpec.describe 'Second-factor challenge of an account whose only sign-in method is a passkey',
  :full_auth_mode, type: :integration,
  lane_env: { 'AUTH_WEBAUTHN_VERIFY_ACCOUNT' => 'true', 'AUTH_MFA_ENABLED' => 'false' } do
  include WebauthnFlowHelper
  include SsoLinkFlowHelper

  before(:all) { boot_onetime_app }

  # The passkey is registered for, and asserted on, the installed canonical
  # host (the RP ID the server offers there), as in the full_mfa passkey specs.
  include_context 'domains enabled'

  let(:email) { unique_test_email('passkey-only') }
  let(:account_id) { seed_account_with_password(email) }

  before do
    account_id
    @passkey = register_passkey(canonical_host, email: email)

    # Registering a passkey takes the account's password
    # (two_factor_modifications_require_password?), so the account is seeded
    # with one. Without the row it is the account an SSO sign-up leaves once
    # its owner has added a passkey.
    auth_db[:account_password_hashes].where(id: account_id).delete

    verification = mint_verification(email: email, uid: "uid-#{SecureRandom.hex(6)}", account_id: account_id)
    post_confirm(token: verification.token)
    expect(last_response.status).to eq(200), last_response.body
    expect(json_body['mfa_required']).to be(true), "The passkey is owed: #{last_response.body}"
  end

  after do
    Onetime::Customer.find_by_email(OT::Utils.normalize_email(email))&.destroy!
  rescue StandardError
    nil
  end

  it 'boots without magic links and recovery codes, so the passkey is the only sign-in method' do
    expect(Auth::Config.features).to include(:webauthn)
    expect(Auth::Config.features).not_to include(:email_auth, :recovery_codes, :otp)
    expect(auth_db[:account_password_hashes].where(id: account_id).count).to eq(0)
    expect(auth_db[:account_webauthn_keys].where(account_id: account_id).count).to eq(1)
  end

  it 'refuses the account routes while the challenge is open, then completes with the passkey' do
    clear_body_headers
    get '/auth/account', {}, 'HTTP_ACCEPT' => 'application/json'
    expect(last_response.status).to eq(401), last_response.body
    expect(json_body).to include('code' => 'awaiting_mfa')
    expect(last_response.body).not_to include(email)

    complete_with_passkey
    expect(last_response.status).to eq(200), last_response.body

    clear_body_headers
    get '/auth/account', {}, 'HTTP_ACCEPT' => 'application/json'
    expect(last_response.status).to eq(200), last_response.body
    expect(json_body).to include('id' => account_id, 'email' => email)
  end

  # The marker lasts 15 minutes. Removing it is what its expiry does.
  it 'ends the session once the challenge has expired' do
    sid = current_sid
    expire_mfa_marker(sid)

    %w[/auth/account /auth/active-sessions /auth/identities /auth/webauthn-credentials].each do |path|
      clear_body_headers
      get path, {}, 'HTTP_ACCEPT' => 'application/json'
      expect(last_response.status).to eq(401), "#{path}: #{last_response.body}"
      expect(last_response.body).not_to include(email)
    end
    expect(session_key_for(sid)).to be_nil

    # Nothing is left to complete: the passkey cannot promote it.
    csrf_json_post('/auth/webauthn-auth', {})
    expect(last_response.status).to eq(401), last_response.body
  end

  it 'ends the session on a session-changing request too' do
    sid = current_sid
    expire_mfa_marker(sid)

    expect_any_instance_of(Auth::Config).not_to receive(:remove_all_active_sessions_except_current)
    csrf_json_post('/auth/remove-all-active-sessions', {})

    expect(last_response.status).to eq(401), last_response.body
    expect(session_key_for(sid)).to be_nil
    expect(auth_db[:account_webauthn_keys].where(account_id: account_id).count).to eq(1)
  end

  # POST /auth/webauthn-auth twice: the first answers 422 with the request
  # options, the second carries the assertion signed for them.
  def complete_with_passkey
    csrf_json_post('/auth/webauthn-auth', {})
    expect(last_response.status).to eq(422),
      "Phase-1 webauthn-auth should return the request options (#{last_response.status}: #{last_response.body})"
    options   = json_body
    challenge = options['webauthn_auth_challenge']
    hmac      = options['webauthn_auth_challenge_hmac']

    csrf_json_post(
      '/auth/webauthn-auth',
      webauthn_auth: @passkey.assert(challenge: challenge),
      webauthn_auth_challenge: challenge,
      webauthn_auth_challenge_hmac: hmac,
    )
  end

  def expire_mfa_marker(sid)
    Onetime::Session::Sidecar.delete(sid, 'awaiting_mfa')
    rewrite_session_blob(sid) { |blob| blob.delete('awaiting_mfa') }
  end

  def current_sid
    rack_mock_session.cookie_jar['onetime.session']
  end

  def session_key_for(sid)
    Onetime::Operations::Sessions::Store.find_key(Familia.dbclient, sid)
  end

  def rewrite_session_blob(sid)
    db    = Familia.dbclient
    codec = Onetime::Session::Codec.from_config
    key   = session_key_for(sid)
    data  = Onetime::Operations::Sessions::Store.load_data(db, key, codec: codec)
    yield data
    db.set(key, codec.encode(data), keepttl: true)
  end
end
