# apps/web/auth/spec/integration/full/first_password_requires_proof_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration (full mode)
# =============================================================================
#
# POST /auth/change-password asks every account for the current password
# (change_password_requires_password?, config/overrides/password_migration.rb).
# An account that has none, such as one opened by SSO, sets its first password
# with the link mailed to its address and not with a signed-in session.
#
# A password that is still on the customer record is in
# full_webauthn_verify/legacy_password_modification_gate_spec.rb.
#
# RUN:
#   tests/lanes/run full-sqlite --only \
#     apps/web/auth/spec/integration/full/first_password_requires_proof_spec.rb
# =============================================================================

require_relative '../../spec_helper'
require 'cgi'

RSpec.describe 'First password of an account that has none', :aggregate_failures, :full_auth_mode, type: :integration do
  include UnlockAccountHelper

  let(:email) { unique_test_email('first-password') }
  let(:new_password) { "First-#{SecureRandom.hex(8)}" }
  let!(:account_id) { seed_account_with_password(email) }
  let(:hashes) { auth_db[:account_password_hashes].where(id: account_id) }
  let(:customer) { Onetime::Customer.find_by_email(OT::Utils.normalize_email(email)) }

  before { capture_auth_emails }

  after do
    Onetime::Customer.find_by_email(OT::Utils.normalize_email(email))&.destroy!
  rescue StandardError
    nil
  end

  # A signed-in session on an account without a password, as SSO leaves it.
  def sign_in_without_a_password
    csrf_login(email)
    expect(last_response.status).to eq(200), last_response.body
    hashes.delete
    expect(customer.has_passphrase?).to be(false)
  end

  def change_password(given = {})
    csrf_json_post('/auth/change-password', given.merge('new-password': new_password))
  end

  def make_colonel
    colonel             = customer
    colonel.role        = 'colonel'
    colonel.verified    = 'true'
    colonel.verified_by = 'email'
    colonel.save
  end

  def step_up_error
    csrf_json_post('/api/colonel/elevation', factor: 'password', password: new_password)
    json_body['error_code']
  end

  def sign_in_status(password)
    clear_cookies
    csrf_json_post('/auth/login', login: email, password: password).status
  end

  # The stored reset key is an HMAC, so the key comes from the mail.
  def emailed_reset_key
    expect(csrf_json_post('/auth/reset-password-request', login: email).status).to eq(200), last_response.body
    key = @captured_auth_emails.reverse_each.filter_map do |mail|
      mail[:body].to_s[%r{/reset-password\?key=([^\s"'<>&]+)}, 1]
    end.first
    expect(key).not_to be_nil, 'Precondition failed: no reset mail with a key was sent'
    CGI.unescape(key)
  end

  it 'is refused without a current password' do
    sign_in_without_a_password
    change_password

    expect(last_response.status).to eq(401), last_response.body
    expect(json_body['field-error']&.first).to eq('password')
    expect(hashes.count).to eq(0)
    expect(sign_in_status(new_password)).to eq(401)
  end

  it 'is refused with any value for the current one' do
    sign_in_without_a_password

    ['', new_password, AuthTestConstants::TEST_PASSWORD].each do |value|
      change_password(password: value)
      expect(last_response.status).to eq(401), last_response.body
    end
    expect(hashes.count).to eq(0)
  end

  # The answer to the first step-up shows that the route is reached: the same
  # refusal comes before and after the attempt.
  it 'does not open the step-up window of a colonel' do
    stub_colonel_elevation(enabled: true, window: 600)
    sign_in_without_a_password
    make_colonel

    expect(step_up_error).to eq('elevation_failed')
    change_password
    expect(last_response.status).to eq(401), last_response.body
    expect(step_up_error).to eq('elevation_failed')
  end

  it 'is set with the link mailed to the address' do
    sign_in_without_a_password
    key = emailed_reset_key
    clear_cookies
    csrf_json_post('/auth/reset-password', key: key, password: new_password, 'password-confirm': new_password)

    expect(last_response.status).to eq(200), last_response.body
    expect(hashes.count).to eq(1)
    expect(sign_in_status(new_password)).to eq(200)
  end

  it 'leaves an account that has a password able to change it' do
    csrf_login(email)
    change_password(password: AuthTestConstants::TEST_PASSWORD)

    expect(last_response.status).to eq(200), last_response.body
    expect(sign_in_status(new_password)).to eq(200)
  end
end
