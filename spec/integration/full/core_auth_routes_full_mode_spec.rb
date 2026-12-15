# spec/integration/full/core_auth_routes_full_mode_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration (Rack-level, full auth mode, real Valkey)
# =============================================================================
#
# apps/web/core/routes.txt registers the simple-mode sign-in, sign-up and
# password-reset handlers under /auth/* in every auth mode. In full mode
# Auth::Application (Rodauth) owns /auth, and these handlers must refuse:
# they authenticate against the Redis passphrase, write a Redis passphrase,
# and mint sessions without the active-session join key.
#
# The app under test is Core::Application ALONE, with no Rack::URLMap and no
# Onetime::Application::MountBoundaryGuard in front of it. That is
# deliberate: it is the only way to reach the core handlers at their
# canonical paths in full mode, so a regression in the handlers' own mode
# check cannot hide behind mount order or the guard
# (spec/integration/full/active_sessions_spec.rb covers the wire path).
#
# RUN:
#   tests/lanes/run full-sqlite --only spec/integration/full/core_auth_routes_full_mode_spec.rb
#
# =============================================================================

require 'spec_helper'

RSpec.describe 'Core simple-mode auth routes in full auth mode', type: :integration do
  include Rack::Test::Methods

  before(:all) do
    unless Onetime.auth_config.full_enabled?
      raise 'requires AUTHENTICATION_MODE=full: run it through tests/lanes/run full-sqlite'
    end

    Onetime::Application::Registry.prepare_application_registry unless Onetime::Application::Registry.mount_mappings.any?
    @core_app = Core::Application.new
  end

  def app
    @core_app
  end

  # Fresh session and CSRF token from core itself, then the POST. A 403 here
  # is a CSRF setup failure, not a result, so it raises.
  def post_json(path, payload)
    clear_cookies
    header 'Content-Type', nil
    header 'Accept', 'application/json'
    get '/'
    token = last_response.headers['X-CSRF-Token']
    raise "CSRF setup failed: GET / returned #{last_response.status} with no X-CSRF-Token" if token.to_s.empty?

    header 'Content-Type', 'application/json'
    header 'X-CSRF-Token', token
    post path, JSON.generate(payload.merge(shrimp: token))

    raise "CSRF rejected by the stack (403): #{last_response.body[0, 300]}" if last_response.status == 403

    last_response
  end

  # The handler's refusal, told apart from other 404s: /auth/reset-password
  # also answers 404 for an unknown key (its MissingSecret rescue), with a
  # different body. Same discriminator as
  # spec/integration/simple/restrict_to_enforcement_spec.rb.
  def refused_as_not_found?(response)
    return false unless response.status == 404

    body = JSON.parse(response.body)
    body['error_type'] == 'RecordNotFound' && body['error'] == 'Not Found'
  rescue JSON::ParserError
    false
  end

  def describe_response(response)
    "got #{response.status}: #{response.body[0, 300]}"
  end

  it 'refuses POST /auth/login as not found' do
    response = post_json('/auth/login', { login: 'nobody@example.com', password: 'integration-test-pw' })

    expect(refused_as_not_found?(response)).to be(true), describe_response(response)
  end

  it 'refuses POST /auth/create-account as not found' do
    payload  = {
      login: "newbie-#{SecureRandom.hex(4)}@example.com",
      password: 'integration-test-pw',
      'password-confirm': 'integration-test-pw',
    }
    response = post_json('/auth/create-account', payload)

    expect(refused_as_not_found?(response)).to be(true), describe_response(response)
  end

  it 'refuses POST /auth/reset-password-request as not found' do
    response = post_json('/auth/reset-password-request', { login: 'nobody@example.com' })

    expect(refused_as_not_found?(response)).to be(true), describe_response(response)
  end

  it 'refuses POST /auth/reset-password as not found' do
    payload  = {
      key: SecureRandom.hex(16),
      password: 'integration-test-pw',
      'password-confirm': 'integration-test-pw',
    }
    response = post_json('/auth/reset-password', payload)

    expect(refused_as_not_found?(response)).to be(true), describe_response(response)
  end

  it 'refuses POST /auth/reset-password/:key as not found' do
    payload  = { password: 'integration-test-pw', 'password-confirm': 'integration-test-pw' }
    response = post_json("/auth/reset-password/#{SecureRandom.hex(16)}", payload)

    expect(refused_as_not_found?(response)).to be(true), describe_response(response)
  end

  # Control: the refusal is scoped to the handlers above. Core logout is
  # mode-aware (it ends the active-session row) and stays served, so the
  # 404s above are not the app failing to route /auth/* at all.
  it 'still serves POST /auth/logout' do
    response = post_json('/auth/logout', {})

    expect(response.status).to eq(200), describe_response(response)
  end
end
