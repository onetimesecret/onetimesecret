# spec/integration/simple/resend_verification_email_spec.rb
#
# frozen_string_literal: true

# POST /api/account/resend-verification-email in simple auth mode.
#
# Review finding R5-09: the endpoint only knew the full-mode flow, so in simple
# mode it answered {"sent": true} and sent nothing. It now sends for the
# accounts a sign-in would send for, through the same per-address window
# (Onetime::Security::VerificationEmailWindow), and answers the same for every
# address. Full mode: spec/integration/full/routes/resend_verification_email_spec.rb.

require_relative '../integration_spec_helper'
require 'rack/test'

RSpec.describe 'POST /api/account/resend-verification-email in simple mode', type: :integration do
  include Rack::Test::Methods

  def app
    @app ||= begin
      Onetime::Application::Registry.reset!
      Onetime::Application::Registry.prepare_application_registry
      Onetime::Application::Registry.generate_rack_url_map
    end
  end

  before(:all) do
    require 'onetime'
    Onetime.boot! :test
    app
  end

  let(:email) { "resend-#{SecureRandom.hex(8)}@integration-test.example.com" }
  let(:deliveries) { [] }

  before do
    skip 'requires simple auth mode' if Onetime.auth_config.full_enabled?
    expect(OT.conf.get('site.authentication.autoverify').to_s).not_to eq('true')

    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email) do |template, data, **|
      deliveries << { template: template, email: data[:email_address], secret: data[:secret] }
      true
    end
  end

  after do
    Onetime::Customer.find_by_email(email)&.destroy!
    Onetime::Security::VerificationEmailWindow.reset!(email)
  end

  def create_customer(**fields)
    Onetime::Customer.create!(email: email).tap do |cust|
      fields.each { |name, value| cust.public_send(:"#{name}=", value) }
      cust.save
    end
  end

  def resend(login)
    header 'Accept', 'application/json'
    header 'Content-Type', 'application/json'
    post '/api/account/resend-verification-email', JSON.generate(login: login)
    [last_response.status, JSON.parse(last_response.body)]
  end

  uniform_answer = [200, { 'sent' => true }]

  it 'sends an unverified account a new verification link' do
    cust = create_customer(verified: false)

    expect(resend(email)).to eq(uniform_answer)

    link = cust.reset_secret.value
    expect(link).not_to be_nil
    expect(deliveries).to eq([{ template: :welcome, email: email, secret: link }])
    expect(Onetime::Secret.load(link).kind).to eq('account_verification')
  end

  it 'sends to the address of the account, however the request spells it' do
    create_customer(verified: false)

    expect(resend(" #{email.upcase} ")).to eq(uniform_answer)

    expect(deliveries.map { |mail| mail[:email] }).to eq([email])
  end

  it 'sends once per address per window, whichever path asked first' do
    cust = create_customer(verified: false)
    expect(Onetime::Security::VerificationEmailWindow.claim?(email)).to be(true)

    expect(resend(email)).to eq(uniform_answer)

    expect(deliveries).to be_empty
    expect(cust.reset_secret.value).to be_nil
  end

  it 'answers the same and sends nothing for an address that is not registered' do
    expect(resend(email)).to eq(uniform_answer)
    expect(deliveries).to be_empty
  end

  it 'answers the same and sends nothing for a verified account' do
    create_customer(verified: true, verified_by: 'email')

    expect(resend(email)).to eq(uniform_answer)
    expect(deliveries).to be_empty
  end

  # The cases below are the ones a sign-in sends nothing for either
  # (Core::Logic::Authentication::AuthenticateSession#process).
  it 'sends nothing for a suspended account' do
    create_customer(verified: false, suspended: true)

    expect(resend(email)).to eq(uniform_answer)
    expect(deliveries).to be_empty
  end

  it 'sends nothing when accounts verify themselves at sign-up' do
    create_customer(verified: false)
    allow(OT.conf).to receive(:get).and_call_original
    allow(OT.conf).to receive(:get).with('site.authentication.autoverify').and_return('true')

    expect(resend(email)).to eq(uniform_answer)
    expect(deliveries).to be_empty
  end

  it 'sends nothing on an install restricted to SSO' do
    create_customer(verified: false)
    allow(Onetime.auth_config).to receive(:sso_only_enabled?).and_return(true)

    expect(resend(email)).to eq(uniform_answer)
    expect(deliveries).to be_empty
  end

  it 'answers the same when the send fails' do
    create_customer(verified: false)
    allow(Onetime::Security::VerificationEmailWindow).to receive(:claim?).and_raise(Redis::CannotConnectError)

    expect(resend(email)).to eq(uniform_answer)
    expect(deliveries).to be_empty
  end
end
