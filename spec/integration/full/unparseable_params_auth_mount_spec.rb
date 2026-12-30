# spec/integration/full/unparseable_params_auth_mount_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration (Rack-level, full auth mode, real Valkey)
# =============================================================================
#
# Onetime::Middleware::ValidateAPIParams answers a query that cannot be parsed,
# and a POST body with no Content-Type that cannot be parsed, on every route.
# In full mode Auth::Application (Rodauth) owns /auth, and the query of these
# routes can carry a reset or verification key. The simple lane covers the
# other mounts (spec/integration/simple/api_v3_http_boundary_spec.rb); there
# the core application answers /auth.
#
# RUN:
#   tests/lanes/run full-sqlite --only spec/integration/full/unparseable_params_auth_mount_spec.rb
#
# =============================================================================

require 'spec_helper'

RSpec.describe 'Unparseable parameters at the auth mount in full auth mode', :aggregate_failures, type: :integration do
  before(:all) do
    unless Onetime.auth_config.full_enabled?
      raise 'requires AUTHENTICATION_MODE=full: run it through tests/lanes/run full-sqlite'
    end

    Onetime::Application::Registry.prepare_application_registry unless Onetime::Application::Registry.mount_mappings.any?
    @app = Onetime::Application::Registry.generate_rack_url_map
  end

  # The query and the body go in as they are: Rack::Test would encode them.
  def raw_response(path, query: '', method: 'GET', body: '', accept: 'application/json')
    env                 = Rack::MockRequest.env_for(path, method: method, input: body)
    env['QUERY_STRING'] = query
    env['HTTP_ACCEPT']  = accept
    env.delete('CONTENT_TYPE')
    status, headers, chunks = @app.call(env)
    text                    = +''
    chunks.each { |chunk| text << chunk }
    chunks.close if chunks.respond_to?(:close)
    [status, headers, text]
  end

  it 'has Rodauth at /auth' do
    expect(Onetime::Application::Registry.mount_mappings['/auth']).to eq(Auth::Application)
  end

  # Rodauth and the routes next to it read the body that Rack::Parser parsed.
  %w[/auth/create-account /auth/login /auth/link-sso /auth/reauth].each do |path|
    it "refuses a JSON body that nests deeper than the limit at #{path}" do
      limit = Onetime::JsonRequestBody::MAX_NESTING
      env   = Rack::MockRequest.env_for(
        path,
        method: 'POST',
        input: %({"invite_token":#{'[' * limit}#{']' * limit}}),
        'CONTENT_TYPE' => 'application/json',
        'HTTP_ACCEPT' => 'application/json',
      )
      expect(@app.call(env).first).to eq(400)
    end
  end

  %w[/auth/reset-password /auth/verify-account /auth/login].each do |path|
    it "refuses an unparseable query at #{path}" do
      status, headers, body = raw_response(path, query: 'key=sensitive-query&utm_campaign=50%')

      expect(status).to eq(400)
      expect(headers['cache-control']).to eq('private, no-store')
      expect(JSON.parse(body)).to eq('message' => 'Invalid query parameters')
    end

    # A person who follows a damaged reset or verification link gets a page.
    it "answers a browser with a page for an unparseable query at #{path}" do
      status, headers, body = raw_response(
        path, query: 'key=sensitive-query&utm_campaign=50%', accept: 'text/html,application/xhtml+xml,*/*;q=0.8'
      )

      expect(status).to eq(400)
      expect(headers['content-type']).to eq('text/html; charset=utf-8')
      expect(headers['cache-control']).to eq('private, no-store')
      expect(headers['referrer-policy']).to eq('no-referrer')
      expect(body).to include('<h1>Bad request</h1>')
      expect(body).not_to include('sensitive-query', 'utm_campaign')
    end

    it "leaves the same query, percent-encoded, to Rodauth at #{path}" do
      status, _headers, body = raw_response(path, query: 'key=sensitive-query&utm_campaign=50%25')

      expect(status).to be < 500
      expect(body).not_to include('Invalid query parameters')
    end

    ['%ZZ', '0=1&a[][%E9]=1&a[][%E9]=2'].each do |form|
      it "refuses the unparseable body #{form} with no Content-Type at #{path}" do
        status, _headers, body = raw_response(path, method: 'POST', query: 'key=sensitive-query', body: form)

        expect(status).to eq(400)
        expect(JSON.parse(body)).to eq('message' => 'Invalid form parameters')
      end
    end
  end
end
