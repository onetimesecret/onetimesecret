# spec/support/shared_examples/api_disabled_examples.rb
#
# frozen_string_literal: true

require 'base64'

# API_ENABLED=false over the real mount table, for each auth mode: API access
# for scripts is off, and each request that the web UI makes still works.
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

  def expect_api_disabled(description, status: 404)
    expect(last_response.status).to eq(status), "#{description}: #{last_response.status} #{last_response.body[0, 200]}"
    return if last_request.head?

    expect(JSON.parse(last_response.body)).to include('error_type' => 'ApiDisabled', 'code' => 'API_DISABLED')
  end

  def refuse_all(requests)
    before   = datastore
    commands = datastore_commands do
      requests.each do |method, path, options|
        call_api(method, path, **(options || {}))
        expect_api_disabled("#{method} #{path}")
        expect(last_response.headers['set-cookie']).to be_nil, "#{method} #{path} set a cookie"
      end
    end
    expect(commands).to eq(0)
    expect(datastore).to eq(before)
  end

  def expect_ok(description = "#{last_request.request_method} #{last_request.path}")
    expect(last_response.status).to eq(200), "#{description}: #{last_response.status} #{last_response.body[0, 200]}"
  end

  def create_guest_pair
    call_api('POST', '/api/v3/guest/secret/conceal', body: payload)
    expect_ok
    record = json_response.fetch('record')
    [record.dig('receipt', 'identifier'), record.dig('secret', 'identifier')]
  end

  def basic_credentials
    @matrix_customer.regenerate_apitoken
    "Basic #{Base64.strict_encode64("#{@matrix_customer.extid}:#{@matrix_customer.apitoken}")}"
  end

  def stored_apitoken = Onetime::Customer.find_by_extid(@matrix_customer.extid).apitoken

  it 'builds every API application except v1 and v2', :aggregate_failures do
    build_stack(true)
    enabled = Onetime::Application::Registry.application_instances.keys.map(&:uri_prefix)
    build_stack(false)
    disabled = Onetime::Application::Registry.application_instances.keys.map(&:uri_prefix)
    expect(enabled - disabled).to contain_exactly('/api/v1', '/api/v2')
  end

  it 'answers 404 on v1 and v2 and touches no record', :aggregate_failures do
    _receipt, secret = create_guest_pair

    with_api_disabled do
      refuse_all(
        [
          ['GET', '/api/v1'], ['GET', '/api/v1/status'], ['GET', '/api/v2/status'], ['GET', '/api/v2/unknown'],
          ['HEAD', '/api/v2/status'], ['OPTIONS', '/api/v2/secret/conceal'],
          ['POST', '/api/v1/share', { body: { secret: plaintext, ttl: 3600 } }],
          ['POST', "/api/v1/secret/#{secret}", { body: {} }],
          ['POST', '/api/v2/secret/conceal', { body: payload }],
          ['POST', '/api/v2/guest/secret/conceal', { body: payload }],
          ['POST', "/api/v2/guest/secret/#{secret}/reveal", { body: { continue: true } }],
        ]
      )
    end
  end

  it 'lets a visitor create, open and burn a secret in the web UI', :aggregate_failures do
    with_api_disabled do
      receipt, secret = create_guest_pair
      call_api('GET', "/api/v3/guest/secret/#{secret}")
      expect_ok
      call_api('GET', "/api/v3/guest/receipt/#{receipt}")
      expect_ok
      call_api('POST', "/api/v3/guest/secret/#{secret}/reveal", body: { continue: true })
      expect_ok
      expect(json_response.dig('record', 'secret_value')).to eq(plaintext)

      receipt, = create_guest_pair
      call_api('POST', "/api/v3/guest/receipt/#{receipt}/burn", body: { continue: true })
      expect_ok
      call_api('GET', '/api/v3/status')
      expect_ok
    end
  end

  it 'lets a signed-in user work in the web UI', :aggregate_failures do
    sign_in!

    with_api_disabled do
      csrf = fetch_csrf_token
      call_api('POST', '/api/v3/secret/conceal', body: payload, csrf: csrf)
      expect_ok
      %w[/api/v3/receipt/recent /api/account/ /api/domains/ /api/organizations/].each do |path|
        call_api('GET', path, csrf: csrf)
        expect_ok
      end

      call_api('GET', '/bootstrap/me')
      expect(json_response).to include('authenticated' => true)
      expect(json_response.dig('api', 'enabled')).to be(false)
    end
  end

  # A proxy that asks for its own Basic password forwards the header with each
  # request the browser makes.
  it 'lets a session through beside an unrelated Authorization header', :aggregate_failures do
    sign_in!
    proxy = "Basic #{Base64.strict_encode64('staff:proxy-password')}"

    with_api_disabled do
      %w[/api/v3/receipt/recent /api/account/ /api/domains/].each do |path|
        call_api('GET', path, authorization: proxy)
        expect_ok
      end
      clear_cookies
      call_api('POST', '/api/v3/guest/secret/conceal', body: payload, authorization: proxy)
      expect_ok
    end
  end

  it 'refuses a valid API key', :aggregate_failures do
    sign_in!
    basic = basic_credentials
    clear_cookies
    call_api('GET', '/api/account/', authorization: basic)
    expect_ok

    with_api_disabled do
      refuse_all(
        [
          ['POST', '/api/v1/share', { body: { secret: plaintext, ttl: 3600 }, authorization: basic }],
          ['POST', '/api/v2/secret/conceal', { body: payload, authorization: basic }],
          ['GET', '/api/v2/receipt/recent', { authorization: basic }],
        ]
      )
      [
        ['GET', '/api/account/'], ['GET', '/api/account/entitlements'], ['GET', '/api/domains/'],
        ['GET', '/api/v3/version'], ['POST', '/api/v3/token'],
      ].each do |method, path|
        clear_cookies
        call_api(method, path, authorization: basic)
        expect(last_response.status).to eq(401), "#{method} #{path}: #{last_response.status}"
        expect(json_response['message']).to include('API_DISABLED'), "#{method} #{path}: #{last_response.body}"
      end
    end
  end

  it 'refuses a valid bearer token', :aggregate_failures do
    sign_in!
    basic  = basic_credentials
    clear_cookies
    call_api('POST', '/api/v3/token', body: {}, authorization: basic)
    expect_ok
    bearer = "Bearer #{json_response.fetch('record').fetch('token')}"
    call_api('POST', '/api/v3/secret/conceal', body: payload, authorization: bearer)
    expect_ok

    with_api_disabled do
      [
        ['POST', '/api/v3/secret/conceal', payload], ['POST', '/api/v3/secret/generate', payload],
        ['GET', '/api/v3/receipt/recent', nil], ['GET', '/api/v3/version', nil],
      ].each do |method, path, body|
        clear_cookies
        call_api(method, path, body: body, authorization: bearer)
        expect(last_response.status).to eq(401), "#{method} #{path}: #{last_response.status}"
      end
    end
  end

  it 'issues no API credential to a session, and keeps the stored key', :aggregate_failures do
    sign_in!
    basic_credentials
    key = stored_apitoken
    expect(key).not_to be_empty

    with_api_disabled do
      csrf = fetch_csrf_token
      ['/api/account/apitoken', '/api/v3/token'].each do |path|
        call_api('POST', path, body: {}, csrf: csrf)
        expect_api_disabled("POST #{path}", status: 403)
      end
    end
    expect(stored_apitoken).to eq(key)
  end
end
