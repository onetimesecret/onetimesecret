# spec/integration/simple/api_key_password_change_spec.rb
#
# frozen_string_literal: true

# An API key is shown in the account settings, and any signed-in session can
# make a new one. So a key from before a password change or reset goes with
# the old password, as the sessions do: in simple auth mode in AccountAPI's
# UpdatePassword and ResetPassword (CredentialChangeSessionRevocation). In
# full mode the Rodauth hooks do it:
# spec/integration/full/api_key_password_change_spec.rb.
#
# Run: tests/lanes/run simple --only spec/integration/simple/api_key_password_change_spec.rb

require_relative '../integration_spec_helper'

RSpec.describe 'An API key in simple mode', :aggregate_failures, type: :integration do
  include_context 'auth_rack_test'

  let(:password) { 'Before-Change1234!' }
  let(:new_password) { 'After-Change5678!' }
  let(:email) { "api-key-#{SecureRandom.hex(8)}@integration-test.example.com" }
  let!(:customer) do
    Onetime::Customer.create!(email: email, verified: true, verified_by: 'legacy').tap do |record|
      record.update_passphrase!(password)
    end
  end
  let(:app) do
    @api_key_password_change_app ||= begin
      Onetime::Application::Registry.reset!
      Onetime::Application::Registry.prepare_application_registry
      Onetime::Application::Registry.generate_rack_url_map
    end
  end

  before(:all) { Onetime.boot! :test }

  before do
    skip 'requires simple auth mode' unless Onetime.auth_config.simple_enabled?

    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email).and_return(true)
    clear_cookies
  end

  after { stored&.destroy! }

  def stored
    Onetime::Customer.load(customer.objid)
  end

  def sign_in(with: password)
    clear_cookies
    post_json '/auth/login', { login: email, password: with }
    last_response.status
  end

  # As the account settings do.
  def make_api_key
    post_json '/api/account/apitoken'
    expect(last_response.status).to eq(200), last_response.body
    json_response.dig('record', 'apitoken').tap { |key| expect(key.to_s).not_to be_empty }
  end

  # An API client has none of the browser's cookies.
  def api_status(key)
    with_session(:api_client) do
      get '/api/v2/receipt/recent', {},
        { 'HTTP_AUTHORIZATION' => "Basic #{Base64.strict_encode64("#{email}:#{key}")}" }
      last_response.status
    end
  end

  def change_password
    post_json '/api/account/change-password',
      { password: password, newpassword: new_password, 'password-confirm': new_password }
    last_response.status
  end

  def reset_password
    clear_cookies
    post_json '/auth/reset-password-request', { login: email }
    expect(last_response.status).to eq(200), last_response.body
    post_json '/auth/reset-password',
      { key: stored.reset_secret.value, password: new_password, 'password-confirm': new_password }
    last_response.status
  end

  # API v1 answers every refused key with 404, and names the status it means.
  def api_v1_status(key)
    with_session(:api_v1_client) do
      get '/api/v1/authcheck', {},
        { 'HTTP_AUTHORIZATION' => "Basic #{Base64.strict_encode64("#{email}:#{key}")}" }
      [last_response.status, last_response.headers['X-OTS-Intended-Status']]
    end
  end

  def expect_removed(key)
    expect(api_status(key)).to eq(401)
    expect(api_v1_status(key)).to eq([404, '401'])
    expect(stored.apitoken.to_s).to be_empty
  end

  # The key cannot be removed until the block returns.
  def while_it_cannot_be_removed
    broken = true
    allow_any_instance_of(Onetime::Customer).to receive(:discard_apitoken!).and_wrap_original do |original, *args|
      raise Redis::CannotConnectError if broken

      original.call(*args)
    end
    yield
  ensure
    broken = false
  end

  # A request of a session that was signed in before the password changed,
  # stopped after the session was accepted and before the key is written.
  def api_key_request_in_flight
    strategy = double(
      session: { 'authenticated' => true, 'authenticated_at' => Familia.now.to_i - 60 },
      user: stored, auth_method: 'sessionauth', metadata: {},
    )
    AccountAPI::Logic::Account::GenerateAPIToken.new(strategy, {}).tap(&:raise_concerns)
  end

  # A request of such a session that saves the customer it loaded when it
  # was accepted.
  def preference_update_in_flight
    strategy = double(
      session: { 'authenticated' => true, 'authenticated_at' => Familia.now.to_i - 60 },
      user: stored, auth_method: 'sessionauth', metadata: {},
    )
    AccountAPI::Logic::Account::UpdateNotificationPreference
      .new(strategy, { 'field' => 'notify_on_reveal', 'value' => 'true' }).tap(&:raise_concerns)
  end

  it 'is removed by a password change' do
    expect(sign_in).to eq(200), last_response.body
    key = make_api_key
    expect(api_status(key)).to eq(200)
    expect(api_v1_status(key).first).to eq(200)

    expect(change_password).to eq(200), last_response.body

    expect(stored.passphrase?(new_password)).to be(true)
    expect_removed(key)
  end

  it 'is removed by a password reset' do
    expect(sign_in).to eq(200), last_response.body
    key = make_api_key
    expect(api_status(key)).to eq(200)

    expect(reset_password).to eq(200), last_response.body

    expect(stored.passphrase?(new_password)).to be(true)
    expect_removed(key)
  end

  it 'can be made again by the session that changed the password' do
    expect(sign_in).to eq(200), last_response.body
    key = make_api_key
    expect(change_password).to eq(200), last_response.body

    new_key = make_api_key

    expect(new_key).not_to eq(key)
    expect(api_status(new_key)).to eq(200)
    expect(api_status(key)).to eq(401)
  end

  it 'is not left behind by a session that a password reset retires' do
    request = api_key_request_in_flight

    expect(reset_password).to eq(200), last_response.body

    expect { request.process }.to raise_error(Onetime::FormError)
    expect(request.apitoken).to be_nil
    expect(stored.apitoken.to_s).to be_empty
  end

  it 'is not left behind by a session that a password change retires' do
    expect(sign_in).to eq(200), last_response.body
    request = api_key_request_in_flight

    expect(change_password).to eq(200), last_response.body

    expect { request.process }.to raise_error(Onetime::FormError)
    expect(stored.apitoken.to_s).to be_empty
  end

  it 'is not written back by a request that began before the password changed' do
    expect(sign_in).to eq(200), last_response.body
    key     = make_api_key
    request = preference_update_in_flight

    expect(change_password).to eq(200), last_response.body
    watermark = stored.last_password_update.to_i
    changed   = stored.updated.to_f
    request.process

    expect(stored.notify_on_reveal?).to be(true)
    expect(stored.updated.to_f).to be > changed
    expect(stored.last_password_update.to_i).to eq(watermark)
    expect(stored.passphrase?(new_password)).to be(true)
    expect_removed(key)
  end

  it 'is still made for a session signed in after the password changed' do
    expect(sign_in).to eq(200), last_response.body
    expect(change_password).to eq(200), last_response.body
    # A sign-in in the second of the change counts as one from before it.
    sleep 0.05 while Familia.now.to_i <= stored.last_password_update.to_i
    expect(sign_in(with: new_password)).to eq(200), last_response.body

    expect(api_status(make_api_key)).to eq(200)
  end

  # The password is written before the key is removed, so the change stands
  # and the failure is reported.
  it 'is reported when a password change cannot remove it' do
    expect(sign_in).to eq(200), last_response.body
    key = make_api_key
    allow(Onetime.auth_logger).to receive(:error).and_call_original

    while_it_cannot_be_removed { expect(change_password).to eq(200), last_response.body }

    expect(Onetime.auth_logger).to have_received(:error)
      .with('[credential-change] api_key_discard_FAILED', hash_including(customer_id: customer.extid))
    expect(stored.passphrase?(new_password)).to be(true)
    expect(api_status(key)).to eq(200)
  end
end
