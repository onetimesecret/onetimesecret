# apps/web/auth/spec/integration/full/reset_password_lockout_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration — a completed password reset lifts the sign-in lock
# =============================================================================
#
# Five wrong passwords lock an account (config/features/lockout.rb). A
# completed reset sets a new password and proves the mailbox, so it also
# removes the lock and the count of wrong passwords (after_reset_password,
# config/hooks/account.rb). Asking for the link, or using a wrong one,
# removes neither.
#
# RUN:
#   tests/lanes/run full-sqlite --only \
#     apps/web/auth/spec/integration/full/reset_password_lockout_spec.rb
#
# =============================================================================

require_relative '../../spec_helper'
require 'cgi'
require 'rack/test'

RSpec.describe 'Password reset of a locked account', :aggregate_failures, type: :integration do
  include Rack::Test::Methods
  include UnlockAccountHelper

  let(:email) { unique_test_email('reset-locked') }
  let!(:account_id) { seed_account_with_password(email) }
  let(:new_password) { 'NewSecureP@ss456!' }

  before(:all) do
    boot_onetime_app
  end

  before do
    skip 'lockout feature not enabled in this lane' unless Auth::Config.route_hash.key?('/unlock-account')

    clear_cookies
    capture_auth_emails
  end

  def sign_in_status(password)
    clear_cookies
    csrf_json_post('/auth/login', login: email, password: password).status
  end

  def fail_sign_in(times)
    times.times { expect(sign_in_status('not-the-password')).not_to eq(200) }
  end

  def login_failures
    auth_db[:account_login_failures].where(id: account_id).get(:number).to_i
  end

  # The stored reset key is an HMAC, so the key comes from the mail.
  def emailed_reset_key
    clear_cookies
    response = csrf_json_post('/auth/reset-password-request', login: email)
    expect(response.status).to eq(200), response.body

    key = @captured_auth_emails.reverse_each.filter_map do |mail|
      mail[:body].to_s[%r{/reset-password\?key=([^\s"'<>&]+)}, 1]
    end.first
    expect(key).not_to be_nil, 'Precondition failed: no reset mail with a key was sent'

    CGI.unescape(key)
  end

  def reset_password(key, password: new_password)
    csrf_json_post('/auth/reset-password', key: key, password: password, 'password-confirm': password)
  end

  it 'lets the owner sign in with the new password' do
    fail_sign_in(5)
    expect(locked_out?(account_id)).to be(true)
    expect(sign_in_status(AuthTestConstants::TEST_PASSWORD)).to eq(403)

    response = reset_password(emailed_reset_key)
    expect(response.status).to eq(200), response.body

    expect(locked_out?(account_id)).to be(false)
    expect(sign_in_status(new_password)).to eq(200)
  end

  it 'starts the count of wrong passwords again for an account that is not locked yet' do
    fail_sign_in(4)
    expect(login_failures).to eq(4)

    expect(reset_password(emailed_reset_key).status).to eq(200)
    expect(login_failures).to eq(0)

    fail_sign_in(1)
    expect(locked_out?(account_id)).to be(false)
  end

  it 'locks the account again after five more wrong passwords' do
    fail_sign_in(5)
    expect(reset_password(emailed_reset_key).status).to eq(200)

    fail_sign_in(4)
    expect(locked_out?(account_id)).to be(false)

    fail_sign_in(1)
    expect(locked_out?(account_id)).to be(true)
    expect(sign_in_status(new_password)).to eq(403)
  end

  it 'changes nothing when the lock cannot be removed, and the link still works' do
    fail_sign_in(5)
    key    = emailed_reset_key
    broken = true
    allow_any_instance_of(Auth::Config).to receive(:clear_invalid_login_attempts).and_wrap_original do |original|
      raise Sequel::DatabaseError, 'not available' if broken

      original.call
    end

    expect(reset_password(key).status).to eq(500)
    expect(locked_out?(account_id)).to be(true)
    expect(login_failures).to eq(5)

    broken = false
    expect(reset_password(key).status).to eq(200)
    expect(locked_out?(account_id)).to be(false)
    expect(sign_in_status(new_password)).to eq(200)
  end

  it 'keeps the lock when the link is requested but not used' do
    fail_sign_in(5)
    emailed_reset_key

    expect(locked_out?(account_id)).to be(true)
    expect(login_failures).to eq(5)
  end

  it 'keeps the lock when the key is wrong or the new password is refused' do
    fail_sign_in(5)
    key = emailed_reset_key

    expect(reset_password("#{key}x").status).not_to eq(200)
    expect(reset_password(key, password: 'x').status).not_to eq(200)
    expect(locked_out?(account_id)).to be(true)
    expect(login_failures).to eq(5)
  end
end
