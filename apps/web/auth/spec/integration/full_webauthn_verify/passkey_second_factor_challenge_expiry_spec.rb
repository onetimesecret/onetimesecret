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
# Rodauth's account_id, not the app's `authenticated` flag, and an
# awaiting_mfa marker that expires 15 minutes after the session's last
# request. Once the marker is gone the router has to tell that session from a
# verify-account autologin (apps/web/auth/router.rb). It used to ask
# Rodauth alone, and Rodauth answers by counting the account's sign-in methods
# (two_factor_authentication_setup?). An account with a passkey and nothing
# else has one: no password, no linked SSO identity, no magic links and no
# recovery codes, so 'webauthn' is the whole list. The session then read as a
# completed Rodauth login. The hand-written account, session, identity and
# passkey routes answered it, and so did Rodauth's own routes, which ask one
# factor of an account with one method.
#
# The router now also goes by what after_login left: a login it handled
# (auth_method is stamped) that presented one factor and has neither the flag
# nor a live marker never completed.
#
# The account here has a passkey registered through Rodauth's own ceremony and
# no password. The first factor is the emailed SSO linking confirmation
# (POST /auth/sso-link-confirm), which signs in on proof of the mailbox. For an
# account with no password and no linked identity it is the one sign-in there
# is besides the passkey itself.
#
# WHY THIS LANE: the account has one sign-in method only where neither
# email_auth nor recovery_codes is loaded. tests/lanes/full-webauthn-verify
# boots with webauthn on and MFA off (its first process, this directory), and
# magic links are off outside the full-mfa lane. In full-mfa the same account
# has ['email_auth', 'webauthn'], which Rodauth already counts as two. This
# lane boots without SSO, so the confirmation's token is minted here and not
# by a callback: where SSO is loaded, a linked identity counts as a method too
# ('omniauth'), and the account in question is the one without it.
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

  after do
    Onetime::Customer.find_by_email(OT::Utils.normalize_email(email))&.destroy!
  rescue StandardError
    nil
  end

  context 'with a sign-in that still owes the passkey' do
    before do
      account_id
      @passkey = register_passkey(canonical_host, email: email)

      # Registering a passkey takes the account's password
      # (two_factor_modifications_require_password?), so the account is
      # seeded with one. Without the row it is an account with a passkey, no
      # password and no linked identity.
      auth_db[:account_password_hashes].where(id: account_id).delete

      verification = mint_verification(email: email, uid: "uid-#{SecureRandom.hex(6)}", account_id: account_id)
      post_confirm(token: verification.token)
      expect(last_response.status).to eq(200), last_response.body
      expect(json_body['mfa_required']).to be(true), "The passkey is owed: #{last_response.body}"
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

    # Each example has its own expired challenge: the first request ends the
    # session, and what follows it is an anonymous browser.
    %w[/auth/account /auth/active-sessions /auth/identities /auth/webauthn-credentials].each do |path|
      it "ends the session on GET #{path} once the challenge has expired" do
        sid = current_sid
        expire_mfa_marker(sid)

        clear_body_headers
        get path, {}, 'HTTP_ACCEPT' => 'application/json'

        expect(last_response.status).to eq(401), "#{path}: #{last_response.body}"
        expect(last_response.body).not_to include(email)
        expect(session_key_for(sid)).to be_nil
      end
    end

    it 'logs the expired challenge with its basis' do
      expire_mfa_marker(current_sid)
      allow(Auth::Logging).to receive(:log_auth_event).and_call_original

      clear_body_headers
      get '/auth/account', {}, 'HTTP_ACCEPT' => 'application/json'

      expect(Auth::Logging).to have_received(:log_auth_event)
        .with(:mfa_challenge_expired, hash_including(account_id: account_id, basis: :login_not_completed))
    end

    # Rodauth fills in its two-factor session key from its own count the first
    # time it is asked, and keeps the answer. A session that was asked before
    # has `false` there.
    it 'ends the session when Rodauth has already recorded that the account uses one factor' do
      sid = current_sid
      expire_mfa_marker(sid)
      rewrite_session_blob(sid) { |blob| blob['two_factor_auth_setup'] = false }

      clear_body_headers
      get '/auth/account', {}, 'HTTP_ACCEPT' => 'application/json'

      expect(last_response.status).to eq(401), last_response.body
      expect(session_key_for(sid)).to be_nil
    end

    it 'ends the session before the other sessions can be ended' do
      sid = current_sid
      expire_mfa_marker(sid)

      expect_any_instance_of(Auth::Config).not_to receive(:remove_all_active_sessions_except_current)
      csrf_json_post('/auth/remove-all-active-sessions', {})

      expect(last_response.status).to eq(401), last_response.body
      expect(session_key_for(sid)).to be_nil
    end

    # Rodauth's own routes. It asks an account with one sign-in method for one
    # factor, so these do not refuse the session themselves.
    it 'ends the session before the passkey can be removed' do
      sid = current_sid
      expire_mfa_marker(sid)

      csrf_json_post('/auth/webauthn-remove', webauthn_remove: @passkey.webauthn_id)

      expect(last_response.status).to eq(401), last_response.body
      expect(session_key_for(sid)).to be_nil
      expect(auth_db[:account_webauthn_keys].where(account_id: account_id).count).to eq(1)
    end

    it 'ends the session before another passkey can be added' do
      sid = current_sid
      expire_mfa_marker(sid)

      csrf_json_post('/auth/webauthn-setup', {})

      expect(last_response.status).to eq(401), last_response.body
      expect(json_body).not_to include('webauthn_setup')
      expect(session_key_for(sid)).to be_nil
    end

    it 'ends the session before the account can be closed' do
      sid = current_sid
      expire_mfa_marker(sid)

      csrf_json_post('/auth/close-account', {})

      expect(last_response.status).to eq(401), last_response.body
      expect(session_key_for(sid)).to be_nil
      expect(auth_db[:accounts].where(id: account_id).get(:status_id)).to eq(AuthTestConstants::STATUS_VERIFIED)
    end

    it 'has nothing left for the passkey to complete' do
      expire_mfa_marker(current_sid)

      clear_body_headers
      get '/auth/account', {}, 'HTTP_ACCEPT' => 'application/json'
      expect(last_response.status).to eq(401), last_response.body

      csrf_json_post('/auth/webauthn-auth', {})
      expect(last_response.status).to eq(401), last_response.body
    end

    # The boundary of the rule: a login that presented both factors is not
    # a challenge, whatever became of the flag.
    it 'leaves a sign-in that presented both factors' do
      complete_with_passkey
      expect(last_response.status).to eq(200), last_response.body
      sid = current_sid
      rewrite_session_blob(sid) { |blob| blob.delete('authenticated') }

      clear_body_headers
      get '/auth/account', {}, 'HTTP_ACCEPT' => 'application/json'

      expect(last_response.status).to eq(200), last_response.body
      expect(session_key_for(sid)).not_to be_nil
    end
  end

  # after_login completes a sign-in or asks for a second factor. A login it
  # handled that has neither result is not told apart from an expired
  # challenge, and is ended like one. Here the account has a password and no
  # second factor, and the session lost the flag SyncSession sets.
  context 'with a sign-in whose completion left no signed-in flag' do
    before do
      account_id
      header 'Host', canonical_host
      csrf_json_post('/auth/login', login: email, password: AuthTestConstants::TEST_PASSWORD)
      expect(last_response.status).to eq(200), last_response.body
      expect(json_body['mfa_required']).to be_nil
    end

    it 'serves the account while the sign-in is complete' do
      clear_body_headers
      get '/auth/account', {}, 'HTTP_ACCEPT' => 'application/json'

      expect(last_response.status).to eq(200), last_response.body
      expect(json_body).to include('id' => account_id, 'email' => email)
    end

    it 'ends the session' do
      sid = current_sid
      rewrite_session_blob(sid) { |blob| blob.delete('authenticated') }

      clear_body_headers
      get '/auth/account', {}, 'HTTP_ACCEPT' => 'application/json'

      expect(last_response.status).to eq(401), last_response.body
      expect(last_response.body).not_to include(email)
      expect(session_key_for(sid)).to be_nil
    end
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

  # The marker is a sidecar field with its own expiry. Removing it, and any
  # copy in the session blob, is what the expiry leaves.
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
