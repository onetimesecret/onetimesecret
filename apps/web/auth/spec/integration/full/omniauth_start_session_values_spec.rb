# apps/web/auth/spec/integration/full/omniauth_start_session_values_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration (full mode)
# =============================================================================
#
# Anyone can send the request that starts an SSO sign-in, and the browser
# chooses its parameters. The session must not keep them: each one can be as
# long as a request body, and the session is stored for every visitor.
#
# Driven through the real start route. Run with full-sqlite or full-pg-agnostic.
# =============================================================================

require_relative '../../spec_helper'
require_relative '../../support/oauth_flow_helper'
require 'omniauth-google-oauth2'

RSpec.describe 'Values an SSO start request leaves in the session', :oauth_flow, type: :integration do
  include Rack::Test::Methods
  include_context 'domains enabled'

  before(:all) { boot_onetime_app }

  let(:run_id) { SecureRandom.hex(6) }
  let(:host) { "start-#{run_id}.tenant.example.com" }
  let(:email) { "person-#{run_id}@#{host}" }
  let(:marker) { "marker-#{run_id}" }
  let(:long_value) { marker + ('x' * 50_000) }

  before do
    configure_allowed_domains(nil)
    setup_mock_auth(email: email, uid: "sub-#{run_id}")
  end

  after do
    teardown_mock_auth
    cleanup_oauth_test_fixtures
    clear_auth_database
  end

  def rack_session
    last_request.env['rack.session'].to_h
  end

  def start_sso(params = {}, headers = {})
    clear_body_headers
    { 'Host' => canonical_host }.merge(headers).each { |name, value| header name, value }
    post '/auth/sso/oidc', params
    expect_started
  end

  # A refused start stores nothing in any case, so it would prove nothing.
  def expect_started
    expect(last_response.status).to eq(302), last_response.body
    expect(last_response.location.to_s).to include('/auth/sso/oidc/callback')
  end

  def expect_nothing_kept
    expect(rack_session.keys.map(&:to_s)).not_to include('omniauth.params', 'omniauth.origin')
    expect(rack_session.to_s).not_to include(marker)
  end

  %w[origin redirect anything].each do |name|
    it "does not keep the parameter #{name}" do
      start_sso({ name => long_value })
      expect_nothing_kept
    end
  end

  it 'does not keep a nested parameter' do
    start_sso({ 'a' => { 'b' => [long_value] } })
    expect_nothing_kept
  end

  it 'does not keep a parameter from the query string' do
    clear_body_headers
    header 'Host', canonical_host
    post "/auth/sso/oidc?origin=/#{marker}&other=#{marker}"
    expect_started
    expect_nothing_kept
  end

  it 'does not keep the Referer' do
    start_sso({}, 'Referer' => "http://#{canonical_host}/#{marker}")
    expect_nothing_kept
  end

  it 'does not keep a parameter on a custom domain, and the sign-in completes', :aggregate_failures do
    setup_oauth_test_domain(host)
    start_sso({ 'origin' => long_value, 'redirect' => long_value }, 'Host' => host)
    expect_nothing_kept
    expect(rack_session['omniauth_tenant_host']).to eq(host)

    clear_body_headers
    header 'Host', host
    post '/auth/sso/oidc/callback'
    expect(last_response.status).to eq(302), last_response.body
    expect(last_response.location.to_s).not_to include('auth_error')
    expect(rack_session['account_id']).not_to be_nil
  end

  # The examples above run in OmniAuth's test mode, which has a request phase of
  # its own. This one runs the real one. It needs no network: the answer is the
  # redirect to Google.
  it 'keeps only the random state in the real request phase', :aggregate_failures do
    OmniAuth.config.test_mode = false
    clear_body_headers
    header 'Host', canonical_host
    header 'Referer', "http://#{canonical_host}/#{marker}"
    post '/auth/sso/google', { 'state' => long_value, 'origin' => long_value, 'anything' => long_value }

    expect(last_response.status).to eq(302), last_response.body
    location = URI.parse(last_response.location)
    expect(location.host).to eq('accounts.google.com')
    expect(rack_session['omniauth.state']).to match(/\A\h{48}\z/)
    expect(Rack::Utils.parse_query(location.query)['state']).to eq(rack_session['omniauth.state'])
    expect_nothing_kept
  end

  # Drives the strategy itself, with its real defaults.
  describe 'the state of a Google sign-in' do
    let(:session) { { 'omniauth.params' => { 'state' => marker }, 'omniauth.origin' => marker } }
    let(:registered) do
      OmniAuth::Strategies::GoogleOauth2.new(->(_env) { [404, {}, []] }, 'id', 'secret', name: :google)
    end
    let(:strategy) { registered.dup }

    before do
      query = Rack::Utils.build_query('state' => long_value, 'login_hint' => 'person@example.com')
      env   = Rack::MockRequest.env_for("/auth/sso/google?#{query}", method: 'POST')
      strategy.instance_variable_set(:@env, env.merge('rack.session' => session))
      Auth::Config::Hooks::OmniAuth.keep_request_params_out_of_session!(session, strategy)
    end

    it 'is the random one, not a value from the request', :aggregate_failures do
      params = strategy.authorize_params

      expect(session['omniauth.state']).to match(/\A\h{48}\z/)
      expect(params[:state]).to eq(session['omniauth.state'])
      expect(params[:login_hint]).to eq('person@example.com')
      expect(session.to_s).not_to include(marker)
    end

    it 'leaves the options of the registered strategy as they were', :aggregate_failures do
      expect(registered.options[:overridable_authorize_options]).to include(:state)
      expect(registered.options[:origin_param]).to eq('origin')
    end
  end
end
