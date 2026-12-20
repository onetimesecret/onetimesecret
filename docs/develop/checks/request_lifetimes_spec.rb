# frozen_string_literal: true

require_relative '../../../spec/integration/integration_spec_helper'

RSpec.describe 'D050 nested lifetime in mounted V3 guest requests', type: :integration do
  include_context 'auth_rack_test'

  let(:app) do
    @ttl_probe ||= begin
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

  rows = JSON.parse(File.read(File.join(__dir__, 'request_lifetimes.json')))
  raise 'Missing D050 fixtures' unless rows.length == 8

  %w[conceal generate].each do |action|
    rows.each do |label, input, seconds, _schema|
      it "#{action} handles #{label}" do
        nested = { 'ttl' => input }
        if action == 'conceal'
          nested['secret'] = 'synthetic duration fixture'
        else
          allow(Onetime::Utils).to receive(:strand).with(anything, kind_of(Hash)).and_return('synthetic-only')
        end

        durations = []
        allow(Onetime::Receipt).to receive(:spawn_pair).and_wrap_original do |call, *args, **opts, &block|
          durations << args.fetch(1)
          call.call(*args, **opts, &block)
        end

        body = JSON.generate('secret' => nested)
        expect(body).to include('"ttl":3600.0') if label == 'whole float token'
        post "/api/v3/guest/secret/#{action}", body,
          { 'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'application/json' }
        expect(last_response.status).to eq(200)
        expect(durations).to eql([seconds])
        record = JSON.parse(last_response.body).fetch('record')
        expect(record.fetch('receipt').fetch('secret_ttl')).to eql(seconds)
        expect(record.fetch('secret').fetch('secret_ttl')).to eql(seconds)
      end
    end
  end
end
