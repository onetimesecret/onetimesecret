# apps/web/auth/spec/integration/full/demo_mode_password_reset_spec.rb
#
# frozen_string_literal: true

# The route docs/operations/demo-mode.md gives an account that has no way to
# sign in after `bin/ots customers verify` (review finding G12-Q2): list its
# mail domain, then request the password reset from the sign-in page.
#
# Everything runs for real up to the SMTP connection: the operator's
# verification, the reset request, the publisher's synchronous fallback, the
# demo mail policy, the mailed link and the sign-in.
#
# Run: tests/lanes/run full-sqlite --only apps/web/auth/spec/integration/full/demo_mode_password_reset_spec.rb

require_relative '../../spec_helper'
require 'rack/test'
require 'auth/operations/customers/set_verification'

RSpec.describe 'Password reset for a verified account in demo mode', type: :integration do
  include Rack::Test::Methods

  before(:all) { boot_onetime_app }

  let(:account_email) { unique_test_email('demo-reset') }
  let(:mail_domain) { account_email.split('@').last }
  let(:new_password) { 'ChosenAfterListing123!' }
  let(:sent) { [] }
  let(:customer) { Onetime::Customer.new(email: account_email).tap(&:save) }
  let!(:account_id) do
    auth_db[:accounts].insert(
      email: account_email, status_id: AuthTestConstants::STATUS_UNVERIFIED, external_id: customer.extid,
    )
  end

  before do
    # A provider is configured. Only the connection to it is replaced.
    backend = Onetime::Mail::Delivery::SMTP.new(host: 'localhost')
    allow(backend).to receive(:deliver_with_settings) { |message, _settings| sent << message }
    allow(Onetime::Mail::Mailer).to receive(:delivery_backend).and_return(backend)
    allow_any_instance_of(Onetime::Jobs::Publisher).to receive(:jobs_enabled?).and_return(false)
  end

  after { customer.destroy! }

  # The policy a process reads at boot: listing a domain takes a restart.
  def boot_with_mail_domains(domains)
    allow(Onetime).to receive(:demo_mode).and_return(
      Onetime::DemoMode.from_env('DEMO_MODE' => 'true', 'MAIL_ALLOWED_DOMAINS' => domains),
    )
  end

  def verify_as_operator
    op = Auth::Operations::Customers::SetVerification.new(
      customer: customer, verified: true, actor: 'cli', verified_by: 'cli_provision',
    )
    expect(op.call).to eq(:success)
    expect(op.no_sign_in_method?).to be(true)
  end

  def request_reset
    clear_cookies
    response = csrf_json_post('/auth/reset-password-request', login: account_email)
    expect(response.status).to eq(200), response.body
  end

  def mailed_key
    expect(sent.map { |message| message.to }).to eq([[account_email]])
    sent.first.body.to_s[/reset-password\?key=(\S+)/, 1] ||
      sent.first.text_part.body.decoded[/reset-password\?key=(\S+)/, 1]
  end

  it 'mails nothing until the domain is listed, then the mailed link sets a password that signs in' do
    boot_with_mail_domains('other.example')
    verify_as_operator
    request_reset
    expect(sent).to be_empty

    boot_with_mail_domains(mail_domain)

    # The first request counts against the resend window although its message
    # was blocked, so one made straight after the restart is answered the same
    # and mails nothing.
    request_reset
    expect(sent).to be_empty

    auth_db[:account_password_reset_keys].where(id: account_id)
      .update(email_last_sent: Time.now - 301)
    request_reset
    key = CGI.unescape(mailed_key)

    clear_cookies
    csrf_json_post('/auth/reset-password', key: key, password: new_password)
    expect(last_response.status).to eq(200), last_response.body

    # A session made in the same second as the reset counts as stale.
    Timecop.travel(Time.now + 2) do
      clear_cookies
      csrf_json_post('/auth/login', login: account_email, password: new_password)
      expect(last_response.status).to eq(200), last_response.body
    end
  end
end
