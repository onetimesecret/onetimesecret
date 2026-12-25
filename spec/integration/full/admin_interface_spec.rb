# spec/integration/full/admin_interface_spec.rb
#
# frozen_string_literal: true

require_relative '../integration_spec_helper'
require 'rack/test'
require 'rack/protection'

# Requires full authentication mode for admin/colonel functionality
RSpec.describe 'Admin Interface', type: :integration do
  include Rack::Test::Methods

  # skip_unless_mode :full

  using Familia::Refinements::TimeLiterals

  before(:all) do
    ENV['AUTHENTICATION_MODE'] = 'full'

    # Reset both registries to clear state from previous test runs
    Onetime::Application::Registry.reset!

    # Reload auth config to pick up AUTHENTICATION_MODE env var
    Onetime.auth_config.reload!

    # Boot application
    Onetime.boot! :test

    # Prepare registry
    Onetime::Application::Registry.prepare_application_registry
  end

  after(:all) do
    ENV.delete('AUTHENTICATION_MODE')
  end

  def app
    @app ||= Onetime::Application::Registry.generate_rack_url_map
  end

  let(:colonel_user) do
    Onetime::Customer.create!(
      email: "colonel@example.com",
      role: 'colonel',
      verified: 'true', verified_by: 'email'
    )
  end

  let(:regular_user) do
    Onetime::Customer.create!(
      email: "user@example.com",
      role: 'customer',
      verified: 'true', verified_by: 'email'
    )
  end

  # Helper to create a session for a user
  def create_session_for(user)
    # Otto's BaseSessionAuthStrategy looks for:
    # - session['authenticated'] == true
    # - session['external_id'] (matches Customer.find_by_extid)
    #
    # Keep a reference to the injected session hash so admin_csrf_token can
    # mint a masked CSRF token backed by this exact hash's :csrf key.
    @test_session = {
      'external_id' => user.extid,
      # Full mode refuses a signed-in session without the Rodauth account id its login records.
      'account_id' => 1,
      'authenticated' => true,
      # #4409: hand-seeded sessions need the surface marker the login hooks record.
      Onetime::Session::Surface::KEY => Onetime::Session::Surface::CANONICAL,
      'session_id' => SecureRandom.hex(16)
    }
    env 'rack.session', @test_session
  end

  # Mint a per-request masked CSRF token for the injected colonel session.
  #
  # The session-gated CSRF middleware requires a valid X-CSRF-Token on every
  # non-GET request under a cookie-authenticated session. AuthenticityToken.token
  # mutates @test_session to set the raw :csrf key (if absent) and returns a
  # fresh BREACH-masked token that validates against it. Because @test_session is
  # the same object injected into env['rack.session'], the validator sees the key.
  #
  # NOTE: do NOT use CsrfTestHelpers#ensure_csrf_token here — it GETs /auth and
  # establishes a fresh ANONYMOUS session whose :csrf would not match this
  # injected authed session.
  def admin_csrf_token
    Rack::Protection::AuthenticityToken.token(@test_session)
  end

  # Helper to create secrets through the API
  def create_secret_via_api(content: 'test secret', owner_id: nil)
    receipt, secret = Onetime::Receipt.spawn_pair(
      owner_id || regular_user.objid,
      7 * 86400, # 7 days
      content
    )
    { receipt: receipt, secret: secret }
  end

  # The server-side confirmation token DELETE /api/colonel/secrets/:secret_id now
  # requires (#4326). It is the RECEIPT shortid — deliberately NOT the secret
  # shortid, which is only :secret_id[0,8] and so derivable from the URL. Mirror
  # DeleteSecret#confirmation_token: prefer the secret's stored receipt_shortid,
  # fall back to the receipt object, so the header matches whichever the record
  # carries.
  #
  # Elevation, the colonel rate limiter and the admin session-lifetime bound are
  # all disabled in spec/config.test.yaml, so confirmation is the one server-side
  # guard this HTTP path exercises; the colonel unit specs cover the rest.
  def delete_secret_confirm_token(pair)
    token = pair[:secret].receipt_shortid.to_s.strip
    token.empty? ? pair[:receipt].shortid.to_s : token
  end

  # The console page and the admin API answer to one rule: the role, and
  # mailbox proof (has_system_role?). The page used to read the role alone.
  describe 'GET /colonel' do
    let(:unproven_colonel) do
      # Verified by an identity provider: the address is not mailbox proof.
      Onetime::Customer.create!(
        email: 'sso-colonel@example.com',
        role: 'colonel',
        verified: 'true', verified_by: 'sso'
      )
    end

    %w[/colonel /colonel/users].each do |path|
      it "serves #{path} to a colonel with mailbox proof" do
        create_session_for(colonel_user)
        get path, {}, 'HTTP_ACCEPT' => 'text/html'

        expect(last_response.status).to eq(200), last_response.body
        expect(last_response.body).to include('<html')
      end

      it "refuses #{path} to a colonel without mailbox proof, as the API does", :aggregate_failures do
        create_session_for(unproven_colonel)
        get '/api/colonel/info'
        expect(last_response.status).to eq(403)

        get path, {}, 'HTTP_ACCEPT' => 'text/html'
        expect(last_response.status).to eq(403)
        expect(last_response.body).not_to include('<html')
        expect(last_response.body).to include('bin/ots customers verify')
      end

      it "refuses #{path} to a customer", :aggregate_failures do
        create_session_for(regular_user)
        get path, {}, 'HTTP_ACCEPT' => 'text/html'

        expect(last_response.status).to eq(403)
        expect(last_response.body).not_to include('<html')
      end
    end
  end

  describe 'Authentication & Authorization' do
    context 'when not authenticated' do
      it 'returns 401 for colonel endpoints' do
        get '/api/colonel/info'
        expect(last_response.status).to eq(401)
      end

      it 'returns 401 for secret management' do
        get '/api/colonel/secrets'
        expect(last_response.status).to eq(401)
      end
    end

    context 'when authenticated as regular user' do
      before { create_session_for(regular_user) }

      it 'returns 403 forbidden for colonel endpoints' do
        get '/api/colonel/info'
        expect(last_response.status).to eq(403)
      end
    end

    context 'when authenticated as colonel' do
      before { create_session_for(colonel_user) }

      it 'allows access to colonel endpoints' do
        get '/api/colonel/info'
        expect(last_response.status).to eq(200)
      end

      it 'allows access to secret management' do
        get '/api/colonel/secrets'
        expect(last_response.status).to eq(200)
      end
    end
  end

  describe 'Secret Management' do
    before { create_session_for(colonel_user) }

    describe 'GET /api/colonel/secrets' do
      context 'with no secrets' do
        it 'returns empty list' do
          get '/api/colonel/secrets'
          expect(last_response.status).to eq(200)

          body = JSON.parse(last_response.body)
          expect(body['details']['secrets']).to be_an(Array)
          expect(body['details']['secrets']).to be_empty
        end
      end

      context 'with multiple secrets' do
        let!(:secrets) do
          10.times.map { create_secret_via_api(owner_id: regular_user.objid) }
        end

        it 'lists all secrets' do
          get '/api/colonel/secrets'
          expect(last_response.status).to eq(200)

          body = JSON.parse(last_response.body)
          expect(body['details']['secrets'].size).to eq(10)
        end

        it 'includes pagination info' do
          get '/api/colonel/secrets'
          body = JSON.parse(last_response.body)

          pagination = body['details']['pagination']
          expect(pagination['page']).to eq(1)
          expect(pagination['total_count']).to eq(10)
        end

        it 'supports pagination' do
          get '/api/colonel/secrets?page=1&per_page=5'
          body = JSON.parse(last_response.body)

          expect(body['details']['secrets'].size).to eq(5)
          expect(body['details']['pagination']['page']).to eq(1)
          expect(body['details']['pagination']['total_pages']).to eq(2)
        end
      end
    end

    describe 'GET /api/colonel/secrets/:secret_id' do
      let!(:secret_pair) { create_secret_via_api }

      it 'returns secret metadata' do
        get "/api/colonel/secrets/#{secret_pair[:secret].objid}"
        expect(last_response.status).to eq(200)

        body = JSON.parse(last_response.body)
        expect(body['record']['secret_id']).to eq(secret_pair[:secret].objid)
        expect(body['record']['state']).to eq('new')
      end

      it 'includes associated metadata' do
        get "/api/colonel/secrets/#{secret_pair[:secret].objid}"
        body = JSON.parse(last_response.body)

        expect(body['details']['metadata']).not_to be_nil
        expect(body['details']['metadata']['receipt_id']).to eq(secret_pair[:receipt].objid)
      end

      it 'includes owner information' do
        get "/api/colonel/secrets/#{secret_pair[:secret].objid}"
        body = JSON.parse(last_response.body)

        expect(body['details']['owner']).not_to be_nil
        expect(body['details']['owner']['user_id']).to eq(regular_user.objid)
      end

      it 'returns 404 for non-existent secret' do
        get '/api/colonel/secrets/nonexistent'
        expect(last_response.status).to eq(404)
      end
    end

    describe 'DELETE /api/colonel/secrets/:secret_id' do
      let!(:secret_pair) { create_secret_via_api }

      it 'deletes the secret' do
        header 'X-CSRF-Token', admin_csrf_token
        header 'X-OTS-Confirm', delete_secret_confirm_token(secret_pair)
        delete "/api/colonel/secrets/#{secret_pair[:secret].objid}"
        expect(last_response.status).to eq(200)

        body = JSON.parse(last_response.body)
        expect(body['record']['deleted']).to be true
      end

      it 'actually removes secret from database' do
        secret_id = secret_pair[:secret].objid

        header 'X-CSRF-Token', admin_csrf_token
        header 'X-OTS-Confirm', delete_secret_confirm_token(secret_pair)
        delete "/api/colonel/secrets/#{secret_id}"

        # Verify secret is gone
        reloaded = Onetime::Secret.load(secret_id)
        expect(reloaded).to be_nil
      end

      it 'deletes associated metadata (cascade)' do
        secret_id = secret_pair[:secret].objid
        receipt_id = secret_pair[:receipt].objid

        header 'X-CSRF-Token', admin_csrf_token
        header 'X-OTS-Confirm', delete_secret_confirm_token(secret_pair)
        delete "/api/colonel/secrets/#{secret_id}"

        # Verify metadata is also gone
        reloaded_metadata = Onetime::Receipt.load(receipt_id)
        expect(reloaded_metadata).to be_nil
      end

      it 'returns 404 for non-existent secret' do
        header 'X-CSRF-Token', admin_csrf_token
        delete '/api/colonel/secrets/nonexistent'
        expect(last_response.status).to eq(404)
      end
    end
  end

  describe 'User Management' do
    before { create_session_for(colonel_user) }

    describe 'GET /api/colonel/users' do
      let!(:users) do
        5.times.map do |i|
          Onetime::Customer.create!(
            email: "user#{i}@example.com",
            role: 'customer',
            verified: 'true', verified_by: 'email'
          )
        end
      end

      it 'lists all users' do
        get '/api/colonel/users'
        expect(last_response.status).to eq(200)

        body = JSON.parse(last_response.body)
        # Should have at least the 5 we created + colonel + regular_user
        expect(body['details']['users'].size).to be >= 5
      end

      it 'includes user stats' do
        get '/api/colonel/users'
        body = JSON.parse(last_response.body)

        user = body['details']['users'].first
        expect(user).to have_key('email')
        expect(user).to have_key('role')
        expect(user).to have_key('secrets_count')
      end

      it 'supports role filtering' do
        # Create an admin user
        Onetime::Customer.create!(
          email: "admin@example.com",
          role: 'admin',
          verified: 'true', verified_by: 'email'
        )

        get '/api/colonel/users?role=admin'
        body = JSON.parse(last_response.body)

        expect(body['details']['users'].all? { |u| u['role'] == 'admin' }).to be true
      end
    end

    describe 'GET /api/colonel/users/:user_id' do
      let!(:test_user) { regular_user }
      let!(:user_secrets) do
        3.times.map { create_secret_via_api(owner_id: test_user.objid) }
      end

      it 'returns user details' do
        get "/api/colonel/users/#{test_user.objid}"
        expect(last_response.status).to eq(200)

        body = JSON.parse(last_response.body)
        expect(body['record']['extid']).to eq(test_user.extid)
      end

      it 'includes user secrets' do
        get "/api/colonel/users/#{test_user.objid}"
        body = JSON.parse(last_response.body)

        expect(body['details']['secrets']['count']).to eq(3)
        expect(body['details']['secrets']['items'].size).to eq(3)
      end

      it 'includes user stats' do
        get "/api/colonel/users/#{test_user.objid}"
        body = JSON.parse(last_response.body)

        expect(body['details']['stats']).to have_key('secrets_created')
        expect(body['details']['stats']).to have_key('secrets_shared')
      end
    end

    describe 'POST /api/colonel/users/:user_id/plan' do
      let!(:test_user) { regular_user }

      before do
        # Stub plan validation - catalog may be empty in test environment
        allow(Billing::BillingService).to receive(:valid_plan_id?).and_return(true)
      end

      it 'updates user plan' do
        header 'X-CSRF-Token', admin_csrf_token
        post "/api/colonel/users/#{test_user.objid}/plan", planid: 'premium'
        expect(last_response.status).to eq(200)

        body = JSON.parse(last_response.body)
        expect(body['record']['new_planid']).to eq('premium')
      end

      it 'actually modifies the user record' do
        header 'X-CSRF-Token', admin_csrf_token
        post "/api/colonel/users/#{test_user.objid}/plan", planid: 'enterprise'

        reloaded_user = Onetime::Customer.load(test_user.objid)
        expect(reloaded_user.planid).to eq('enterprise')
      end

      it 'returns 404 for non-existent user' do
        header 'X-CSRF-Token', admin_csrf_token
        post '/api/colonel/users/nonexistent/plan', planid: 'premium'
        expect(last_response.status).to eq(404)
      end
    end
  end

  describe 'System Monitoring' do
    before { create_session_for(colonel_user) }

    describe 'GET /api/colonel/system/database' do
      it 'returns database metrics' do
        get '/api/colonel/system/database'
        expect(last_response.status).to eq(200)

        body = JSON.parse(last_response.body)
        expect(body['details']).to have_key('redis_info')
        expect(body['details']).to have_key('memory_stats')
      end

      it 'includes model counts' do
        get '/api/colonel/system/database'
        body = JSON.parse(last_response.body)

        expect(body['details']['model_counts']).to have_key('customers')
        expect(body['details']['model_counts']).to have_key('secrets')
      end
    end

    describe 'GET /api/colonel/system/redis' do
      it 'returns Redis metrics' do
        get '/api/colonel/system/redis'
        expect(last_response.status).to eq(200)

        body = JSON.parse(last_response.body)
        expect(body['details']).to have_key('redis_info')
      end
    end
  end

  describe 'Usage Export' do
    before { create_session_for(colonel_user) }

    describe 'GET /api/colonel/usage/export' do
      let!(:secrets) do
        # Create secrets over a date range
        Timecop.freeze(Time.now - 10.days) do
          2.times { create_secret_via_api }
        end

        Timecop.freeze(Time.now - 5.days) do
          3.times { create_secret_via_api }
        end

        Timecop.freeze(Time.now - 1.day) do
          1.times { create_secret_via_api }
        end
      end

      it 'exports usage data' do
        start_date = (Time.now - 30.days).to_i
        end_date = Time.now.to_i

        get "/api/colonel/usage/export?start_date=#{start_date}&end_date=#{end_date}"
        expect(last_response.status).to eq(200)

        body = JSON.parse(last_response.body)
        expect(body['details']).to have_key('usage_data')
      end

      it 'groups secrets by day' do
        start_date = (Time.now - 30.days).to_i
        end_date = Time.now.to_i

        get "/api/colonel/usage/export?start_date=#{start_date}&end_date=#{end_date}"
        body = JSON.parse(last_response.body)

        expect(body['details']).to have_key('secrets_by_day')
      end

      it 'calculates accurate totals' do
        start_date = (Time.now - 30.days).to_i
        end_date = Time.now.to_i

        get "/api/colonel/usage/export?start_date=#{start_date}&end_date=#{end_date}"
        body = JSON.parse(last_response.body)

        # Should match the number of secrets we created
        expect(body['details']['usage_data']['total_secrets']).to be >= 6
      end
    end
  end

  # ACCEPTANCE TESTS
  describe 'Acceptance Tests' do
    before do
      create_session_for(colonel_user)
      # Stub plan validation - catalog may be empty in test environment
      allow(Billing::BillingService).to receive(:valid_plan_id?).and_return(true)
    end

    it 'TEST 1: Create secret as user, view in admin panel' do
      # Create a secret as a regular user
      secret_pair = create_secret_via_api(
        content: 'acceptance test secret',
        owner_id: regular_user.objid
      )

      # View in admin panel
      get "/api/colonel/secrets/#{secret_pair[:secret].objid}"
      expect(last_response.status).to eq(200)

      body = JSON.parse(last_response.body)
      expect(body['record']['secret_id']).to eq(secret_pair[:secret].objid)
      expect(body['details']['owner']['user_id']).to eq(regular_user.objid)
    end

    it 'TEST 2: Delete secret, verify gone from database' do
      # Create a secret
      secret_pair = create_secret_via_api

      secret_id = secret_pair[:secret].objid
      receipt_id = secret_pair[:receipt].objid

      # Delete through admin panel
      header 'X-CSRF-Token', admin_csrf_token
      header 'X-OTS-Confirm', delete_secret_confirm_token(secret_pair)
      delete "/api/colonel/secrets/#{secret_id}"
      expect(last_response.status).to eq(200)

      # Verify actually gone from database
      expect(Onetime::Secret.load(secret_id)).to be_nil
      expect(Onetime::Receipt.load(receipt_id)).to be_nil
    end

    it 'TEST 3: Change user plan, verify in database' do
      test_user = Onetime::Customer.create!(
        email: 'plantest@example.com',
        role: 'customer',
        verified: 'true', verified_by: 'email'
      )

      # Change plan through admin panel
      header 'X-CSRF-Token', admin_csrf_token
      post "/api/colonel/users/#{test_user.objid}/plan", planid: 'premium'
      expect(last_response.status).to eq(200)

      # Verify actually changed in database
      reloaded = Onetime::Customer.load(test_user.objid)
      expect(reloaded.planid).to eq('premium')
    end

    it 'TEST 4: Export usage returns valid structure' do
      start_date = (Time.now - 7.days).to_i
      end_date = Time.now.to_i

      get "/api/colonel/usage/export?start_date=#{start_date}&end_date=#{end_date}"
      expect(last_response.status).to eq(200)

      body = JSON.parse(last_response.body)

      # Verify response structure
      expect(body['details']).to include('date_range', 'usage_data', 'secrets_by_day', 'users_by_day')
      expect(body['details']['date_range']).to include('start_date', 'end_date', 'days')
      expect(body['details']['usage_data']).to include(
        'total_secrets',
        'total_new_users',
        'secrets_by_state',
        'avg_secrets_per_day',
        'avg_users_per_day'
      )

      # Verify date range is respected
      expect(body['details']['date_range']['start_date']).to eq(start_date)
      expect(body['details']['date_range']['end_date']).to eq(end_date)
      expect(body['details']['date_range']['days']).to eq(7)
    end
  end
end
