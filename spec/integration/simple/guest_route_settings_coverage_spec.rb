# spec/integration/simple/guest_route_settings_coverage_spec.rb
#
# frozen_string_literal: true

# The guest route settings (site.interface.api.guest_routes) apply to every
# V2 and V3 route that serves a guest, through the full Rack stack.
#
# A guest is a request to which the route gives no account. The V2 routes
# here outside /api/v2/guest/ read an API key, and the V3 status routes read
# a session only: no API key and no bearer token. With the global toggle off,
# or with the toggle of its operation off, the guest gets 403 with the code
# of the toggle. The route changes no record and puts no record data in the
# answer. A caller with an account is not a guest and is not affected.
#
# Operation of the routes in this file:
#   GET  /secret/:identifier/status, POST /secret/status   show
#   PATCH /receipt/:identifier (and /private/:identifier)  receipt
#   GET  /secret/:identifier with continue=true            show and reveal
#   POST /secret/:identifier/reveal without continue       reveal and show
#
# The other guest routes are covered in spec/api/v3/guest_route_gating_spec.rb
# and receipt_burn_response_spec.rb.

require_relative '../integration_spec_helper'

RSpec.describe 'V2 and V3 guest routes follow the guest route settings', type: :integration do
  include_context 'auth_rack_test'

  let(:app) do
    @guest_route_settings_app ||= begin
      Onetime::Application::Registry.reset!
      Onetime::Application::Registry.prepare_application_registry
      Onetime::Application::Registry.generate_rack_url_map
    end
  end

  let(:password) { 'Guest-Settings1234!' }

  before(:all) do
    Onetime.boot! :test
  end

  before do
    clear_cookies
    %w[Authorization O-Organization-ID].each { |name| header name, nil }
    @guest_policy = Marshal.load(Marshal.dump(OT.conf.get('site.interface.api.guest_routes')))
  end

  after do
    OT.conf.get('site.interface.api.guest_routes').replace(@guest_policy)
  end

  # Every toggle on, then the overrides. The test config can differ from
  # the defaults, so each example states the whole policy it needs.
  def guest_routes(overrides)
    all_on = %w[enabled conceal generate reveal burn show receipt].to_h { |name| [name, true] }
    OT.conf.get('site.interface.api.guest_routes').replace(all_on.merge(overrides))
  end

  def json_request_env
    { 'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'application/json' }
  end

  def json_get(path, params = {})
    get path, params, { 'HTTP_ACCEPT' => 'application/json' }
  end

  # An /api/ request with no authenticated session needs no CSRF token.
  def json_post(path, payload = {})
    post path, JSON.generate(payload), json_request_env
  end

  def json_patch(path, payload = {})
    patch path, JSON.generate(payload), json_request_env
  end

  # A live pair written through the model, so that the seed does not use the
  # routes under test.
  #
  # @return [Array(Onetime::Receipt, Onetime::Secret)]
  def live_pair(value = 'guest route settings', owner_id: nil)
    Onetime::Receipt.spawn_pair(owner_id, 3600, value)
  end

  def api_customer
    Onetime::Customer.new(email: "guest-settings-#{SecureRandom.hex(6)}@example.com").tap do |account|
      account.update_passphrase(password)
      account.verified = 'true'
      account.apitoken = SecureRandom.hex(20)
      account.save
    end
  end

  def expect_refusal(code)
    expect(last_response.status).to eq(403), last_response.body
    expect(json_response['code']).to eq(code)
    expect(json_response).not_to include('record', 'records')
  end

  def expect_untouched(receipt, secret)
    expect(Onetime::Secret.load(secret.identifier)&.viewable?).to be true
    expect(Onetime::Receipt.load(receipt.identifier).state).to eq('new')
  end

  describe 'the secret status routes use the show toggle' do
    status_routes = {
      'GET /api/v2/secret/:identifier/status' => [:get, '/api/v2/secret/%s/status'],
      'POST /api/v2/secret/status' => [:post, '/api/v2/secret/status'],
      'GET /api/v3/secret/:identifier/status' => [:get, '/api/v3/secret/%s/status'],
      'POST /api/v3/secret/status' => [:post, '/api/v3/secret/status'],
    }

    def read_status(verb, path, identifier)
      if verb == :get
        json_get format(path, identifier)
      else
        json_post path, { identifiers: identifier }
      end
    end

    status_routes.each do |label, (verb, path)|
      describe label do
        it 'refuses a guest while guest routes are off' do
          guest_routes('enabled' => false)
          _receipt, secret = live_pair

          read_status(verb, path, secret.identifier)

          expect_refusal('GUEST_ROUTES_DISABLED')
          expect(last_response.body).not_to include(secret.identifier)
        end

        it 'refuses a guest while the show toggle is off, for a live and for an unknown secret' do
          guest_routes('show' => false)
          _receipt, secret = live_pair

          read_status(verb, path, secret.identifier)
          expect_refusal('GUEST_SHOW_DISABLED')
          expect(last_response.body).not_to include(secret.identifier)

          read_status(verb, path, "unknown#{SecureRandom.hex(20)}")
          expect_refusal('GUEST_SHOW_DISABLED')
        end

        it 'answers a guest while the show toggle is on' do
          guest_routes('reveal' => false, 'receipt' => false)
          _receipt, secret = live_pair

          read_status(verb, path, secret.identifier)

          expect(last_response.status).to eq(200), last_response.body
          record = json_response['record'] || json_response.fetch('records').first
          expect(record['identifier']).to eq(secret.identifier)
          expect(record['state']).to eq('new')
        end
      end
    end

    it 'answers a caller with an API key on the V2 routes while guest routes are off' do
      guest_routes('enabled' => false)
      customer         = api_customer
      _receipt, secret = live_pair
      basic_authorize customer.email, customer.apitoken

      json_get "/api/v2/secret/#{secret.identifier}/status"
      expect(last_response.status).to eq(200), last_response.body
      expect(json_response.dig('record', 'state')).to eq('new')

      json_post '/api/v2/secret/status', { identifiers: secret.identifier }
      expect(last_response.status).to eq(200), last_response.body
      expect(json_response['count']).to eq(1)
    end

    it 'answers a signed-in caller on the V3 route while guest routes are off' do
      guest_routes('enabled' => false)
      customer         = api_customer
      _receipt, secret = live_pair
      post_json '/auth/login', { login: customer.email, password: password }
      expect(last_response.status).to eq(200), last_response.body

      json_get "/api/v3/secret/#{secret.identifier}/status"
      expect(last_response.status).to eq(200), last_response.body
      expect(json_response.dig('record', 'state')).to eq('new')

      post_json '/api/v3/secret/status', { identifiers: secret.identifier }
      expect(last_response.status).to eq(200), last_response.body
      expect(json_response['count']).to eq(1)
    end

    # The V3 status routes read a session only, so a request with an API key
    # or with a bearer token is a guest there. The V2 status routes read the
    # key.
    it 'refuses an API key on the V3 routes while guest routes are off' do
      guest_routes('enabled' => false)
      customer         = api_customer
      _receipt, secret = live_pair
      basic_authorize customer.email, customer.apitoken

      json_get "/api/v3/secret/#{secret.identifier}/status"
      expect_refusal('GUEST_ROUTES_DISABLED')

      json_post '/api/v3/secret/status', { identifiers: secret.identifier }
      expect_refusal('GUEST_ROUTES_DISABLED')
    end

    it 'refuses a bearer token on the V3 routes while the show toggle is off, and the secret route answers it' do
      allow(Onetime.auth_config).to receive(:paseto_enabled?).and_return(true)
      customer         = api_customer
      _receipt, secret = live_pair
      basic_authorize customer.email, customer.apitoken
      json_post '/api/v3/token'
      expect(last_response.status).to eq(200), last_response.body
      header 'Authorization', "Bearer #{json_response.dig('record', 'token')}"
      guest_routes('show' => false)

      json_get "/api/v3/secret/#{secret.identifier}/status"
      expect_refusal('GUEST_SHOW_DISABLED')

      json_post '/api/v3/secret/status', { identifiers: secret.identifier }
      expect_refusal('GUEST_SHOW_DISABLED')

      json_get "/api/v3/secret/#{secret.identifier}"
      expect(last_response.status).to eq(200), last_response.body
      expect(json_response.dig('record', 'state')).to eq('new')
    end
  end

  # A guest is never the owner of a receipt, so the update is refused with
  # the settings on too. The toggle decides which refusal the guest gets:
  # with it off, the answer is the same for a receipt that exists and for
  # one that does not.
  describe 'the receipt update route uses the receipt toggle' do
    %w[/api/v2/receipt/%s /api/v2/private/%s].each do |path|
      describe "PATCH #{path.sub('%s', ':identifier')}" do
        it 'refuses a guest while guest routes are off' do
          guest_routes('enabled' => false)
          receipt, = live_pair

          json_patch format(path, receipt.identifier), { memo: 'from a guest' }

          expect_refusal('GUEST_ROUTES_DISABLED')
          expect(Onetime::Receipt.load(receipt.identifier).memo.to_s).to eq('')
        end

        it 'refuses a guest while the receipt toggle is off, for a receipt that exists and for one that does not' do
          guest_routes('receipt' => false)
          receipt, = live_pair

          json_patch format(path, receipt.identifier), { memo: 'from a guest' }
          expect_refusal('GUEST_RECEIPT_DISABLED')
          expect(Onetime::Receipt.load(receipt.identifier).memo.to_s).to eq('')

          json_patch format(path, "unknown#{SecureRandom.hex(20)}"), { memo: 'from a guest' }
          expect_refusal('GUEST_RECEIPT_DISABLED')
        end

        it 'does not update for a guest while the receipt toggle is on' do
          guest_routes({})
          receipt, = live_pair

          json_patch format(path, receipt.identifier), { memo: 'from a guest' }

          expect(last_response.status).to eq(401), last_response.body
          expect(Onetime::Receipt.load(receipt.identifier).memo.to_s).to eq('')
        end
      end
    end

    it 'updates for the owner with an API key while guest routes are off' do
      guest_routes('enabled' => false)
      customer = api_customer
      receipt, = live_pair(owner_id: customer.objid)
      basic_authorize customer.email, customer.apitoken

      json_patch "/api/v2/receipt/#{receipt.identifier}", { memo: 'from the owner' }

      expect(last_response.status).to eq(200), last_response.body
      expect(Onetime::Receipt.load(receipt.identifier).memo).to eq('from the owner')
    end
  end

  # GET /secret/:identifier with continue=true reveals and consumes the
  # secret, as the reveal route does, so a guest needs both toggles for it.
  describe 'the secret view with continue=true uses the reveal toggle' do
    %w[/api/v2/secret/%s /api/v2/guest/secret/%s /api/v3/guest/secret/%s].each do |path|
      describe "GET #{path.sub('%s', ':identifier')}" do
        it 'reveals nothing to a guest while the reveal toggle is off' do
          guest_routes('reveal' => false)
          receipt, secret = live_pair('kept from a guest')

          json_get format(path, secret.identifier), { continue: 'true' }

          expect_refusal('GUEST_REVEAL_DISABLED')
          expect(last_response.body).not_to include('kept from a guest')
          expect_untouched(receipt, secret)
        end

        it 'shows the secret without its value while the reveal toggle is off' do
          guest_routes('reveal' => false)
          receipt, secret = live_pair('kept from a guest')

          json_get format(path, secret.identifier)

          expect(last_response.status).to eq(200), last_response.body
          expect(json_response.dig('record', 'identifier')).to eq(secret.identifier)
          expect(last_response.body).not_to include('kept from a guest')
          expect_untouched(receipt, secret)
        end

        it 'refuses with the show code while the two toggles are off' do
          guest_routes('show' => false, 'reveal' => false)
          receipt, secret = live_pair('kept from a guest')

          json_get format(path, secret.identifier), { continue: 'true' }

          expect_refusal('GUEST_SHOW_DISABLED')
          expect_untouched(receipt, secret)
        end

        it 'reveals to a guest while the two toggles are on' do
          guest_routes('receipt' => false, 'burn' => false)
          _receipt, secret = live_pair('for a guest')

          json_get format(path, secret.identifier), { continue: 'true' }

          expect(last_response.status).to eq(200), last_response.body
          expect(json_response.dig('record', 'secret_value')).to eq('for a guest')
          expect(Onetime::Secret.load(secret.identifier)).to be_nil
        end
      end
    end
  end

  # POST /secret/:identifier/reveal without continue reveals nothing: it
  # answers with the secret view, so a guest needs the show toggle for it.
  describe 'the reveal route without continue uses the show toggle' do
    %w[/api/v2/secret/%s/reveal /api/v2/guest/secret/%s/reveal /api/v3/guest/secret/%s/reveal].each do |path|
      describe "POST #{path.sub('%s', ':identifier')}" do
        it 'shows nothing to a guest while the show toggle is off' do
          guest_routes('show' => false)
          receipt, secret = live_pair

          json_post format(path, secret.identifier), {}

          expect_refusal('GUEST_SHOW_DISABLED')
          expect(last_response.body).not_to include(secret.identifier)
          expect_untouched(receipt, secret)
        end

        it 'refuses with the reveal code while the two toggles are off' do
          guest_routes('show' => false, 'reveal' => false)
          receipt, secret = live_pair

          json_post format(path, secret.identifier), {}

          expect_refusal('GUEST_REVEAL_DISABLED')
          expect_untouched(receipt, secret)
        end

        it 'reveals to a guest with continue while the show toggle is off' do
          guest_routes('show' => false)
          _receipt, secret = live_pair('for a guest')

          json_post format(path, secret.identifier), { continue: true }

          expect(last_response.status).to eq(200), last_response.body
          expect(json_response.dig('record', 'secret_value')).to eq('for a guest')
          expect(Onetime::Secret.load(secret.identifier)).to be_nil
        end

        it 'shows the secret without its value while the two toggles are on' do
          guest_routes('receipt' => false, 'burn' => false)
          receipt, secret = live_pair('kept from a guest')

          json_post format(path, secret.identifier), {}

          expect(last_response.status).to eq(200), last_response.body
          expect(json_response.dig('record', 'identifier')).to eq(secret.identifier)
          expect(last_response.body).not_to include('kept from a guest')
          expect_untouched(receipt, secret)
        end
      end
    end
  end

  # The second toggle of these two request forms applies to a guest only. A
  # caller with an account gets the answers that it got before.
  describe 'a caller with an account on the request forms that need two toggles' do
    it 'reveals with continue=true for an API key while the reveal toggle is off' do
      guest_routes('reveal' => false)
      customer         = api_customer
      _receipt, secret = live_pair('for an account')
      basic_authorize customer.email, customer.apitoken

      json_get "/api/v2/secret/#{secret.identifier}", { continue: 'true' }

      expect(last_response.status).to eq(200), last_response.body
      expect(json_response.dig('record', 'secret_value')).to eq('for an account')
    end

    it 'shows the secret view on the reveal route for an API key while the show toggle is off' do
      guest_routes('show' => false)
      customer        = api_customer
      receipt, secret = live_pair('kept for later')
      basic_authorize customer.email, customer.apitoken

      json_post "/api/v2/secret/#{secret.identifier}/reveal", {}

      expect(last_response.status).to eq(200), last_response.body
      expect(json_response.dig('record', 'identifier')).to eq(secret.identifier)
      expect(last_response.body).not_to include('kept for later')
      expect_untouched(receipt, secret)
    end

    it 'answers a signed-in caller on the V3 routes while the two toggles are off' do
      guest_routes('show' => false, 'reveal' => false)
      customer        = api_customer
      receipt, secret = live_pair('for a session')
      post_json '/auth/login', { login: customer.email, password: password }
      expect(last_response.status).to eq(200), last_response.body

      post_json "/api/v3/secret/#{secret.identifier}/reveal", {}
      expect(last_response.status).to eq(200), last_response.body
      expect(last_response.body).not_to include('for a session')
      expect_untouched(receipt, secret)

      json_get "/api/v3/secret/#{secret.identifier}", { continue: 'true' }
      expect(last_response.status).to eq(200), last_response.body
      expect(json_response.dig('record', 'secret_value')).to eq('for a session')
    end
  end

  # The gate is the first check of a burn and of a reveal. A refused guest
  # gets one answer and learns nothing about the secret from it: not that it
  # is live, not that it has a passphrase, not that the receipt exists.
  describe 'a refused burn or reveal gives one answer' do
    def locked_pair
      Onetime::Receipt.spawn_pair(nil, 3600, 'behind a passphrase', passphrase: 'right-passphrase')
    end

    %w[/api/v2/receipt/%s/burn /api/v2/guest/receipt/%s/burn /api/v3/guest/receipt/%s/burn].each do |path|
      it "POST #{path.sub('%s', ':identifier')} while the burn toggle is off" do
        guest_routes('burn' => false)
        receipt, secret = locked_pair
        requests        = [
          [receipt.identifier, { continue: true, passphrase: 'wrong-passphrase' }],
          [receipt.identifier, { continue: true }],
          [receipt.identifier, {}],
          ["unknown#{SecureRandom.hex(20)}", { continue: true }],
        ]

        requests.each do |identifier, payload|
          json_post format(path, identifier), payload
          expect_refusal('GUEST_BURN_DISABLED')
        end
        expect_untouched(receipt, secret)
      end
    end

    %w[/api/v2/secret/%s/reveal /api/v2/guest/secret/%s/reveal /api/v3/guest/secret/%s/reveal].each do |path|
      it "POST #{path.sub('%s', ':identifier')} while the reveal toggle is off" do
        guest_routes('reveal' => false)
        receipt, secret = locked_pair
        requests        = [
          [secret.identifier, { continue: true, passphrase: 'wrong-passphrase' }],
          [secret.identifier, { continue: true }],
          [secret.identifier, {}],
          ["unknown#{SecureRandom.hex(20)}", { continue: true }],
        ]

        requests.each do |identifier, payload|
          json_post format(path, identifier), payload
          expect_refusal('GUEST_REVEAL_DISABLED')
        end
        expect_untouched(receipt, secret)
      end
    end
  end
end
