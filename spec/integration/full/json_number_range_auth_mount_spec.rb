# spec/integration/full/json_number_range_auth_mount_spec.rb
#
# frozen_string_literal: true

# In full mode Auth::Application (Rodauth) owns /auth. The other mounts are in
# spec/integration/simple/json_number_range_spec.rb.
#
# Run: tests/lanes/run full-sqlite --only spec/integration/full/json_number_range_auth_mount_spec.rb

require 'spec_helper'

RSpec.describe 'JSON number range at the auth mount in full auth mode', :aggregate_failures, type: :integration do
  before(:all) do
    unless Onetime.auth_config.full_enabled?
      raise 'requires AUTHENTICATION_MODE=full: run it through tests/lanes/run full-sqlite'
    end

    Onetime::Application::Registry.prepare_application_registry unless Onetime::Application::Registry.mount_mappings.any?
    @app = Onetime::Application::Registry.generate_rack_url_map
  end

  it 'has Rodauth at /auth' do
    expect(Onetime::Application::Registry.mount_mappings['/auth']).to eq(Auth::Application)
  end

  %w[/auth/login /auth/create-account /auth/reset-password-request].each do |path|
    %w[1e200000 1e309].each do |number|
      it "refuses #{number} at #{path}" do
        env = Rack::MockRequest.env_for(path, method: 'POST', input: %({"login":#{number}}))
        env.update('CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'application/json')
        status, _headers, chunks = @app.call(env)
        text                     = +''
        chunks.each { |chunk| text << chunk }

        expect(status).to eq(400)
        expect(JSON.parse(text)).to eq('message' => 'Invalid JSON request body')
      end
    end
  end
end
