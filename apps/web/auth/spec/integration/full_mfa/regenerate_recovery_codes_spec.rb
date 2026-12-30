# apps/web/auth/spec/integration/full_mfa/regenerate_recovery_codes_spec.rb
#
# frozen_string_literal: true

# New recovery codes replace the old ones. Rodauth only adds the codes that
# are missing up to the limit, so the unused old codes would stay valid, and a
# request with a full set would add nothing. can_add_recovery_codes?
# (features/mfa.rb) and before_add_recovery_codes (hooks/mfa.rb) change that.
#
# The case that needs PostgreSQL, two requests at the same moment, is in
# integration/full/regenerate_recovery_codes_on_postgres_spec.rb.
#
# LANE: full-mfa (tests/lanes/run full-mfa).

require_relative '../../spec_helper'
require_relative '../../support/mfa_flow_helper'

RSpec.describe 'New recovery codes replace the old ones', :full_auth_mode, type: :integration do
  include MfaFlowHelper

  let(:email) { "new-recovery-codes-#{SecureRandom.hex(6)}@example.com" }
  let(:account_id) { seed_account_with_password(email) }
  let(:limit) { Auth::Config::Features::MFA::RECOVERY_CODES_LIMIT }

  before do
    account_id
    @secret, @old_codes = provision_totp(email)
    allow_immediate_otp_reuse!(account_id)
  end

  def stored_codes(id = account_id)
    auth_db[:account_recovery_codes].where(id: id).select_order_map(:code)
  end

  def password_step
    csrf_json_post('/auth/login', login: email, password: AuthTestConstants::TEST_PASSWORD)
    expect(last_response.status).to eq(200), last_response.body
    expect(json_body['mfa_required']).to be(true)
  end

  def sign_in
    password_step
    csrf_json_post('/auth/otp-auth', otp_code: ROTP::TOTP.new(@secret).now)
    expect(last_response.status).to eq(200), last_response.body
  end

  def sign_in_with_recovery_code(code)
    clear_cookies
    password_step
    csrf_json_post('/auth/recovery-auth', 'recovery-code' => code)
    last_response.status
  end

  def ask_for_new_codes(password: AuthTestConstants::TEST_PASSWORD)
    csrf_json_post('/auth/recovery-codes', password: password, add: 'true')
  end

  it 'replaces a full set, and returns the new codes', :aggregate_failures do
    expect(@old_codes.length).to eq(limit)
    sign_in

    ask_for_new_codes

    expect(last_response.status).to eq(200), last_response.body
    new_codes = json_body.fetch('codes')
    expect(new_codes.length).to eq(limit)
    expect(new_codes & @old_codes).to be_empty
    expect(stored_codes).to match_array(new_codes)
  end

  it 'replaces the unused codes when some are used', :aggregate_failures do
    expect(sign_in_with_recovery_code(@old_codes.first)).to eq(200), last_response.body
    expect(stored_codes).to match_array(@old_codes.drop(1))

    ask_for_new_codes

    expect(last_response.status).to eq(200), last_response.body
    new_codes = json_body.fetch('codes')
    expect(new_codes.length).to eq(limit)
    expect(new_codes & @old_codes).to be_empty
    expect(stored_codes).to match_array(new_codes)
  end

  it 'refuses an old code at sign-in and accepts a new one', :aggregate_failures do
    sign_in
    ask_for_new_codes
    new_codes = json_body.fetch('codes')

    expect(sign_in_with_recovery_code(@old_codes.last)).to eq(401), last_response.body
    expect(sign_in_with_recovery_code(new_codes.first)).to eq(200), last_response.body
  end

  it 'leaves the codes of other accounts as they are' do
    other_id = seed_account_with_password("other-#{email}")
    auth_db[:account_recovery_codes].insert(id: other_id, code: 'other-code')
    sign_in

    ask_for_new_codes

    expect(stored_codes(other_id)).to eq(['other-code'])
  end

  it 'keeps the old codes when the password is wrong', :aggregate_failures do
    sign_in

    ask_for_new_codes(password: 'not-the-password')

    expect(last_response.status).to eq(401), last_response.body
    expect(stored_codes).to match_array(@old_codes)
  end

  it 'keeps the old codes when it only shows them', :aggregate_failures do
    sign_in

    csrf_json_post('/auth/recovery-codes', password: AuthTestConstants::TEST_PASSWORD)

    expect(last_response.status).to eq(200), last_response.body
    expect(json_body.fetch('codes')).to match_array(@old_codes)
    expect(stored_codes).to match_array(@old_codes)
  end

  # The other session turned MFA off after this one had used its second factor.
  it 'adds no codes when MFA has been turned off in another session', :aggregate_failures do
    sign_in
    auth_db[:account_otp_keys].where(id: account_id).delete
    auth_db[:account_recovery_codes].where(id: account_id).delete

    ask_for_new_codes

    expect(last_response.status).to eq(403), last_response.body
    expect(json_body['error']).to eq('This account has not been setup for multifactor authentication')
    expect(json_body).not_to have_key('codes')
    expect(stored_codes).to be_empty
  end

  it 'replaces the codes of an account that has a passkey and no authenticator', :aggregate_failures do
    sign_in
    auth_db[:account_otp_keys].where(id: account_id).delete
    auth_db[:account_webauthn_keys].insert(account_id: account_id, webauthn_id: 'passkey', public_key: 'key', sign_count: 0)

    ask_for_new_codes

    expect(last_response.status).to eq(200), last_response.body
    expect(stored_codes).to match_array(json_body.fetch('codes'))
    expect(stored_codes & @old_codes).to be_empty
  end

  it 'keeps the old codes when the new ones cannot be stored', :aggregate_failures do
    sign_in
    allow_any_instance_of(Auth::Config).to receive(:add_recovery_code).and_raise(Sequel::DatabaseError, 'not stored')

    ask_for_new_codes

    expect(last_response.status).to eq(500), last_response.body
    expect(stored_codes).to match_array(@old_codes)
  end

  # In between, a request for new codes would find no lock (hooks/mfa.rb).
  it 'keeps the authenticator when an operator cannot remove the codes', :aggregate_failures do
    operation = Auth::Operations::DisableMfa.new(email: email, db: auth_db)
    allow(operation).to receive(:disable_recovery_codes).and_raise(Sequel::DatabaseError, 'not removed')

    expect(operation.call).to be(false)

    expect(auth_db[:account_otp_keys].where(id: account_id).count).to eq(1)
    expect(stored_codes).to match_array(@old_codes)
  end
end
