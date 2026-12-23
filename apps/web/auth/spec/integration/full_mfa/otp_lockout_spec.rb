# apps/web/auth/spec/integration/full_mfa/otp_lockout_spec.rb
#
# frozen_string_literal: true

# Authenticator lockout, driven through POST /auth/otp-auth.
#
# After OTP_AUTH_FAILURES_LIMIT wrong codes Rodauth refuses every further
# code, the right one included. The challenge page reads the `reason` in that
# answer: it tells the lockout apart from the other 403 answers of this route
# and points the person at a recovery code. The status and the reason both come
# from the Rodauth gem; Auth::CredentialFailureCode::BODY_REASONS decides that
# the reason reaches the body.
#
# LANE: full-mfa (tests/lanes/run full-mfa).

require_relative '../../spec_helper'
require_relative '../../support/mfa_flow_helper'

RSpec.describe 'Authenticator lockout after repeated wrong codes', :full_auth_mode, type: :integration do
  include MfaFlowHelper

  let(:email) { "otp-lockout-#{SecureRandom.hex(6)}@example.com" }
  let(:account_id) { seed_account_with_password(email) }
  let(:limit) { Auth::Config::Features::MFA::OTP_AUTH_FAILURES_LIMIT }

  before do
    account_id
    @secret, @recovery_codes = provision_totp(email)
    allow_immediate_otp_reuse!(account_id)
    csrf_json_post('/auth/login', login: email, password: AuthTestConstants::TEST_PASSWORD)
    expect(json_body['mfa_required']).to be(true), last_response.body
  end

  def send_code(code)
    csrf_json_post('/auth/otp-auth', otp_code: code)
    [last_response.status, json_body['reason']]
  end

  def lock_out
    Array.new(limit) { send_code(wrong_otp_code(@secret)) }
  end

  it 'answers 401 up to the limit, then 403 with the reason, for the right code as well', :aggregate_failures do
    expect(lock_out).to eq([[401, nil]] * limit)

    expect(send_code(wrong_otp_code(@secret))).to eq([403, 'otp_locked_out'])
    expect(send_code(ROTP::TOTP.new(@secret).now)).to eq([403, 'otp_locked_out'])
  end

  it 'still accepts a recovery code, which the page then asks for', :aggregate_failures do
    lock_out
    expect(send_code(ROTP::TOTP.new(@secret).now)).to eq([403, 'otp_locked_out'])

    csrf_json_post('/auth/recovery-auth', 'recovery-code': @recovery_codes.first)

    expect(last_response.status).to eq(200), last_response.body
  end
end
