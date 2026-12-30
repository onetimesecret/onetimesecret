# apps/web/auth/spec/integration/full_webauthn_verify/webauthn_verify_account_hook_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration (full mode, passkey signup lane)
# =============================================================================
#
# after_verify_account runs when verify_account is loaded through
# webauthn_verify_account alone.
#
# AUTH_WEBAUTHN_VERIFY_ACCOUNT=true enables Rodauth's webauthn_verify_account
# (config/features/webauthn.rb), which depends on verify_account. So with the
# verify_account flag off, POST /auth/verify-account still exists and verifies
# the account. The app's after_verify_account hook (config/hooks/account.rb)
# used to be registered behind that flag alone, so in this configuration the
# SQL account was verified while the Customer stayed unverified and the
# federated claim the signup hook defers to verification never ran. The enable
# call (config/features/account_management.rb), the email template
# (config/email.rb), the hook and the signup deferral now all follow
# Onetime.auth_config.verify_account_loaded?, which counts either path.
#
# The app is the real one: tests/lanes/full-webauthn-verify boots config.rb
# with webauthn and the sub-feature on, verify_account and MFA off
# (MockAuthConfig reads all four from the lane env), so every configure step,
# RestrictTo and LoginRequestEnumeration included, runs as in production. The
# first example pins that boot, since the others would also pass under the
# verify_account flag.
#
# The verification is Rodauth's own two-phase JSON ceremony, driven by
# support/passkey_signup_helper.rb. The same boot with MFA on is the lane's
# second process (integration/full_webauthn_verify_mfa/).
#
# RUN:
#   tests/lanes/run full-webauthn-verify
#   tests/lanes/run full-webauthn-verify \
#     --only apps/web/auth/spec/integration/full_webauthn_verify/webauthn_verify_account_hook_spec.rb
# =============================================================================

require_relative '../../spec_helper'
require_relative '../../support/domains_enabled_context'
require_relative '../../support/passkey_signup_helper'

