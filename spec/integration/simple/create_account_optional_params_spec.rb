# spec/integration/simple/create_account_optional_params_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration - a sign-up that fails leaves no record, SIMPLE mode
# =============================================================================
#
# AccountAPI::Logic::Account::CreateAccount writes the Customer and has no
# transaction to take it back. A step that raises after the write leaves a
# record for a sign-up that was answered with an error, and the address cannot
# sign up again.
#
# RUN:
#   tests/lanes/run --only spec/integration/simple/create_account_optional_params_spec.rb
#
# =============================================================================

require_relative '../integration_spec_helper'

RSpec.describe 'Sign-up parameters that cannot be read, simple mode', type: :integration do
  include Rack::Test::Methods

  def app
    @rack_app ||= begin
      Onetime::Application::Registry.reset!
      Onetime::Application::Registry.prepare_application_registry
      Onetime::Application::Registry.generate_rack_url_map
    end
  end

  before(:all) do
    Onetime.boot! :test
    app
  end

  before do
    skip 'requires simple auth mode' if Onetime.auth_config.full_enabled?

    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email).and_return(true)
  end

  after do
    customer&.destroy!
  end

  let(:email) { "optional-params-#{SecureRandom.hex(8)}@integration-test.example.com" }

  def customer
    Onetime::Customer.find_by_email(email)
  end

  # Rack::UTF8Sanitizer passes a body with another declared charset on as it
  # is, so invalid bytes reach the sign-up only with one.
  def sign_up(extra = '')
    clear_cookies
    header 'Content-Type', nil
    header 'Accept', 'application/json'
    get '/'
    token = last_response.headers['X-CSRF-Token']

    header 'Content-Type', 'application/json; charset=iso-8859-1'
    header 'X-CSRF-Token', token
    fields = JSON.generate(login: email, password: 'integration-test-pw', skill: '', shrimp: token)
    post '/auth/create-account', fields.b.sub(/\}\z/n, "#{extra.b}}".b)
    last_response
  end

  it 'completes the sign-up when the invitation is not valid UTF-8' do
    response = sign_up(%(,"invite_token":"abc\xFF"))

    expect(response.status).to eq(200), response.body
    expect(customer.passphrase?('integration-test-pw')).to be(true)
    expect(customer.provisioning_origin).to eq('invite')
  end

  it 'records an ordinary sign-up as before' do
    expect(sign_up.status).to eq(200)
    expect(customer.passphrase?('integration-test-pw')).to be(true)
    expect(customer.provisioning_origin).to eq('canonical_signup')
    expect(customer.role).to eq('customer')
  end

  it 'leaves no record when the password cannot be hashed' do
    allow_any_instance_of(Onetime::Customer).to receive(:hash_passphrase).and_raise(ArgumentError, 'not hashed')

    response = sign_up

    expect(response.status).not_to eq(200)
    expect(customer).to be_nil
  end
end
