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

  # Review finding G26-C3. Each answer is a sample of how long the request
  # took, and an address that is waiting for its link does more work than one
  # that is not. The per-address window does not bound a client that tries many
  # addresses; this limiter does, before the address is looked up. Its full-mode
  # half: apps/web/auth/spec/integration/full_mfa/verify_account_resend_enumeration_spec.rb.
  describe 'the limit on requests' do
    let(:limiter_redis) { Onetime::Customer.dbclient }

    before { @saved_conf = YAML.load(YAML.dump(OT.conf)) }

    after do
      OT.send(:conf=, @saved_conf)
      clear_limiter_keys
    end

    def clear_limiter_keys
      stale = %w[verification_resend reset_request].flat_map { |prefix| limiter_redis.keys("#{prefix}:*") }
      limiter_redis.del(*stale) unless stale.empty?
    end

    def enable_limiter(max_per_ip:, max_per_email:)
      clear_limiter_keys
      conf = YAML.load(YAML.dump(OT.conf))

      conf['site']['authentication']['verification_resend_rate_limit'] = {
        'enabled' => true, 'max_per_ip' => max_per_ip, 'max_per_email' => max_per_email,
        'window' => 900, 'lockout' => 900,
      }
      OT.send(:conf=, conf)
    end

    def resend_from(address, login)
      header 'Accept', 'application/json'
      header 'Content-Type', 'application/json'
      post '/api/account/resend-verification-email', JSON.generate(login: login), { 'REMOTE_ADDR' => address }
      [last_response.status, JSON.parse(last_response.body)]
    end

    def unknown_address = "nobody-#{SecureRandom.hex(8)}@integration-test.example.com"

    # The parts of a 429 that say why; retry_after counts down and the
    # request id is per request.
    def limited_answer(answer)
      status, body = answer
      [status, body.slice('error', 'error_type', 'max_attempts')]
    end

    limited = [429, {
      'error' => 'Too many verification email requests. Please try again later.',
      'error_type' => 'LimitExceeded',
      'max_attempts' => 2,
    }]

    it 'refuses a client after its limit, whichever addresses it names' do
      enable_limiter(max_per_ip: 2, max_per_email: 100)

      2.times { expect(resend_from('203.0.113.10', unknown_address)).to eq(uniform_answer) }

      expect(limited_answer(resend_from('203.0.113.10', unknown_address))).to eq(limited)
      expect(last_response.headers['retry-after'].to_i).to be_between(1, 900)
      expect(limiter_redis.keys('verification_resend:locked:*'))
        .to eq(['verification_resend:locked:ip:203.0.113.0'])
      expect(resend_from('198.51.100.20', unknown_address)).to eq(uniform_answer)
    end

    it 'answers the same for a pending, a verified and an unknown address, before the limit and after it' do
      create_customer(verified: false)
      verified          = Onetime::Customer.create!(email: unknown_address)
      verified.verified = true
      verified.save
      addresses         = [email, verified.email, unknown_address]
      enable_limiter(max_per_ip: 100, max_per_email: 2)

      before_limit = Array.new(2) { addresses.map { |address| resend_from('203.0.113.10', address) } }
      after_limit  = addresses.map { |address| limited_answer(resend_from('203.0.113.10', address)) }

      expect(before_limit.flatten(1)).to all(eq(uniform_answer))
      expect(after_limit).to all(eq(limited))
    ensure
      verified&.destroy!
    end

    it 'does not look the address up once the client is limited' do
      create_customer(verified: false)
      enable_limiter(max_per_ip: 2, max_per_email: 100)
      2.times { resend_from('203.0.113.10', unknown_address) }
      allow(Onetime::Customer).to receive(:find_by_email).and_call_original

      expect(limited_answer(resend_from('203.0.113.10', email))).to eq(limited)
      expect(Onetime::Customer).not_to have_received(:find_by_email)
      expect(deliveries).to be_empty
    end

    it 'counts one address from many clients, however the request spells it' do
      enable_limiter(max_per_ip: 100, max_per_email: 2)
      address = unknown_address

      expect(resend_from('203.0.113.10', address)).to eq(uniform_answer)
      expect(resend_from('198.51.100.20', " #{address.upcase} ")).to eq(uniform_answer)

      expect(limited_answer(resend_from('192.0.2.30', address))).to eq(limited)
    end

    # Otto leaves a request without a client IP when the forwarded header is
    # not an address; the auth strategy then reports nil.
    it 'counts requests that carry no client IP together' do
      enable_limiter(max_per_ip: 2, max_per_email: 100)
      allow_any_instance_of(AccountAPI::Logic::Account::ResendVerifyAccount)
        .to receive(:strategy_result).and_wrap_original do |original|
          original.call.with(metadata: original.call.metadata.merge(ip: nil))
        end

      2.times { |i| expect(resend_from("203.0.#{i}.10", unknown_address)).to eq(uniform_answer) }

      expect(limited_answer(resend_from('203.0.9.10', unknown_address))).to eq(limited)
      expect(limiter_redis.keys('verification_resend:locked:ip:*'))
        .to eq(['verification_resend:locked:ip:no-client-ip'])
    end

    it 'does not use up the allowance of the password reset request' do
      enable_limiter(max_per_ip: 100, max_per_email: 100)

      resend_from('203.0.113.10', unknown_address)

      expect(limiter_redis.keys('verification_resend:attempts:*').size).to eq(2)
      expect(limiter_redis.keys('reset_request:*')).to be_empty
    end

    it 'counts a request without an address' do
      enable_limiter(max_per_ip: 2, max_per_email: 100)

      2.times { expect(resend_from('203.0.113.10', '').first).to be_between(400, 422) }

      expect(limited_answer(resend_from('203.0.113.10', ''))).to eq(limited)
    end
  end
end
