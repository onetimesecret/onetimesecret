# frozen_string_literal: true

# D022. Capture only the requested length. Never generate or retrieve a password.
require_relative '../../../spec/integration/integration_spec_helper'

RSpec.describe 'Length passed to the generator on mounted routes', type: :integration do
  include_context 'auth_rack_test'

  let(:app) do
    @length_probe_app ||= begin
      Onetime::Application::Registry.reset!
      Onetime::Application::Registry.prepare_application_registry
      Onetime::Application::Registry.generate_rack_url_map
    end
  end

  before(:all) { Onetime.boot! :test }

  before do
    clear_cookies
    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email).and_return(true)
  end

  def start_length_session
    customer = Onetime::Customer.new(email: "length-check-#{SecureRandom.hex(8)}@example.com")
    customer.update_passphrase('Synthetic-Test1234!')
    customer.verified = 'true'
    customer.save
    post_json '/auth/login', { login: customer.email, password: 'Synthetic-Test1234!' }
    expect(last_response.status).to eq(200)
  end

  it 'uses the baseline lane configuration' do
    expect(OT.conf.get('site.secret_options.password_generation.default_length')).to eq(12)
  end

  cases = JSON.parse(File.read(File.join(__dir__, 'generation-lengths.json')))
  raise 'Missing length cases' unless cases.size == 10

  %w[/api/v2 /api/v2/guest /api/v3 /api/v3/guest].each do |prefix|
    path = "#{prefix}/secret/generate"
    cases.each do |row|
      it "#{path} #{row.fetch('id')}" do
        env = { 'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'application/json' }
        if prefix == '/api/v3'
          start_length_session
          env['HTTP_X_CSRF_TOKEN'] = fetch_csrf_token
        end

        observed = []
        allow(Onetime::Utils).to receive(:strand).with(anything, kind_of(Hash)) do |length, _|
          observed << (length.is_a?(Integer) ? length : :unexpected_type)
          'synthetic-only'
        end

        post path, row.fetch('body').to_json, env
        expected = row.fetch('length')
        expect(last_response.status).to eq(expected.nil? ? 422 : 200)
        expect(observed).to eq(expected.nil? ? [] : [expected])
      end
    end
  end
end
