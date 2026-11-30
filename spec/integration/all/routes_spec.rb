# spec/integration/all/routes_spec.rb
#
# frozen_string_literal: true

require_relative '../integration_spec_helper'

RSpec.describe 'routes_try', type: :integration do
  before(:all) do
    require 'rack'
    require 'rack/mock'
    require 'base64'
    # Clear Redis env vars to ensure test config defaults are used (port 2163)
    @original_rack_env = ENV['RACK_ENV']
    @original_redis_url = ENV['REDIS_URL']
    @original_valkey_url = ENV['VALKEY_URL']
    ENV.delete('REDIS_URL')
    ENV.delete('VALKEY_URL')
    # Ensure RACK_ENV is test so boot! is idempotent
    ENV['RACK_ENV'] = 'test'
    @app = Rack::Builder.parse_file('config.ru')
    @mock_request = Rack::MockRequest.new(@app)
    # Basic Auth header for API requests (bypasses CSRF)
    @api_auth_header = { 'HTTP_AUTHORIZATION' => "Basic #{Base64.strict_encode64('test:apikey')}" }
  end

  after(:all) do
    if @original_rack_env
      ENV['RACK_ENV'] = @original_rack_env
    else
      ENV.delete('RACK_ENV')
    end
    if @original_redis_url
      ENV['REDIS_URL'] = @original_redis_url
    else
      ENV.delete('REDIS_URL')
    end
    if @original_valkey_url
      ENV['VALKEY_URL'] = @original_valkey_url
    else
      ENV.delete('VALKEY_URL')
    end
  end

  # GET /feedback: the feedback page is gone (!5028). Old links redirect to
  # the configured contact page on the canonical domain, and are Not Found
  # otherwise. Unit cases: apps/web/core/spec/controllers/page_feedback_redirect_spec.rb
  describe 'GET /feedback' do
    let(:canonical_host) { OT.conf.get('site.host') }

    it 'redirects temporarily to the contact URL on the canonical domain' do
      allow(Onetime::Config).to receive(:site_contact_url)
        .and_return('https://help.example.com/intake/support')

      response = @mock_request.get('/feedback', 'HTTP_HOST' => canonical_host)

      expect(response.status).to eq(302)
      expect(response.headers['location']).to eq('https://help.example.com/intake/support')
      expect(response.headers['cache-control']).to eq('no-store')
    end

    # Otto strips a trailing slash and answers HEAD from the GET route.
    it 'redirects /feedback/ and HEAD /feedback the same way' do
      allow(Onetime::Config).to receive(:site_contact_url)
        .and_return('https://help.example.com/intake/support')

      slash = @mock_request.get('/feedback/', 'HTTP_HOST' => canonical_host)
      head  = @mock_request.head('/feedback', 'HTTP_HOST' => canonical_host)

      [slash, head].each do |response|
        expect(response.status).to eq(302)
        expect(response.headers['location']).to eq('https://help.example.com/intake/support')
      end
    end

    it 'does not answer POST /feedback with a redirect' do
      allow(Onetime::Config).to receive(:site_contact_url)
        .and_return('https://help.example.com/intake/support')

      response = @mock_request.post('/feedback', 'HTTP_HOST' => canonical_host)

      expect(response.status).not_to eq(302)
      expect(response.headers['location']).to be_nil
    end

    it 'is Not Found when no contact URL is configured' do
      allow(Onetime::Config).to receive(:site_contact_url).and_return(nil)

      response = @mock_request.get('/feedback', 'HTTP_HOST' => canonical_host)

      expect(response.status).to eq(404)
      expect(response.headers['location']).to be_nil
    end

    it 'is Not Found on a different host with custom domains disabled' do
      expect(Onetime::Runtime.features.domains?).to be(false)
      allow(Onetime::Config).to receive(:site_contact_url)
        .and_return('https://help.example.com/intake/support')

      response = @mock_request.get('/feedback', 'HTTP_HOST' => 'alias.example.net')

      expect(response.status).to eq(404)
      expect(response.headers['location']).to be_nil
    end

    it 'is Not Found when a trusted proxy forwards an unresolved host to the canonical origin' do
      allow(Onetime::Config).to receive(:site_contact_url)
        .and_return('https://help.example.com/intake/support')

      response = @mock_request.get('/feedback',
        'REMOTE_ADDR' => '127.0.0.1',
        'HTTP_HOST' => canonical_host,
        'HTTP_X_FORWARDED_HOST' => '127.0.0.2:3000')

      expect(response.status).to eq(404)
      expect(response.headers['location']).to be_nil
    end
  end

  it 'Authentication is enabled' do
    result = begin
      OT.conf.get('site.authentication.signin')
    end
    expect(result).to eq(true)
  end

  it 'With default configuration, can access the sign-in page' do
    result = begin
      response = @mock_request.get('/signin')
      response.status
    end
    expect(result).to eq(200)
  end

  it 'With default configuration, can access the sign-in page' do
    result = begin
      response = @mock_request.get('/signup')
      response.status
    end
    expect(result).to eq(200)
  end

  # The refused page rides along as ?redirect= (SigninReturnPath), so the
  # sign-in flow returns the visitor to it.
  it 'With default configuration, dashboard redirects to sign-in with a return path' do
    result = begin
      response = @mock_request.get('/dashboard')
      [response.status, response.headers["location"]]
    end
    expect(result).to eq([302, "/signin?redirect=%2Fdashboard"])
  end

  # The expiration-warning email links here; a signed-out owner must land
  # back on the list after signing in, not on the default page.
  it 'With default configuration, /recent redirects to sign-in with a return path' do
    result = begin
      response = @mock_request.get('/recent?page=2')
      [response.status, response.headers["location"]]
    end
    expect(result).to eq([302, "/signin?redirect=%2Frecent%3Fpage%3D2"])
  end

  # SSO account-linking interstitials (#3840 Phases 3+4) are entered by
  # full-page load (backend redirect / emailed link). Without explicit
  # routes.txt entries the SPA shell is still served — but via the not-found
  # fallback with a 404 status. Pin the explicit 200.
  it 'serves the SPA shell with 200 for the SSO linking interstitials' do
    %w[/link-sso/sampletoken /sso-link-confirm/sampletoken].each do |path|
      response = @mock_request.get(path)
      expect(response.status).to eq(200), "#{path} responded #{response.status}"
    end
  end

  # Pricing deep links exist FOR external full-page loads
  # (/pricing/:product/:interval) — same explicit-entry requirement.
  it 'serves the SPA shell with 200 for pricing deep links' do
    response = @mock_request.get('/pricing/identity_plus/month')
    expect(response.status).to eq(200)
  end

  it 'Disable authentication for all routes' do
    result = begin
      old_conf = OT.instance_variable_get(:@conf)
      new_conf = {
        'site' => {
          'secret' => 'notnil',
          'authentication' => {
            'enabled' => false,
            'signin' => true,
          }
        },
        'mail' => {
          'truemail' => {},
        }
      }
      OT.instance_variable_set(:@conf, new_conf)
      processed_conf = OT::Config.after_load(OT.conf)
      OT.instance_variable_set(:@conf, old_conf)
      processed_conf['site']['authentication']['signin']
    end
    expect(result).to eq(false)
  end

  it 'With auth disabled, dashboard still redirects' do
    old_conf = OT.instance_variable_get(:@conf)
    result   = begin
      # The booted config with authentication off: a request reads settings
      # from every section the middleware stack covers.
      new_conf = OT::Config.deep_merge(
        old_conf,
        'site' => { 'secret' => 'notnil', 'authentication' => { 'enabled' => false } },
      )
      OT.instance_variable_set(:@conf, new_conf)
      @mock_request.get('/dashboard').status
    ensure
      OT.instance_variable_set(:@conf, old_conf)
    end
    expect(result).to eq(302)
  end

  it 'Can access the API generate endpoint' do
    # V1 generate endpoint creates a random secret (no auth/data required)
    # API routes bypass CSRF entirely because:
    # - API v1 removed session auth (Basic Auth or anonymous only)
    # - Anonymous requests are stateless (no session to exploit)
    response = @mock_request.post('/api/v1/generate')

    # Anonymous generate should work (not be blocked by CSRF)
    # May return 200 (success) or 401 (if auth required) but NOT 403 (CSRF)
    expect(response.status).not_to eq(403)
  end

  it 'Can post to a bogus endpoint and get a 404' do
    result = begin
      response = @mock_request.post('/api/v1/generate2', @api_auth_header)
      content = Familia::JsonSerializer.parse(response.body)
      [response.status, content["error"]]
    end
    # With invalid Basic Auth, returns 404 with "Not authorized" message
    # (Basic Auth bypasses CSRF, but auth validation fails - route not found for unauthorized)
    expect(result[0]).to eq(404)
  end

  it 'Can access the API status' do
    result = begin
      response = @mock_request.get('/api/v2/status')
      content = Familia::JsonSerializer.parse(response.body)
      [response.status, content["status"], content["locale"]]
    end
    expect(result).to eq([200, "nominal", "en"])
  end

  it 'Can access the API share endpoint (requires auth)' do
    # API routes bypass CSRF, so unauthenticated requests reach the API
    response = @mock_request.post('/api/v2/secret/conceal')

    # Should NOT be 403 (CSRF rejection) - API routes bypass CSRF
    # Will be 401 (unauthorized) or similar API-level error
    expect(response.status).not_to eq(403)
  end

  it 'Can post to a bogus v2 endpoint and get rejection' do
    response = @mock_request.post('/api/v2/generate2')

    # Should NOT be 403 (CSRF rejection) - API routes bypass CSRF
    expect(response.status).not_to eq(403)
  end

  it 'Can post to v2 colonel endpoint and get rejection' do
    response = @mock_request.post('/api/v2/colonel/info')

    # Should NOT be 403 (CSRF rejection) - API routes bypass CSRF
    expect(response.status).not_to eq(403)
  end

end
