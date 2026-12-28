# spec/integration/simple/json_number_range_spec.rb
#
# frozen_string_literal: true

require_relative '../integration_spec_helper'

# The mounted applications, each through the whole middleware stack. The auth
# application is mounted in full mode only: see
# spec/integration/full/json_number_range_auth_mount_spec.rb.
# rubocop:disable-next RSpec/DescribeClass, RSpec/BeforeAfterAll, RSpec/InstanceVariable
RSpec.describe 'JSON number range on the mounts of simple mode', :aggregate_failures, type: :integration do
  include_context 'auth_rack_test'

  before(:all) do
    Onetime.boot! :test
    Onetime::Application::Registry.reset!
    Onetime::Application::Registry.prepare_application_registry
    @number_range_app = Onetime::Application::Registry.generate_rack_url_map
  end

  let(:app) { @number_range_app }

  before { clear_cookies }

  def json_request(method, path, body)
    custom_request(method, path, {}, { input: body, 'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'application/json' })
  end

  def stored_secrets
    Onetime::Secret.dbclient.scan_each(match: "#{Onetime::Secret.prefix}:*").to_a.sort
  end

  # 1e200000 is a BigDecimal and cheap to convert, so that these examples fail
  # by their answer and not by a timeout when the check is missing.
  %w[1e200000 1e309].each do |number|
    [
      ['/api/v3/guest/secret/generate', %({"secret":{"length":#{number}}})],
      ['/api/v3/guest/secret/generate', %({"secret":{"ttl":-#{number}}})],
      ['/api/v2/guest/secret/generate', %({"secret":{"length":#{number}}})],
      ['/api/v3/guest/secret/conceal', %({"secret":{"secret":"text","ttl":#{number}}})],
      ['/api/v1/generate', %({"ttl":#{number}})],
      ['/api/incoming/secret', %({"secret":{"memo":#{number}}})],
      ['/api/account/account', %({"locale":#{number}})],
      ['/auth/login', %({"login":#{number}})],
    ].each do |path, body|
      it "refuses #{body} at #{path}" do
        before = stored_secrets
        json_request('POST', path, body)

        expect(last_response.status).to eq(400), last_response.body
        expect(JSON.parse(last_response.body)).to eq('message' => 'Invalid JSON request body')
        expect(stored_secrets).to eq(before)
      end
    end
  end

  it 'refuses it on a page that reads no body' do
    json_request('GET', '/', '{"locale":1e200000}')
    expect(last_response.status).to eq(400)
  end

  # Rack::Parser skips such a type and Otto parses the body. The leading space
  # keeps NormalizeContentType from giving the body the type application/json.
  %w[v2 v3].each do |version|
    [
      ['generate', '{"secret":{"length":1e309}}', 'length'],
      ['generate', '{"secret":{"ttl":1e309}}', 'ttl'],
      ['conceal', '{"secret":{"secret":"text","ttl":-1e309}}', 'ttl'],
    ].each do |kind, body, field|
      it "refuses #{body} at #{version} #{kind} when only Otto reads it as JSON" do
        before = stored_secrets
        custom_request(
          'POST', "/api/#{version}/guest/secret/#{kind}", {},
          { input: (' ' * 300) + body, 'CONTENT_TYPE' => 'application/json-patch+json', 'HTTP_ACCEPT' => 'application/json' }
        )

        expect(last_response.status).to eq(422), last_response.body
        expect(JSON.parse(last_response.body)).to include('field' => field)
        expect(stored_secrets).to eq(before)
      end
    end

    it "still takes numbers in range at #{version}" do
      json_request('POST', "/api/#{version}/guest/secret/generate", '{"secret":{"length":16.0,"ttl":3.6e3}}')

      expect(last_response.status).to eq(200), last_response.body
      record = JSON.parse(last_response.body).fetch('record')
      secret = Onetime::Secret.load(record.dig('secret', 'identifier'))
      expect(secret.decrypted_secret_value.length).to eq(16)
    end
  end
end
