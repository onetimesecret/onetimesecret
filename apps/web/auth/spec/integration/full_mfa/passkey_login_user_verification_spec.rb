# apps/web/auth/spec/integration/full_mfa/passkey_login_user_verification_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration (full mode, full-mfa lane)
# =============================================================================
#
# Passwordless passkey login requires user verification
# (OTS-AUTH-webauthn-mfa-credential-grants-passwordless-full-login).
#
# A security key registered as the second factor behind a password, with no
# PIN set, signs with UV=0. Before the fix, POST /auth/webauthn-login accepted
# that assertion and signed the account in fully: the key alone replaced
# password + key. hooks/webauthn.rb now refuses a webauthn-login assertion
# whose authenticator did not verify the user. The same key still completes
# the second factor after a password login (webauthn-auth), and a verifying
# passkey still signs in without a password.
#
# RUN:
#   tests/lanes/run full-mfa \
#     --only apps/web/auth/spec/integration/full_mfa/passkey_login_user_verification_spec.rb
# =============================================================================

require_relative '../../spec_helper'
require_relative '../../support/mfa_flow_helper'
require_relative '../../support/webauthn_flow_helper'

RSpec.describe 'Passwordless passkey login requires user verification', :full_auth_mode, type: :integration do
  include MfaFlowHelper
  include WebauthnFlowHelper

  include_context 'domains enabled'

  def current_sid
    rack_mock_session.cookie_jar['onetime.session']
  end

  # Phase 1 then phase 2 of POST /auth/webauthn-login with an assertion of
  # the given UV flag. Returns the phase-2 response.
  def passkey_login(email, passkey, user_verified:)
    header 'Host', canonical_host
    csrf_json_post('/auth/webauthn-login', login: email)
    expect(last_response.status).to eq(422), "phase 1: #{last_response.status} #{last_response.body}"
    challenge = json_body['webauthn_auth_challenge']
    hmac      = json_body['webauthn_auth_challenge_hmac']

    csrf_json_post(
      '/auth/webauthn-login',
      login: email,
      webauthn_auth: passkey.assert(challenge: challenge, user_verified: user_verified),
      webauthn_auth_challenge: challenge,
      webauthn_auth_challenge_hmac: hmac,
    )
    last_response
  end

  def account_status
    header 'Host', canonical_host
    clear_body_headers
    get '/api/account/', {}, { 'HTTP_ACCEPT' => 'application/json' }
    last_response.status
  end

  it 'refuses a passkey login whose authenticator did not verify the user', :aggregate_failures do
    email = unique_test_email('passkey-no-uv')
    seed_account_with_password(email)
    passkey = register_passkey(canonical_host, email: email)

    response = passkey_login(email, passkey, user_verified: false)

    expect(response.status).to eq(401), response.body
    expect(json_body['error']).to match(/PIN or biometric/)
    expect(json_body['field-error']).to match(['webauthn_auth', a_string_matching(/PIN or biometric/)])
    expect(json_body['code']).to eq('invalid_credentials')
    expect(account_status).to eq(401)
  end

  it 'signs in with a passkey that verified the user', :aggregate_failures do
    email = unique_test_email('passkey-uv')
    seed_account_with_password(email)
    passkey = register_passkey(canonical_host, email: email)

    response = passkey_login(email, passkey, user_verified: true)

    expect(response.status).to eq(200), response.body
    expect(json_body['mfa_required']).to be_nil
    expect(current_sid).not_to be_nil
    expect(account_status).to eq(200)
  end

  it 'still accepts the same non-verifying key as the second factor after a password', :aggregate_failures do
    email = unique_test_email('passkey-no-uv-2fa')
    seed_account_with_password(email)
    passkey = register_passkey(canonical_host, email: email)

    response = login_with_password_and_passkey(canonical_host, email: email, passkey: passkey, user_verified: false)

    expect(response.status).to eq(200), response.body
    expect(account_status).to eq(200)
  end
end
