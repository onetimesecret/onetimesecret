# spec/integration/simple/closed_auth_gate_response_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration — closed sign-in / sign-up gate answers 302, not 500
# =============================================================================
#
# In simple mode POST /auth/login and POST /auth/create-account are served by
# Core::Controllers::Authentication#authenticate and
# Core::Controllers::Registration#create_account. When Base#signin_enabled? or
# Base#signup_enabled? is false they answer a 302 to the app root
# (Base#redirect_closed_gate).
#
# They used to `raise OT::Redirect.new('/')`. Otto's router rescues every
# exception a handler raises before Core::Middleware::ErrorHandling (outside
# the router) can see it, and Onetime::Redirect has no Otto error handler, so
# every closed gate answered an unhandled 500. Two reports, one cause:
#
#   1. Sign-in or sign-up switched off globally (AUTH_SIGNIN / AUTH_SIGNUP)
#      on the canonical host.
#   2. QA Garden gate 4, case-domains-on-localhost (v0.27.0-rc1): simple mode,
#      DOMAINS_ENABLED=true, HOST=localhost, sign-up open. PublicSuffix cannot
#      parse `localhost`, so the canonical host set is empty, DomainStrategy
#      classifies every host :invalid, and :invalid is not an operator host
#      (ADR-024#operator-defaults-require-positive-classification). Both gates
#      take the custom-domain default-OFF branch, so they are closed even with
#      the global switches on, and the closed answer was the same 500.
#
# The examples assert the classification as well as the status, so a change
# in DomainStrategy cannot make them pass for the wrong reason.
#
# REQUIREMENTS:
# - Valkey running on port 2163: pnpm run test:database:start
# - AUTHENTICATION_MODE=simple
#
# RUN:
#   tests/lanes/run simple
#   # or directly:
#   RACK_ENV=test AUTHENTICATION_MODE=simple bundle exec rspec \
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

  # Fresh session and CSRF token, then the POST in the shape the SPA sends
  # (useAuth.ts: JSON body, JSON Accept). A missing token draws a 403 from
  # the CSRF middleware, which would read as a gate result, so setup failure
  # is loud.
  def post_json(host, path, payload)
    clear_cookies
    header 'Host', host
    header 'Content-Type', nil
    header 'Accept', 'application/json'
    get '/'
    token = last_response.headers['X-CSRF-Token']
    raise "CSRF setup failed: GET / returned #{last_response.status} with no X-CSRF-Token" if token.to_s.empty?

    header 'Content-Type', 'application/json'
    header 'X-CSRF-Token', token
    post path, JSON.generate(payload.merge(shrimp: token))

    if last_response.status == 403
      raise "CSRF rejected by the stack (403): #{last_response.body[0, 300]}. " \
            'This is a session/middleware problem, not a gate result.'
    end

    last_response
  end

  def post_login(host)
    post_json(host, '/auth/login', { login: 'nobody@example.com', password: 'integration-test-pw' })
  end

  def post_create_account(host)
    post_json(
      host,
      '/auth/create-account',
      {
        login: "newbie-#{SecureRandom.hex(4)}@test.local",
        password: 'integration-test-pw',
        agree: true,
      }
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

  def expect_open_gate(response, strategy:)
    aggregate_failures do
      expect(response.headers['O-Domain-Strategy']).to eq(strategy)
      expect(response.status).not_to eq(302), 'the open gate must not redirect away'
      expect(response.status).to be < 500, "got #{response.status}: #{response.body[0, 300]}"
    end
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

    it 'answers POST /auth/login with a 302 to /, not a 500' do
      expect_closed_gate_redirect(post_login(host), strategy: 'canonical')
    end

    it 'answers POST /auth/create-account with a 302 to /, not a 500' do
      expect_closed_gate_redirect(post_create_account(host), strategy: 'canonical')
    end
  end

  context 'with sign-in and sign-up switched on globally (canonical host)' do
    let(:host) { '127.0.0.1:3000' }

    before do
      allow(Onetime::CustomDomain::SigninConfig).to receive(:global_signin_enabled).and_return(true)
      allow(Onetime::CustomDomain::SignupConfig).to receive(:global_signup_enabled).and_return(true)
    end

    # Control: the same requests reach the handlers' own logic when the
    # gates are open, so the 302s above come from the gates.
    it 'lets POST /auth/login through to credential checking' do
      expect_open_gate(post_login(host), strategy: 'canonical')
    end
  end

  # ---------------------------------------------------------------------------
  # 2. Domains on, unparseable canonical host (QA Garden case-domains-on-localhost).
  # ---------------------------------------------------------------------------
  context 'with the domains feature on and an unparseable canonical host (localhost)' do
    let(:host) { 'localhost:3000' }

    before(:all) do
      # Flip the runtime flag, not the env var (the lane env is shared), and
      # point the classifier at `localhost` as the only canonical host, which
      # is what HOST=localhost with no DEFAULT_DOMAIN gives in a deployment:
      # the primary does not parse, so the parsed canonical set is empty.
      @original_features        = Onetime::Runtime.features
      Onetime::Runtime.features = @original_features.with(domains_enabled: true)
      @original_canonical_set   = Onetime::Middleware::DomainStrategy.instance_variable_get(:@canonical_domains_parsed)
      @original_anchor_set      = Onetime::Middleware::DomainStrategy.instance_variable_get(:@anchor_domains_parsed)
      Onetime::Middleware::DomainStrategy.instance_variable_set(:@canonical_domains_parsed, [])
      Onetime::Middleware::DomainStrategy.instance_variable_set(:@anchor_domains_parsed, [])
    end

    after(:all) do
      Onetime::Runtime.features = @original_features if @original_features
      Onetime::Middleware::DomainStrategy.instance_variable_set(:@canonical_domains_parsed, @original_canonical_set)
      Onetime::Middleware::DomainStrategy.instance_variable_set(:@anchor_domains_parsed, @original_anchor_set)
    end

    before do
      # Sign-up open, as in the Garden case: the gates are closed by the
      # :invalid classification alone.
      allow(Onetime::CustomDomain::SigninConfig).to receive(:global_signin_enabled).and_return(true)
      allow(Onetime::CustomDomain::SignupConfig).to receive(:global_signup_enabled).and_return(true)
    end

    it 'answers POST /auth/login with a 302 to /, not a 500' do
      expect_closed_gate_redirect(post_login(host), strategy: 'invalid')
    end

    it 'answers POST /auth/create-account with a 302 to /, not a 500' do
      expect_closed_gate_redirect(post_create_account(host), strategy: 'invalid')
    end
  end
end
