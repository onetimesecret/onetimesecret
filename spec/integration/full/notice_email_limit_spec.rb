# spec/integration/full/notice_email_limit_spec.rb
#
# frozen_string_literal: true

# An account that signs in, or changes its password, again and again sends the
# address on it a limited number of notices. The action still succeeds
# (Onetime::Security::NoticeEmailLimit). Simple mode:
# spec/integration/simple/notice_email_limit_spec.rb.
#
# Database and application setup is handled by FullModeSuiteDatabase
# (see spec/support/full_mode_suite_database.rb).

require 'spec_helper'

RSpec.describe 'Notices about repeated actions in full mode', :full_auth_mode, type: :integration do
  include_context 'auth_rack_test'

  let(:email) { "notice-limit-#{SecureRandom.hex(8)}@example.com" }
  let(:passwords) { ['SecureP@ss123!', 'NewSecureP@ss456!'] }
  let(:published) { [] }

  before do
    allow_any_instance_of(Onetime::Jobs::Publisher).to receive(:jobs_enabled?).and_return(true)
    allow_any_instance_of(Onetime::Jobs::Publisher).to receive(:publish) do |_publisher, _queue, message|
      published << message[:template]
      'message-id'
    end

    post_json '/auth/create-account',
      { login: email, 'login-confirm': email, password: passwords.first, 'password-confirm': passwords.first }
    expect(last_response.status).to eq(200), last_response.body[0..500]
  end

  def sign_in
    clear_cookies
    post_json '/auth/login', { login: email, password: passwords.first }
    last_response.status
  end

  def change_password(count)
    from, to = passwords.rotate(count)
    post_json '/auth/change-password', { password: from, 'new-password': to, 'password-confirm': to }
    last_response.status
  end

  it 'sends 10 notices for 12 sign-ins, and every sign-in succeeds' do
    expect(Array.new(12) { sign_in }).to all(eq(200))
    expect(published.count(:new_login_alert)).to eq(10)
  end

  it 'sends 10 notices for 12 password changes, and every change succeeds' do
    sign_in

    expect(Array.new(12) { |count| change_password(count) }).to all(eq(200))
    expect(published.count(:password_changed)).to eq(10)
  end
end
