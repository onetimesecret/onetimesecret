# spec/support/shared_examples/accounts_off_sessions_examples.rb
#
# frozen_string_literal: true

# A session signed in before the install set AUTH_ENABLED=false, for each auth
# mode, on the surfaces other than API v2 (api_v2_accounts_off_examples.rb).
#
# The host group includes 'auth_rack_test' and CustomerSessionFailureMatrix
# and defines `sign_in!`, which leaves a signed-in session in the cookie jar
# and its customer in @matrix_customer.
#
# Strategies are registered when an application is built, so there are two
# stacks. The one with accounts on is the control: every example first shows
# that the same cookie works there.
RSpec.shared_examples 'sessions with accounts off' do
  let(:stacks) { { on: build_stack(accounts: true), off: build_stack(accounts: false) } }
  let(:current) { { stack: :on } }
  let(:app) { ->(env) { stacks.fetch(current[:stack]).call(env) } }
  let(:payload) { { secret: { secret: 'accounts off fixture', ttl: 3600 } } }

  # Both admin gates open to this client, so that `network=admin` routes reach
  # their authentication too.
  let(:admin_gates) { { 'allowed_hosts' => ['example.org'], 'allowed_cidrs' => ['127.0.0.0/8'] } }

  around do |example|
    site         = OT.conf.get('site')
    admin        = OT.conf.get('site.admin', nil)
    api          = OT.conf.get('site.interface.api')
    guest_routes = OT.conf.get('site.interface.api.guest_routes', nil)
    begin
      open                = %w[enabled conceal generate reveal burn show receipt].to_h { |key| [key, true] }
      api['guest_routes'] = (guest_routes || {}).merge(open)
      site['admin']       = (admin || {}).merge(admin_gates)
      example.run
    ensure
      api['guest_routes'] = guest_routes
      site['admin']       = admin
    end
  end

  before do
    clear_cookies
    %w[Authorization Content-Type Accept X-CSRF-Token Origin].each { |name| header name, nil }
    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email).and_return(true)
    stacks
    sign_in!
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

  # The setting is also read per request, so it changes with the stack.
  def accounts_off(&)
    current[:stack] = :off
    with_accounts(false, &)
  ensure
    current[:stack] = :on
  end

  def call_api(method, path, body: nil, csrf: nil, confirm: nil)
    env                       = { 'HTTP_ACCEPT' => 'application/json' }
    env['HTTP_X_CSRF_TOKEN']  = csrf if csrf
    env['HTTP_X_OTS_CONFIRM'] = confirm if confirm
    env['CONTENT_TYPE']       = 'application/json' if body
    custom_request(method, path, body ? JSON.generate(body) : {}, env)
    last_response
  end

  def promote_to_colonel!
    @matrix_customer.role        = 'colonel'
    @matrix_customer.verified    = 'true'
    @matrix_customer.verified_by = 'email' # system roles need mailbox proof (#4735)
    @matrix_customer.save
  end

  def new_customer
    customer          = Onetime::Customer.new(email: "accounts-off-#{SecureRandom.hex(8)}@example.com")
    customer.verified = 'true'
    customer.save
    customer
  end

  def created_secret
    expect(last_response.status).to eq(200), last_response.body
    Onetime::Secret.load(json_response.dig('record', 'secret', 'identifier'))
  end

  # Every route the application declares, with a placeholder for each
  # parameter. A signed-out request is refused before the route's logic runs.
  def colonel_routes
    router = Onetime::Application::Registry.application_instances.fetch(ColonelAPI::Application).router
    router.routes.values.flatten.map(&:route_definition).uniq { |route| [route.verb, route.path] }
  end

  describe 'an administrator session' do
    before { promote_to_colonel! }

    it 'is refused on every admin route', :aggregate_failures do
      %w[info system/proxy-headers].each do |path|
        call_api('GET', "/api/colonel/#{path}")
        expect(last_response.status).to eq(200), "#{path}: #{last_response.body}"
      end
      csrf = fetch_csrf_token

      routes = colonel_routes
      expect(routes.map(&:path)).to include('/info', '/users', '/elevation', '/reauthenticate')

      answers = accounts_off do
        routes.to_h do |route|
          path = "/api/colonel#{route.path.gsub(/:[a-z_]+/, 'none')}"
          body = {} unless route.verb.to_s == 'GET'
          call_api(route.verb.to_s, path, body: body, csrf: csrf)
          ["#{route.verb} #{route.path}", last_response.status]
        end
      end
      expect(answers.reject { |_route, status| status == 401 }).to eq({})
    end

    it 'cannot change an account', :aggregate_failures do
      target = new_customer
      csrf   = fetch_csrf_token
      path   = "/api/colonel/users/#{target.extid}/suspend"

      accounts_off do
        call_api('POST', path, body: { reason: 'spec' }, csrf: csrf, confirm: target.email)
        expect(last_response.status).to eq(401), last_response.body
        expect(json_response['code']).to eq('not_authenticated')
        expect(Onetime::Customer.load(target.objid)).not_to be_suspended
      end

      # The same request with accounts on: it was the setting that refused it.
      call_api('POST', path, body: { reason: 'spec' }, csrf: csrf, confirm: target.email)
      expect(last_response.status).to eq(200), last_response.body
      expect(Onetime::Customer.load(target.objid)).to be_suspended
    end

    it 'cannot be renewed or elevated with the password', :aggregate_failures do
      csrf = fetch_csrf_token
      accounts_off do
        call_api('POST', '/api/colonel/elevation', body: { factor: 'password', password: matrix_password }, csrf: csrf)
        expect(last_response.status).to eq(401), last_response.body
        call_api('POST', '/api/colonel/reauthenticate', body: { password: matrix_password }, csrf: csrf)
        expect(last_response.status).to eq(401), last_response.body
      end
    end
  end

  it 'is a visitor, not a read-only session, if it was impersonating a customer', :aggregate_failures do
    promote_to_colonel!
    target = new_customer
    csrf   = fetch_csrf_token
    call_api(
      'POST', "/api/colonel/users/#{target.extid}/impersonate",
      body: { reason: 'spec' }, csrf: csrf, confirm: target.email
    )
    expect(last_response.status).to eq(200), last_response.body

    # With accounts on, the overlay refuses the write.
    call_api('POST', '/api/v3/guest/secret/conceal', body: payload, csrf: csrf)
    expect(last_response.status).to eq(403), last_response.body
    expect(json_response['error_code']).to eq('impersonation_read_only')

    accounts_off do
      call_api('POST', '/api/v3/guest/secret/conceal', body: payload, csrf: csrf)
      expect(created_secret.owner_id.to_s).to eq('')
    end

    # The marker was kept with the rest of the session.
    call_api('POST', '/api/v3/guest/secret/conceal', body: payload, csrf: csrf)
    expect(last_response.status).to eq(403), last_response.body
  end

  it 'creates and reads V3 secrets as a guest', :aggregate_failures do
    csrf = fetch_csrf_token
    call_api('POST', '/api/v3/guest/secret/conceal', body: payload, csrf: csrf)
    owned = created_secret
    expect(owned.owner_id).to eq(@matrix_customer.objid)
    call_api('GET', "/api/v3/guest/secret/#{owned.identifier}")
    expect(json_response.dig('details', 'is_owner')).to be(true)

    accounts_off do
      %w[conceal generate].each do |action|
        call_api('POST', "/api/v3/guest/secret/#{action}", body: payload, csrf: csrf)
        expect(created_secret.owner_id.to_s).to eq(''), action
        expect(last_request.env.fetch('otto.strategy_result')).to have_attributes(auth_method: 'noauth', user: nil)
      end

      call_api('GET', "/api/v3/guest/secret/#{owned.identifier}")
      expect(last_response.status).to eq(200), last_response.body
      expect(json_response.dig('details', 'is_owner')).to be(false)
    end
  end

  it 'is signed out in the web UI', :aggregate_failures do
    %i[bootstrap hydrated_html].each do |surface|
      expect(request_surface(surface, request_id: "on-#{surface}")).to include(
        status: 200, verdict: :authenticated, auth_status: 'authenticated', identity_exposed: true,
      )
      accounts_off do
        expect(request_surface(surface, request_id: "off-#{surface}")).to include(
          status: 200, verdict: :anonymous, auth_status: 'anonymous', authenticated: false,
          customer_exposed: false, identity_exposed: false,
        )
      end
    end
  end

  # The setting is not a sign-out. Nothing in the session changes, so it works
  # again, within its normal lifetime, when accounts are turned back on.
  it 'keeps the session for when accounts are on again', :aggregate_failures do
    identity = %w[authenticated authenticated_at external_id account_id active_session_id_hmac]
    before   = session_blob.slice(*identity)

    accounts_off do
      request_surface(:bootstrap, request_id: 'off')
      call_api('GET', '/api/account/')
      expect(last_response.status).to eq(401)
    end

    expect(session_blob.slice(*identity)).to eq(before)
    call_api('GET', '/api/account/')
    expect(last_response.status).to eq(200), last_response.body
  end
end