# :full_auth_mode is explicit, as in integration/full_mfa: the directory-derived
# tag (spec/spec_helper.rb) matches only /integration/full/, and that tag is
# what installs the full-mode suite database and MockAuthConfig before boot.
RSpec.describe 'after_verify_account with verify_account loaded by webauthn_verify_account only',
  :full_auth_mode, type: :integration,
  lane_env: { 'AUTH_WEBAUTHN_VERIFY_ACCOUNT' => 'true' } do
  include PasskeySignupHelper

  before(:all) { boot_onetime_app }

  # The passkey is created for the installed canonical host, the RP ID the
  # server offers there (Auth::PublicHost.webauthn_host), as in the full_mfa
  # passkey specs.
  include_context 'domains enabled'

  let(:password) { 'WebauthnVerify-Password123!' }
  let(:account_email) { unique_test_email('webauthn-verify') }
  let(:normalized_email) { OT::Utils.normalize_email(account_email) }

  before do
    allow(Auth::Operations::EnsureDefaultWorkspace).to receive(:new).and_call_original
    allow(Auth::Operations::EnsureDefaultWorkspace).to receive(:claim_pending_federation_for).and_call_original
  end

  after do
    Onetime::Customer.find_by_email(normalized_email)&.destroy!
  rescue StandardError
    nil
  end

  def customer
    Onetime::Customer.find_by_email(normalized_email)
  end

  def sign_up!
    passkey_signup!(account_email, password: password, host: canonical_host)
  end

  def verify_with_passkey!(key)
    submit_passkey_setup(key, passkey_setup_options(key, host: canonical_host), host: canonical_host)
    expect(last_response.status).to eq(200),
      "Phase-2 verify-account should verify the account (#{last_response.status}: #{last_response.body})"
  end

  it 'boots verify_account through webauthn_verify_account, with the flag and MFA off', :aggregate_failures do
    expect(Onetime.auth_config.verify_account_enabled?).to be(false)
    expect(Onetime.auth_config.verify_account_loaded?).to be(true)
    expect(Auth::Config.features).to include(:webauthn_verify_account, :verify_account)
    expect(Auth::Config.features).not_to include(:recovery_codes)
  end

  it 'verifies the Customer, removes the key row and runs the deferred claim', :aggregate_failures do
    account = sign_up!
    expect(verification_key_rows(account[:id])).to eq(1)
    expect(customer.verified?).to be(false)

    verify_with_passkey!(emailed_verify_key)

    expect(auth_db[:accounts].where(id: account[:id]).get(:status_id)).to eq(AuthTestConstants::STATUS_VERIFIED)
    # Migration 015 (ADR-051): the hook records the link as mailbox proof for
    # the row's address in Rodauth's transaction, beside status_id.
    verified_row = auth_db[:accounts].where(id: account[:id]).first
    expect(verified_row[:email_verified_at]).not_to be_nil
    expect(verified_row[:email_verified_by]).to eq('email')
    expect(verified_row[:email_verification_hold]).to be_nil
    expect(auth_db[:account_webauthn_keys].where(account_id: account[:id]).count).to eq(1)
    expect(verification_key_rows(account[:id])).to eq(0)

    verified = customer
    expect(verified.verified?).to be(true)
    expect(verified.verified_by).to eq('email')
    # Not held to the customer's own address: only the verification link
    # redeemed in simple auth mode asks for that
    # (SetCustomerVerification.record_mailbox_proof).
    expect(Auth::Operations::EnsureDefaultWorkspace).to have_received(:claim_pending_federation_for)
      .with(an_object_having_attributes(extid: verified.extid), own_address_only: false)

    # What the operator tooling reads: no pending verification for the account.
    diagnosis = Auth::Operations::Customers::Diagnose.new(customer: verified).call
    expect(diagnosis.sections.fetch(:verification)).to include(available: true, pending: false)
  end

  # Release 0.27.0 stored the password at sign-up. A passkey verification sets
  # none, so nothing would replace it, and whoever chose it could sign in to
  # an account whose address someone else has proven. The owner does not know
  # that password, so the ceremony must not ask for it either.
  it 'removes a password from before the verification, in both stores', :aggregate_failures do
    account = sign_up!
    auth_db[:account_password_hashes].insert(
      id: account[:id],
      password_hash: Argon2::Password.new(t_cost: 1, m_cost: 5, p_cost: 1).create(password),
    )
    customer.tap { |record| record.update_passphrase(password) }.save

    verify_with_passkey!(emailed_verify_key)

    # The ceremony still signs its owner in.
    signed_in = Rack::Test::Session.new(Rack::MockSession.new(app))
    signed_in.set_cookie "onetime.session=#{rack_mock_session.cookie_jar['onetime.session']}"
    signed_in.get '/auth/account.json', {}, { 'HTTP_ACCEPT' => 'application/json' }
    expect(signed_in.last_response.status).to eq(200)

    expect(auth_db[:account_password_hashes].where(id: account[:id]).count).to eq(0)
    expect(customer.has_passphrase?).to be(false)

    clear_cookies
    header 'Host', canonical_host
    csrf_json_post('/auth/login', login: account_email, password: password)
    expect(last_response.status).to eq(401)
  end

  # What the verification page reads before it starts a browser ceremony
  # (useAuth.verifyAccountWithPasskey): a key that matches no pending account
  # is refused on the first request, with the reason and no creation options.
  # A valid key answers that request with 422 and the options
  # (passkey_setup_options).
  it 'refuses an invalid key with the reason, before offering passkey options', :aggregate_failures do
    account = sign_up!

    csrf_json_post('/auth/verify-account', key: "#{account[:id]}_not-the-emailed-key")

    expect(last_response.status).to eq(401)
    expect(json_body).to eq('error' => 'Unable to verify account', 'reason' => 'invalid_verify_account_key')
    expect(auth_db[:accounts].where(id: account[:id]).get(:status_id)).to eq(AuthTestConstants::STATUS_UNVERIFIED)
    expect(verification_key_rows(account[:id])).to eq(1)
  end

  # The other body of that first request, for a key that is valid: the same
  # message, the field error for the attestation that is still missing, the
  # options, and no reason.
  it 'answers a valid key with the passkey options and names no reason', :aggregate_failures do
    sign_up!

    options = passkey_setup_options(emailed_verify_key, host: canonical_host)

    expect(options.slice('error', 'field-error', 'reason')).to eq(
      'error' => 'Unable to verify account',
      'field-error' => ['webauthn_setup', 'Invalid registration data'],
    )
    expect(options.keys).to include('webauthn_setup', 'webauthn_setup_challenge', 'webauthn_setup_challenge_hmac')
  end

  it 'defers the federated claim at signup, as the verify_account flag does', :aggregate_failures do
    sign_up!

    expect(Auth::Operations::EnsureDefaultWorkspace).to have_received(:new)
      .with(hash_including(require_verification: true))
    expect(Auth::Operations::EnsureDefaultWorkspace).not_to have_received(:claim_pending_federation_for)
  end
end
