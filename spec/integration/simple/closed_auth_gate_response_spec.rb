# spec/integration/simple/closed_auth_gate_response_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration — closed sign-in / sign-up gate responses
# =============================================================================
#
# In simple mode POST /auth/login and POST /auth/create-account are served by
# Core::Controllers::Authentication#authenticate and
# Core::Controllers::Registration#create_account. When Base#signin_enabled? or
# Base#signup_enabled? is false, they return a JSON error to the SPA or
# redirect HTML requests to the app root.
#
# They used to `raise OT::Redirect.new('/')`, an exception class that has
# since been removed. Otto's router rescues every exception a handler raises
# before Core::Middleware::ErrorHandling (outside the router) can see it, and
# that class had no Otto error handler, so every closed gate answered an
# unhandled 500. Two reports, one cause:
#
#   1. Sign-in or sign-up switched off globally (AUTH_SIGNIN / AUTH_SIGNUP)
#      on the canonical host.
#   2. QA Garden gate 4, case-domains-on-localhost (v0.27.0-rc1): simple mode,
#      DOMAINS_ENABLED=true, HOST=localhost, sign-up open. PublicSuffix cannot
#      parse `localhost`, so the canonical host set was empty, DomainStrategy
#      classified every host :invalid, and :invalid is not an operator host
#      (ADR-024#operator-defaults-require-positive-classification). Both gates
#      took the custom-domain default-OFF branch, so they were closed even with
#      the global switches on, and the closed answer was the same 500. Since
#      ADR-054 a configured host is matched by name, so localhost classifies
#      :canonical; a host nobody configured still classifies :invalid.
#
# The examples assert the classification as well as the status, so a change
# in DomainStrategy cannot make them pass for the wrong reason.
#
# RUN:
#   tests/lanes/run simple
#   tests/lanes/run simple --only \
#     spec/integration/simple/closed_auth_gate_response_spec.rb
#
# =============================================================================

require_relative '../integration_spec_helper'

