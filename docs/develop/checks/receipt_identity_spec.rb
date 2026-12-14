# frozen_string_literal: true

# D035. Compare both aliases to the requested identifier, without printing any of them.
require_relative '../../../spec/integration/integration_spec_helper'

RSpec.describe 'V3 receipt GET identity', type: :integration do
  include_context 'auth_rack_test'

  let(:app) do
    @receipt_probe_app ||= begin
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

  def start_receipt_session
    customer = Onetime::Customer.new(email: "receipt-check-#{SecureRandom.hex(8)}@example.com")
    customer.update_passphrase('Synthetic-Test1234!')
    customer.verified = 'true'
    customer.save
    post_json '/auth/login', { login: customer.email, password: 'Synthetic-Test1234!' }
    expect(last_response.status).to eq(200)
  end

  %w[/api/v3/guest /api/v3].each do |prefix|
    context prefix do
      before { start_receipt_session if prefix == '/api/v3' }

      it 'uses the requested value for both aliases' do
        env = { 'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'application/json' }
        env['HTTP_X_CSRF_TOKEN'] = fetch_csrf_token if prefix == '/api/v3'
        post "#{prefix}/secret/conceal", { secret: { secret: 'synthetic receipt test', ttl: 3600 } }.to_json, env
        expect(last_response.status).to eq(200)
        identifier = JSON.parse(last_response.body).dig('record', 'receipt', 'identifier')
        expect(identifier).to be_a(String)

        get "#{prefix}/receipt/#{identifier}", {}, { 'HTTP_ACCEPT' => 'application/json' }
        expect(last_response.status).to eq(200)
        body = JSON.parse(last_response.body)
        expect(body['record']).to be_a(Hash)
        expect(body['details']).to be_a(Hash)
        %w[identifier key].each do |field|
          expect(body.fetch('record').fetch(field) == identifier).to be(true), "mismatch on #{field}"
        end
      end

      it 'returns a JSON error for an absent receipt' do
        get "#{prefix}/receipt/#{SecureRandom.hex(16)}", {}, { 'HTTP_ACCEPT' => 'application/json' }
        expect(last_response.status).to eq(404)
        body = JSON.parse(last_response.body)
        expect(body['error_type']).to eq('RecordNotFound')
        expect(body['request_id']).to be_a(String)
        expect(body.key?('error')).to be(false)
        expect(body.key?('record')).to be(false)
      end
    end
  end
end
