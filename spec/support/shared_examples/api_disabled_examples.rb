# spec/support/shared_examples/api_disabled_examples.rb
#
# frozen_string_literal: true

require 'base64'

# API_ENABLED=false over the real mount table, for each auth mode.
#
# The host group includes 'auth_rack_test' and CustomerSessionFailureMatrix
# and defines `sign_in!`, which leaves a signed-in session in the cookie jar
# and its customer in @matrix_customer.
#
# Two stacks are built from one registry. The enabled one makes the fixtures
# (session, API key, bearer token, stored secret) and is the control: the same
# requests must work there, so a 404 from the other one is the switch and not
# a bad fixture.
RSpec.shared_examples 'the API disabled by API_ENABLED=false' do
  let(:stacks) { { enabled: build_stack(true), disabled: build_stack(false) } }
  let(:current) { { stack: :enabled } }
  let(:app) { ->(env) { stacks.fetch(current[:stack]).call(env) } }
  let(:plaintext) { 'api disabled fixture' }
  let(:payload) { { secret: { secret: plaintext, ttl: 3600 } } }

  before do
    clear_cookies
    %w[Authorization Content-Type Accept X-CSRF-Token Origin].each { |name| header name, nil }
    allow(Onetime.auth_config).to receive(:paseto_enabled?).and_return(true)
    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email).and_return(true)
    stacks
  end

  def build_stack(enabled)
    api            = OT.conf.get('site.interface.api')
    original       = OT.conf.get('site.interface.api.enabled')
    api['enabled'] = enabled
    registry       = Onetime::Application::Registry
    registry.reset!
    registry.prepare_application_registry
    registry.generate_rack_url_map
  ensure
    api['enabled'] = original
  end

  # The bootstrap payload reads the setting per request, so the setting and
  # the stack change together.
  def with_api_disabled
    api             = OT.conf.get('site.interface.api')
    original        = OT.conf.get('site.interface.api.enabled')
    api['enabled']  = false
    current[:stack] = :disabled
    yield
  ensure
    api['enabled']  = original
    current[:stack] = :enabled
  end

  def call_api(method, path, body: nil, authorization: nil, csrf: nil)
    env                       = { 'HTTP_ACCEPT' => 'application/json' }
    env['HTTP_AUTHORIZATION'] = authorization if authorization
    env['HTTP_X_CSRF_TOKEN']  = csrf if csrf
    env['CONTENT_TYPE']       = 'application/json' if body
    custom_request(method, path, body ? JSON.generate(body) : {}, env)
    last_response
  end

  # Each key with its value and expiry, so a refused call that wrote, rotated,
  # consumed or touched any record in the datastore shows.
  def datastore
    db = Familia.dbclient
    db.scan_each(match: '*').to_a.uniq.sort.to_h { |key| [key, [db.dump(key), db.expiretime(key)]] }
  end

  def datastore_commands
    count = 0
    allow_any_instance_of(Redis::Client).to receive(:call_v).and_wrap_original do |original, *args, &block|
      count += 1
      original.call(*args, &block)
    end
    yield
    count
  end

  def expect_api_disabled(description)
    expect(last_response.status).to eq(404), "#{description}: #{last_response.status} #{last_response.body[0, 200]}"
    expect(last_response.headers['set-cookie']).to be_nil, "#{description} set a cookie"
    return if last_request.head?

    expect(JSON.parse(last_response.body)).to include('error_type' => 'ApiDisabled', 'code' => 'API_DISABLED')
  end

  def refuse_all(requests)
    before   = datastore
    commands = datastore_commands do
      requests.each do |method, path, options|
        call_api(method, path, **(options || {}))
        expect_api_disabled("#{method} #{path}")
      end
    end
    expect(commands).to eq(0)
    expect(datastore).to eq(before)
  end

  def create_guest_pair
    call_api('POST', '/api/v3/guest/secret/conceal', body: payload)
    expect(last_response.status).to eq(200), last_response.body
    record = json_response.fetch('record')
    [record.dig('receipt', 'identifier'), record.dig('secret', 'identifier')]
  end

  def basic_credentials
    @matrix_customer.regenerate_apitoken
    "Basic #{Base64.strict_encode64("#{@matrix_customer.extid}:#{@matrix_customer.apitoken}")}"
  end

  it 'builds no user-facing API application', :aggregate_failures do
    build_stack(false)
    built = Onetime::Application::Registry.application_instances.keys.map(&:uri_prefix)
    expect(built).to include('/')
    expect(built.grep(%r{\A/api(/|\z)})).to eq([])
  end

  it 'refuses guests, leaves a stored secret unread, and writes nothing', :aggregate_failures do
    receipt, secret = create_guest_pair
    expect(datastore_commands { call_api('GET', "/api/v3/guest/receipt/#{receipt}") }).to be_positive

    with_api_disabled do
      refuse_all(
        [
          ['GET', '/api'], ['GET', '/api/'], ['GET', '/api/unknown'],
          ['GET', '/api/v1/status'], ['GET', '/api/v2/status'], ['GET', '/api/v3/status'],
          ['GET', '/api/v3/status/'], ['GET', '/api/v3/supported-locales'],
          ['POST', '/api/v1/share', { body: { secret: plaintext, ttl: 3600 } }],
          ['POST', '/api/v1/generate', { body: { ttl: 3600 } }],
          ['POST', "/api/v1/secret/#{secret}", { body: {} }],
          ['POST', '/api/v2/guest/secret/conceal', { body: payload }],
          ['POST', '/api/v3/guest/secret/conceal', { body: payload }],
          ['POST', '/api/v3/guest/secret/generate', { body: payload }],
          ['GET', "/api/v3/guest/secret/#{secret}"],
          ['GET', "/api/v3/secret/#{secret}/status"],
          ['POST', "/api/v2/guest/secret/#{secret}/reveal", { body: { continue: true } }],
          ['POST', "/api/v3/guest/secret/#{secret}/reveal", { body: { continue: true } }],
          ['GET', "/api/v3/guest/receipt/#{receipt}"],
          ['POST', "/api/v3/guest/receipt/#{receipt}/burn", { body: { continue: true } }],
          ['GET', '/api/incoming/config'],
          ['POST', '/api/incoming/secret', { body: { secret: plaintext } }],
          ['GET', '/api/invite/unknown-token'],
          ['POST', '/api/account/update-locale', { body: { locale: 'de' } }],
          ['GET', '/api/internal/acme/ask?domain=example.com'],
        ]
      )
    end

    # The secret survived every refused call.
    call_api('POST', "/api/v3/guest/secret/#{secret}/reveal", body: { continue: true })
    expect(last_response.status).to eq(200), last_response.body
    expect(json_response.dig('record', 'secret_value')).to eq(plaintext)
  end

  it 'answers 404 to each method before any preflight, HEAD or method refusal', :aggregate_failures do
    with_api_disabled do
      refuse_all(
        %w[GET HEAD OPTIONS POST PUT PATCH DELETE].map { |method| [method, '/api/v3/secret/conceal'] } +
                         [['HEAD', '/api/v2/status'], ['OPTIONS', '/api/v3/secret/generate']]
      )
    end
  end

  it 'refuses valid Basic credentials and rotates no key', :aggregate_failures do
    sign_in!
    basic = basic_credentials
    clear_cookies
    call_api('GET', '/api/account/', authorization: basic)
    expect(last_response.status).to eq(200), last_response.body

    with_api_disabled do
      refuse_all(
        [
          ['POST', '/api/v1/share', { body: { secret: plaintext, ttl: 3600 }, authorization: basic }],
          ['GET', '/api/v1/private/recent', { authorization: basic }],
          ['POST', '/api/v2/secret/conceal', { body: payload, authorization: basic }],
          ['GET', '/api/v2/receipt/recent', { authorization: basic }],
          ['GET', '/api/account/', { authorization: basic }],
          ['POST', '/api/v3/token', { body: {}, authorization: basic }],
        ]
      )
    end
  end

  it 'refuses a valid bearer token', :aggregate_failures do
    sign_in!
    basic  = basic_credentials
    clear_cookies
    call_api('POST', '/api/v3/token', body: {}, authorization: basic)
    expect(last_response.status).to eq(200), last_response.body
    bearer = "Bearer #{json_response.fetch('record').fetch('token')}"
    call_api('POST', '/api/v3/secret/conceal', body: payload, authorization: bearer)
    expect(last_response.status).to eq(200), last_response.body

    with_api_disabled do
      refuse_all(
        [
          ['POST', '/api/v3/secret/conceal', { body: payload, authorization: bearer }],
          ['POST', '/api/v3/secret/generate', { body: payload, authorization: bearer }],
          ['GET', '/api/v3/receipt/recent', { authorization: bearer }],
          ['GET', '/api/v3/version', { authorization: bearer }],
        ]
      )
    end
  end

  it 'refuses a signed-in browser session with its CSRF token', :aggregate_failures do
    sign_in!
    csrf = fetch_csrf_token
    call_api('GET', '/api/account/', csrf: csrf)
    expect(last_response.status).to eq(200), last_response.body

    with_api_disabled do
      refuse_all(
        [
          ['POST', '/api/v3/secret/conceal', { body: payload, csrf: csrf }],
          ['GET', '/api/v3/receipt/recent', { csrf: csrf }],
          ['POST', '/api/v3/token', { body: {}, csrf: csrf }],
          ['GET', '/api/account/', { csrf: csrf }],
          ['POST', '/api/account/apitoken', { body: {}, csrf: csrf }],
          ['POST', '/api/account/destroy', { body: { confirmation: matrix_password }, csrf: csrf }],
          ['GET', '/api/domains/', { csrf: csrf }],
          ['GET', '/api/organizations/', { csrf: csrf }],
          ['POST', '/api/organizations/', { body: { display_name: 'Refused' }, csrf: csrf }],
          ['GET', '/api/colonel/stats', { csrf: csrf }],
        ]
      )
    end
  end

  it 'reports the API disabled to the web UI and keeps its pages, health and logout', :aggregate_failures do
    _receipt, secret = create_guest_pair
    sign_in!

    with_api_disabled do
      call_api('GET', '/bootstrap/me')
      expect(last_response.status).to eq(200)
      expect(json_response).to include('authenticated' => true)
      expect(json_response.dig('api', 'enabled')).to be(false)

      ['/dashboard', "/secret/#{secret}", '/help', '/robots.txt', '/health'].each do |path|
        header 'Accept', nil
        get path
        expect(last_response.body).not_to include('API_DISABLED'), path
      end
      get '/health'
      expect(last_response.status).to eq(200)
      get "/secret/#{secret}"
      expect(last_response.status).to eq(200)

      post_json '/auth/logout'
      expect(last_response.status).to be_between(200, 302)
      call_api('GET', '/bootstrap/me')
      expect(json_response).to include('authenticated' => false)
    end

    call_api('GET', "/api/v3/secret/#{secret}/status")
    expect(json_response.dig('record', 'state')).to eq('new')
  end

  it 'leaves the ACME service to its own switch', :aggregate_failures do
    allow(OT.conf).to receive(:get).and_call_original
    allow(OT.conf).to receive(:get).with('features.domains.acme.enabled', nil).and_return(true)
    require File.join(Onetime::HOME, 'apps/internal/acme/application')
    stacks[:disabled] = build_stack(false)

    with_api_disabled do
      call_api('GET', '/api/internal/acme/ask?domain=unknown.example.com')
      expect(last_response.body).not_to include('API_DISABLED')
      expect(Onetime::Application::Registry.application_instances.keys).to include(Internal::ACME::Application)

      call_api('GET', '/api/internal/other')
      expect_api_disabled('GET /api/internal/other')
    end
  end
end