RSpec.describe 'closed sign-in / sign-up gate response — simple mode', type: :integration do
  include Rack::Test::Methods

  # Memoized: repeated generate_rack_url_map calls corrupt middleware state.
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
  end

  # Start with a fresh session and CSRF token for either request format.
  def post_auth(host, path, payload, json:)
    clear_cookies
    header 'Host', host
    header 'Content-Type', nil
    header 'Accept', json ? 'application/json' : 'text/html'
    get '/'
    token = last_response.headers['X-CSRF-Token']
    raise "CSRF setup failed: GET / returned #{last_response.status} with no X-CSRF-Token" if token.to_s.empty?

    header 'X-CSRF-Token', token
    params = payload.merge(shrimp: token)
    header 'Content-Type', 'application/json' if json
    post path, json ? JSON.generate(params) : params

    last_response
  end

  def post_login(host, json: true)
    post_auth(host, '/auth/login', { login: 'nobody@example.com', password: 'integration-test-pw' }, json:)
  end

  def post_create_account(host, json: true)
    post_auth(
      host,
      '/auth/create-account',
      {
        login: "newbie-#{SecureRandom.hex(4)}@test.local",
        password: 'integration-test-pw',
        agree: true,
      },
      json:,
    )
  end

  def expect_closed_gate_redirect(response, strategy:)
    aggregate_failures do
      expect(response.headers['O-Domain-Strategy']).to eq(strategy),
        "setup check: expected the host to classify :#{strategy}, got " \
        "#{response.headers['O-Domain-Strategy'].inspect}"
      expect(response.status).to eq(302),
        "expected the closed gate to answer 302, got #{response.status}: #{response.body[0, 300]}"
      expect(URI(response.headers['location'].to_s).path).to eq('/')
    end
  end

  def expect_closed_gate_error(response, strategy:, message:)
    expect(response.headers['O-Domain-Strategy']).to eq(strategy)
    expect(response.status).to eq(403)
    expect(response.headers['location']).to be_nil
    expect(response.media_type).to eq('application/json')
    expect(JSON.parse(response.body)).to eq('error' => message)
  end

  # ---------------------------------------------------------------------------
  # 1. Global switches off, canonical host.
  # ---------------------------------------------------------------------------
  context 'with sign-in and sign-up switched off globally (canonical host)' do
    let(:host) { '127.0.0.1:3000' } # site.host in spec/config.test.yaml

    before do
      allow(Onetime::CustomDomain::SigninConfig).to receive(:global_signin_enabled).and_return(false)
      allow(Onetime::CustomDomain::SignupConfig).to receive(:global_signup_enabled).and_return(false)
    end

    it 'returns a JSON error for POST /auth/login' do
      expect_closed_gate_error(post_login(host), strategy: 'canonical', message: 'Sign-in is unavailable on this site.')
    end

    it 'returns a JSON error for POST /auth/create-account' do
      expect_closed_gate_error(post_create_account(host), strategy: 'canonical', message: 'Sign-up is unavailable on this site.')
    end

    it 'redirects HTML POST /auth/login to the app root' do
      expect_closed_gate_redirect(post_login(host, json: false), strategy: 'canonical')
    end

    it 'redirects HTML POST /auth/create-account to the app root' do
      expect_closed_gate_redirect(post_create_account(host, json: false), strategy: 'canonical')
    end
  end

  context 'with sign-in and sign-up switched on globally (canonical host)' do
    let(:host) { '127.0.0.1:3000' }

    before do
      allow(Onetime::CustomDomain::SigninConfig).to receive(:global_signin_enabled).and_return(true)
      allow(Onetime::CustomDomain::SignupConfig).to receive(:global_signup_enabled).and_return(true)
    end

    it 'lets POST /auth/login through to credential checking' do
      response = post_login(host)
      expect(response.headers['O-Domain-Strategy']).to eq('canonical')
      expect(response.status).to eq(401)
      expect(JSON.parse(response.body)).to include('code' => 'invalid_credentials')
    end
  end

  # ---------------------------------------------------------------------------
  # 2. Domains on, configured host `localhost` (QA Garden case-domains-on-localhost).
  # ---------------------------------------------------------------------------
  #
  # HOST=localhost with no DEFAULT_DOMAIN. PublicSuffix cannot parse
  # `localhost`, and Rack::DetectHost never detects it, so before ADR-054
  # every request classified :invalid and both gates were closed. A configured
  # host is now matched by name: localhost classifies :canonical and the
  # global switches decide, while a host nobody configured stays :invalid.
  context 'with the domains feature on and localhost as the configured host' do
    before(:all) do
      # Flip the runtime flag, not the env var (the lane env is shared).
      @original_features        = Onetime::Runtime.features
      Onetime::Runtime.features = @original_features.with(domains_enabled: true)
      Onetime::Middleware::DomainStrategy.configure(enabled: true, site_host: 'localhost:3000')
    end

    after(:all) do
      Onetime::Runtime.features = @original_features if @original_features
      Onetime::Middleware::DomainStrategy.initialize_from_config
    end

    before do
      # Sign-up open, as in the Garden case.
      allow(Onetime::CustomDomain::SigninConfig).to receive(:global_signin_enabled).and_return(true)
      allow(Onetime::CustomDomain::SignupConfig).to receive(:global_signup_enabled).and_return(true)
    end

    it 'classifies localhost :canonical and lets POST /auth/login through to credential checking' do
      response = post_login('localhost:3000')
      expect(response.headers['O-Domain-Strategy']).to eq('canonical')
      expect(response.status).to eq(401)
      expect(JSON.parse(response.body)).to include('code' => 'invalid_credentials')
    end

    it 'classifies localhost :canonical and lets POST /auth/create-account through' do
      response = post_create_account('localhost:3000')
      aggregate_failures do
        expect(response.headers['O-Domain-Strategy']).to eq('canonical')
        expect(response.status).not_to eq(403), response.body[0, 300]
        expect(response.status).to be < 500, response.body[0, 300]
      end
    end

    it 'returns a JSON error for POST /auth/login on a host nobody configured' do
      expect_closed_gate_error(post_login('other.test:3000'), strategy: 'invalid', message: 'Sign-in is unavailable on this site.')
    end

    it 'returns a JSON error for POST /auth/create-account on a host nobody configured' do
      expect_closed_gate_error(post_create_account('other.test:3000'), strategy: 'invalid', message: 'Sign-up is unavailable on this site.')
    end
  end
end
