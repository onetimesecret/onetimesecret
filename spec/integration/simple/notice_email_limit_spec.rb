# spec/integration/simple/notice_email_limit_spec.rb
#
# frozen_string_literal: true

# A person who changes a password again and again sends the address on the
# account a limited number of notices, and each change still succeeds
# (Onetime::Security::NoticeEmailLimit). Full mode, with the notices about new
# sign-ins: spec/integration/full/notice_email_limit_spec.rb.
#
# Run: tests/lanes/run simple --only spec/integration/simple/notice_email_limit_spec.rb

require_relative '../integration_spec_helper'

RSpec.describe 'Notices about repeated password changes in simple mode', type: :integration do
  include_context 'auth_rack_test'

  let(:passwords) { ['Before-Change1234!', 'After-Change5678!'] }
  let(:email) { "notice-limit-#{SecureRandom.hex(8)}@integration-test.example.com" }
  let(:published) { [] }
  let!(:customer) do
    Onetime::Customer.create!(email: email, verified: true, verified_by: 'legacy').tap do |record|
      record.update_passphrase!(passwords.first)
    end
  end
  let(:app) do
    @notice_email_limit_app ||= begin
      Onetime::Application::Registry.reset!
      Onetime::Application::Registry.prepare_application_registry
      Onetime::Application::Registry.generate_rack_url_map
    end
  end

  before(:all) { Onetime.boot! :test }

  before do
    skip 'requires simple auth mode' unless Onetime.auth_config.simple_enabled?

    allow_any_instance_of(Onetime::Jobs::Publisher).to receive(:jobs_enabled?).and_return(true)
    allow_any_instance_of(Onetime::Jobs::Publisher).to receive(:publish) do |_publisher, _queue, message|
      published << message[:template]
      'message-id'
    end

    clear_cookies
    post_json '/auth/login', { login: email, password: passwords.first }
    expect(last_response.status).to eq(200), last_response.body
  end

  after { Onetime::Customer.load(customer.objid)&.destroy! }

  def change_password(count)
    from, to = passwords.rotate(count)
    post_json '/api/account/change-password', { password: from, newpassword: to, 'password-confirm': to }
    last_response.status
  end

  it 'sends 10 notices for 12 changes, and every change succeeds' do
    expect(Array.new(12) { |count| change_password(count) }).to all(eq(200))
    expect(published.count(:password_changed)).to eq(10)
  end

  it 'changes the password without a notice when the count fails' do
    allow(Onetime::Security::NoticeEmailLimit).to receive(:redis).and_raise(Redis::CannotConnectError)

    expect(change_password(0)).to eq(200)
    expect(published).not_to include(:password_changed)
    expect(Onetime::Customer.load(customer.objid).passphrase?(passwords.last)).to be(true)
  end
end
