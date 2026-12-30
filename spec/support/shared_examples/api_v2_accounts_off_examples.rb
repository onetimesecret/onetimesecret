# spec/support/shared_examples/api_v2_accounts_off_examples.rb
#
# frozen_string_literal: true

require 'base64'

# API v2 with AUTH_ENABLED=false (#4971), for each auth mode.
#
# The host group includes 'auth_rack_test' and CustomerSessionFailureMatrix
# and defines `sign_in!`, which leaves a signed-in session in the cookie jar
# and its customer in @matrix_customer.
#
# Strategies are registered when an application is built, so there are two
# stacks. The one with accounts on makes the fixtures and is the control: the
# same credential or session must work there, so a different answer from the
# other stack comes from the setting and not from a bad fixture.
RSpec.shared_examples 'API v2 with accounts off' do
  let(:stacks) { { on: build_stack(accounts: true), off: build_stack(accounts: false) } }
  let(:current) { { stack: :on } }
  let(:app) { ->(env) { stacks.fetch(current[:stack]).call(env) } }
  let(:plaintext) { 'accounts off fixture' }
  let(:payload) { { secret: { secret: plaintext, ttl: 3600 } } }

  around do |example|
    api      = OT.conf.get('site.interface.api')
    original = OT.conf.get('site.interface.api.guest_routes', nil)
    begin
      open                = %w[enabled conceal generate reveal burn show receipt].to_h { |key| [key, true] }
      api['guest_routes'] = (original || {}).merge(open)
      example.run
    ensure
      api['guest_routes'] = original
    end
  end

  before do
    clear_cookies
    %w[Authorization Content-Type Accept X-CSRF-Token Origin].each { |name| header name, nil }
    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email).and_return(true)
    stacks
  end

  def with_accounts(enabled)
    auth            = OT.conf.get('site.authentication')
    original        = OT.conf.get('site.authentication.enabled')
    auth['enabled'] = enabled
    yield
  ensure
    auth['enabled'] = original
  end

  def build_stack(accounts:)
    with_accounts(accounts) do
      registry = Onetime::Application::Registry
      registry.reset!
      registry.prepare_application_registry
      registry.generate_rack_url_map
    end
  end

  # Some code reads the setting per request, so it changes with the stack.
  def accounts_off(&)
    current[:stack] = :off
    with_accounts(false, &)
  ensure
    current[:stack] = :on
  end

  def call_api(method, path, body: nil, authorization: nil, csrf: nil)
    env                       = { 'HTTP_ACCEPT' => 'application/json' }
    env['HTTP_AUTHORIZATION'] = authorization if authorization
    env['HTTP_X_CSRF_TOKEN']  = csrf if csrf
    env['CONTENT_TYPE']       = 'application/json' if body
    custom_request(method, path, body ? JSON.generate(body) : {}, env)
    last_response
  end

  def created_pair
    expect(last_response.status).to eq(200), last_response.body
    record = json_response.fetch('record')
    [
      Onetime::Receipt.load(record.dig('receipt', 'identifier')),
      Onetime::Secret.load(record.dig('secret', 'identifier')),
    ]
  end

  def strategy_result
    last_request.env.fetch('otto.strategy_result')
  end

  def secret_storage
    [Onetime::Secret, Onetime::Receipt].to_h do |model|
      keys = model.dbclient.scan_each(match: "#{model.prefix}:*").to_a.sort
      [model.name, keys.to_h { |key| [key, model.dbclient.dump(key)] }]
    end
  end

  def basic(username, key)
    "Basic #{Base64.strict_encode64("#{username}:#{key}")}"
  end

  # The refusal says that accounts are off. It has no code, because it is not
  # a verdict on the credential, and no challenge that a browser acts on.
  def expect_account_refusal(description)
    expect(last_response.status).to eq(401), "#{description}: #{last_response.status} #{last_response.body[0, 200]}"
    expect(json_response['message']).to include('AUTH_DISABLED'), description
    expect(json_response).not_to include('code'), description
    expect(last_response.headers['www-authenticate']).to be_nil, description
  end

  account_only  = [
    ['GET', '/api/v2/receipt/recent'],
    ['GET', '/api/v2/private/recent'],
    ['GET', '/api/v2/version'],
  ].freeze
  guest_capable = [
    ['POST', '/api/v2/secret/conceal'],
    ['POST', '/api/v2/secret/generate'],
    ['GET', '/api/v2/secret/%<secret>s'],
    ['GET', '/api/v2/secret/%<secret>s/status'],
    ['POST', '/api/v2/secret/%<secret>s/reveal'],
    ['GET', '/api/v2/receipt/%<receipt>s'],
    ['POST', '/api/v2/receipt/%<receipt>s/burn'],
    ['GET', '/api/v2/private/%<receipt>s'],
  ].freeze

  it 'lets a guest create, show and reveal a secret', :aggregate_failures do
    accounts_off do
      call_api('POST', '/api/v2/secret/conceal', body: payload)
      receipt, secret = created_pair
      expect(secret.owner_id.to_s).to eq('')
      expect(strategy_result).to have_attributes(auth_method: 'noauth', user: nil)

      ["/secret/#{secret.identifier}", "/secret/#{secret.identifier}/status", "/receipt/#{receipt.identifier}"].each do |path|
        call_api('GET', "/api/v2#{path}")
        expect(last_response.status).to eq(200), "#{path}: #{last_response.body}"
      end

      call_api('POST', "/api/v2/secret/#{secret.identifier}/reveal", body: { continue: true })
      expect(last_response.status).to eq(200), last_response.body
      expect(json_response.dig('record', 'secret_value')).to eq(plaintext)
    end
  end

  it 'lets a guest generate a secret and burn it', :aggregate_failures do
    accounts_off do
      call_api('POST', '/api/v2/secret/generate', body: { secret: { ttl: 3600 } })
      receipt, secret = created_pair
      expect(secret.owner_id.to_s).to eq('')

      call_api('POST', "/api/v2/receipt/#{receipt.identifier}/burn", body: { continue: true })
      expect(last_response.status).to eq(200), last_response.body
      call_api('GET', "/api/v2/secret/#{secret.identifier}")
      expect(last_response.status).to eq(404)
    end
  end

  it 'refuses a guest on the routes that require an account', :aggregate_failures do
    accounts_off do
      account_only.each do |method, path|
        call_api(method, path)
        expect_account_refusal("#{method} #{path}")
      end
    end
  end

  # One answer for every credential: a caller who asked to act as an account
  # never gets a guest's 200, and the answer tells nothing about the key.
  it 'refuses a presented credential on every route and changes no secret', :aggregate_failures do
    sign_in!
    @matrix_customer.regenerate_apitoken
    valid = basic(@matrix_customer.extid, @matrix_customer.apitoken)
    clear_cookies

    call_api('POST', '/api/v2/secret/conceal', body: payload, authorization: valid)
    receipt, secret = created_pair
    expect(secret.owner_id).to eq(@matrix_customer.objid)

    credentials = {
      'valid Basic' => valid,
      'invalid Basic' => basic(@matrix_customer.extid, 'wrong-key'),
      'unknown account' => basic('nobody@example.com', 'wrong-key'),
      'bearer' => 'Bearer v4.public.accounts-off',
    }
    accounts_off do
      before = secret_storage
      credentials.each do |kind, authorization|
        (account_only + guest_capable).each do |method, template|
          path = format(template, secret: secret.identifier, receipt: receipt.identifier)
          body = payload.merge(continue: true) if method == 'POST'
          call_api(method, path, body: body, authorization: authorization)
          expect_account_refusal("#{kind}: #{method} #{template}")
        end
      end
      expect(secret_storage).to eq(before)
    end
  end

  it 'treats a leftover session as a guest', :aggregate_failures do
    sign_in!
    csrf = fetch_csrf_token
    call_api('POST', '/api/v2/secret/conceal', body: payload, csrf: csrf)
    _receipt, owned = created_pair
    expect(owned.owner_id).to eq(@matrix_customer.objid)

    accounts_off do
      call_api('POST', '/api/v2/secret/conceal', body: payload, csrf: csrf)
      _receipt, secret = created_pair
      expect(secret.owner_id.to_s).to eq('')
      expect(strategy_result).to have_attributes(auth_method: 'noauth', user: nil)

      call_api('GET', "/api/v2/secret/#{owned.identifier}")
      expect(last_response.status).to eq(200), last_response.body
      expect(json_response.dig('details', 'is_owner')).to be(false)

      account_only.each do |method, path|
        call_api(method, path)
        expect_account_refusal("session: #{method} #{path}")
      end

      # With accounts on, a valid session outranks a rejected header. Here
      # the session identifies nobody, so the header is refused.
      call_api('GET', "/api/v2/secret/#{owned.identifier}", authorization: basic('nobody@example.com', 'wrong-key'))
      expect_account_refusal('session and rejected header')
    end

    # The session itself is untouched: it works again with accounts on.
    call_api('GET', "/api/v2/secret/#{owned.identifier}")
    expect(json_response.dig('details', 'is_owner')).to be(true)
  end

  it 'keeps the account strategies with accounts on', :aggregate_failures do
    build_stack(accounts: true)
    strategies = Onetime::Application::Registry.application_instances.fetch(V2::Application).router.auth_config[:auth_strategies]
    expect(strategies.transform_values(&:class)).to include(
      'noauth' => Onetime::Application::AuthStrategies::NoAuthStrategy,
      'sessionauth' => Onetime::Application::AuthStrategies::SessionAuthStrategy,
      'basicauth' => Onetime::Application::AuthStrategies::BasicAuthStrategy,
    )
  end

  # The defect in general form: one unregistered name makes Otto refuse the
  # whole chain, so a chain that admits guests must have all its names.
  it 'registers every strategy of every chain that admits guests', :aggregate_failures do
    build_stack(accounts: false)
    chains = Onetime::Application::Registry.application_instances.flat_map do |app_class, instance|
      router = instance.router
      next [] unless router.is_a?(Otto)

      registered = (router.auth_config || {}).fetch(:auth_strategies, {}).keys
      router.routes.values.flatten.map(&:route_definition).filter_map do |route|
        next unless route.auth_requirements.include?('noauth')

        ["#{app_class} #{route.verb} #{route.path}", route.auth_requirements - registered]
      end
    end

    expect(chains.map(&:first)).to include('V2::Application POST /secret/conceal')
    expect(chains.reject { |_route, missing| missing.empty? }).to eq([])
  end
end
