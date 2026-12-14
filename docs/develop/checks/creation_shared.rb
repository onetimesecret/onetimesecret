# frozen_string_literal: true

require_relative '../../../spec/integration/integration_spec_helper'

RSpec.shared_examples 'creation parameters on mounted routes' do |*fixtures|
  include_context 'auth_rack_test'

  let(:app) do
    @creation_probe_app ||= begin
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

  def sign_in_for_probe
    customer = Onetime::Customer.new(email: "creation-check-#{SecureRandom.hex(8)}@example.com")
    customer.update_passphrase('Synthetic-Test1234!')
    customer.verified = 'true'
    customer.save
    post_json '/auth/login', { login: customer.email, password: 'Synthetic-Test1234!' }
    expect(last_response.status).to eq(200)
  end

  rows = fixtures.flat_map do |name|
    JSON.parse(File.read(File.join(__dir__, name)))
  end
  raise 'Empty creation matrix' if rows.empty?

  rows.each do |id, operation, payload, expected|
    %w[/api/v2 /api/v2/guest /api/v3 /api/v3/guest].each do |prefix|
      path = "#{prefix}/secret/#{operation}"
      it "#{id} on #{path} with #{payload.to_json} returns #{expected}" do
        env = { 'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'application/json' }
        if prefix == '/api/v3'
          sign_in_for_probe
          env['HTTP_X_CSRF_TOKEN'] = fetch_csrf_token
        end
        post path, payload.to_json, env
        expect(last_response.status).to eq(expected)
        if expected == 200
          record = JSON.parse(last_response.body).fetch('record')
          expect(record.dig('receipt', 'identifier')).to be_a(String)
          expect(record.dig('secret', 'identifier')).to be_a(String)
        end
      end
    end
  end
end
