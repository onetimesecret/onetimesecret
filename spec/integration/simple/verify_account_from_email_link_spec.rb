# spec/integration/simple/verify_account_from_email_link_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration — verifying a simple-mode account from the emailed
#            link, as a visitor with no customer (#4831)
# =============================================================================
#
# Simple-mode signup leaves the account unverified and emails a verification
# secret (Logic::Base#send_verification_email). Revealing that secret verifies
# the account. The visitor who opens the link usually has no customer at all:
# on auth=noauth routes the strategy resolves an anonymous caller to nil
# (#2733/#3516). #4831 was V2 RevealSecret refusing exactly that caller with a
# 422 ("Cannot verify when logged in").
#
# Three logic classes can reveal a verification secret, behind five anonymous
# routes. The browser E2E (e2e/auth/simple-mode-email-verification.spec.ts)
# drives only the SPA's route; this file drives each logic class through the
# real router, strategy and session middleware:
#
#   POST /api/v3/guest/secret/:id/reveal    V2 RevealSecret (the SPA's route)
#   POST /api/v2/secret/:id/reveal          V2 RevealSecret, basicauth,noauth
#   GET  /api/v3/guest/secret/:id?continue  V2 ShowSecret#verify_owner
#   GET  /api/v2/secret/:id?continue        V2 ShowSecret, basicauth,noauth
#   POST /api/v1/secret/:key                V1 ShowSecret
#
# The two RevealSecret examples fail against the code before #4832.
#
# This file MUST live in spec/integration/simple/: only simple-mode signup
# emails a verification secret. The suite config has autoverify: false
# (spec/config.test.yaml), which these examples require.
#
# RUN:
#   tests/lanes/run simple --only spec/integration/simple/verify_account_from_email_link_spec.rb
#
# =============================================================================

require_relative '../integration_spec_helper'
require 'auth/operations/customers/change_email'

RSpec.describe 'Verify a simple-mode account from the emailed link without a customer (#4831)', type: :integration do
  include Rack::Test::Methods

  def app
    # Memoize: repeated generate_rack_url_map calls corrupt middleware state.
    @app ||= begin
      Onetime::Application::Registry.reset!
      Onetime::Application::Registry.prepare_application_registry
      Onetime::Application::Registry.generate_rack_url_map
    end
  end

  before(:all) do
    require 'onetime'
    require 'onetime/config'
    Onetime.boot! :test
    require 'onetime/application/registry'

    app
  end

  before do
    skip 'requires simple auth mode' if Onetime.auth_config.full_enabled?

    autoverify = OT.conf.get('site.authentication.autoverify')
    raise "Test precondition broken: autoverify must be false in spec/config.test.yaml, got #{autoverify.inspect}" if autoverify.to_s == 'true'

    # send_verification_email hands the email to the publisher; stub that
    # seam so no SMTP is attempted. The secret it would carry is still
    # created and bound to the customer as reset_secret.
    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email).and_return(true)

    @created_emails = []
  end

  after do
    Array(@created_emails).each do |email|
      Onetime::Customer.find_by_email(email)&.destroy!
    rescue StandardError => ex
      warn "[verify-from-link spec] customer cleanup failed: #{ex.message}"
    end
  end

  # A fresh anonymous session, as the SPA has after loading the link: a session
  # cookie and a CSRF token, no customer. Returns the token.
  def anonymous_visit
    clear_cookies
    header 'Content-Type', nil
    header 'Accept', 'application/json'
    get '/'
    token = last_response.headers['X-CSRF-Token']
    raise "CSRF setup failed: GET / returned #{last_response.status} with no X-CSRF-Token header" if token.to_s.empty?

    token
  end

  # Signs up through the simple-mode Core route and returns the customer with
  # the verification secret the welcome email would carry.
  def sign_up
    email = "verify-link-#{SecureRandom.hex(8)}@integration-test.example.com"
    @created_emails << email

    token = anonymous_visit
    header 'Content-Type', 'application/json'
    header 'X-CSRF-Token', token
    post '/auth/create-account',
      JSON.generate(login: email, password: 'integration-test-pw', skill: '', shrimp: token)
    expect(last_response.status).to eq(200), "signup failed: #{last_response.status} #{last_response.body}"

    cust      = Onetime::Customer.find_by_email(email)
    expect(cust.verified?).to be(false)
    secret_id = cust.reset_secret.value
    expect(secret_id).not_to be_nil, 'signup must bind a verification secret'
    [cust, secret_id]
  end

  def json_post(path, token, body = {})
    header 'Content-Type', 'application/json'
    header 'X-CSRF-Token', token
    post path, JSON.generate(body)
  end

  # The link records the address it was emailed to, so the federation claim
  # its reveal runs can tell whether it proves the account's current address
  # (Secret#delivered_to?, #4754 review, round 3).
  it 'records the address the welcome link was emailed to' do
    cust, secret_id = sign_up
    link            = Onetime::Secret.load(secret_id)

    expect(link.delivered_to?(cust.email)).to be(true)
    expect(link.delivered_to?("other-#{cust.email}")).to be(false)
  end

  {
    'POST /api/v3/guest/secret/:id/reveal' => ->(id, token) {
      json_post("/api/v3/guest/secret/#{id}/reveal", token, continue: true)
    },
    'POST /api/v2/secret/:id/reveal' => ->(id, token) {
      json_post("/api/v2/secret/#{id}/reveal", token, continue: true)
    },
    'GET /api/v3/guest/secret/:id?continue=true' => ->(id, _token) {
      get "/api/v3/guest/secret/#{id}", continue: 'true'
    },
    'GET /api/v2/secret/:id?continue=true' => ->(id, _token) {
      get "/api/v2/secret/#{id}", continue: 'true'
    },
    'POST /api/v1/secret/:key' => ->(id, token) {
      header 'Content-Type', 'application/x-www-form-urlencoded'
      header 'X-CSRF-Token', token
      post "/api/v1/secret/#{id}"
    },
  }.each do |route, reveal|
    it "verifies the account through #{route}" do
      cust, secret_id = sign_up

      # The owner would get a reveal notice for an ordinary secret; the
      # verification link is the owner's own and sends none. Nor is it on
      # the expiration timeline: no warning that it is about to expire.
      cust.notify_on_reveal = 'true'
      cust.save
      receipt_id = Onetime::Secret.load(secret_id).receipt_identifier
      # Guard the two negative checks below: a missing receipt would pass
      # them without the link ever having one.
      expect(receipt_id.to_s).not_to be_empty
      expect(Onetime::Receipt.load(receipt_id)).not_to be_nil
      expect(Onetime::Receipt.expiration_timeline.score(receipt_id)).to be_nil
      enqueued = []
      allow(Onetime::Jobs::Publisher).to receive(:enqueue_email) do |template, *|
        enqueued << template
        true
      end

      token = anonymous_visit
      instance_exec(secret_id, token, &reveal)
      expect(enqueued).not_to include(:secret_revealed)

      expect(last_response.status).to eq(200), "#{route}: #{last_response.status} #{last_response.body}"
      expect(last_response.body).to include('fortune cookie')

      cust.refresh!
      expect(cust.verified?).to be(true)
      expect(Onetime::Secret.load(secret_id)&.viewable?).to be_falsey
    end

    # The pointer names the last link only, and for a day; the link works for
    # weeks. So an address change cannot find each one, and it is refused here.
    it "refuses a link that went to an earlier address through #{route}", :aggregate_failures do
      cust, secret_id = sign_up
      cust.reset_secret.delete!
      new_email       = "moved-#{cust.email}"
      @created_emails << new_email
      change          = Auth::Operations::Customers::ChangeEmail.new(
        customer: Onetime::Customer.load(cust.objid), new_email: new_email, actor: 'cli', dry_run: false,
      ).call
      expect(change.status).to eq(:success)

      token = anonymous_visit
      instance_exec(secret_id, token, &reveal)

      expect(last_response.status).to be_between(400, 499)
      expect(last_response.body).not_to include('fortune cookie')
      stored = Onetime::Customer.load(cust.objid)
      expect(stored.email).to eq(new_email)
      expect(stored.verified?).to be(false)
      expect(stored.verified_by.to_s).to eq('')
    end
  end

  # Review finding G26-C4. Basic auth accepts an API key whether or not the
  # address of its customer is verified, and an operator (bin/ots apitoken) or
  # an old release, which let a pending customer sign in, could give one to an
  # unverified customer. It was made before anybody proved the address.
  describe 'an API key made before the link was followed' do
    before { allow(Onetime.auth_config).to receive(:paseto_enabled?).and_return(true) }

    def basic(cust, api_key)
      "Basic #{Base64.strict_encode64("#{cust.email}:#{api_key}")}"
    end

    def request_as(method, path, authorization)
      clear_cookies
      header 'Content-Type', nil
      header 'X-CSRF-Token', nil
      header 'Accept', 'application/json'
      header 'Authorization', authorization
      public_send(method, path)
      last_response.status
    ensure
      header 'Authorization', nil
    end

    def follow_link(secret_id)
      json_post("/api/v3/guest/secret/#{secret_id}/reveal", anonymous_visit, continue: true)
      last_response.status
    end

    # A second link that is still open: the one of a later resend.
    def second_link(cust)
      first = cust.reset_secret.value
      Onetime::Security::VerificationEmailWindow.reset!(cust.email)
      json_post('/api/account/resend-verification-email', anonymous_visit, login: cust.email)
      expect(last_response.status).to eq(200)
      cust.reset_secret.value.tap { |second| expect(second).not_to eq(first) }
    end

    def bearer_from_new_key(cust)
      api_key = cust.regenerate_apitoken
      expect(request_as(:post, '/api/v3/token', basic(cust, api_key))).to eq(200), last_response.body

      record = JSON.parse(last_response.body).fetch('record')
      expect(record.fetch('issued_at')).to eq(cust.bearer_token_watermark + 1)
      bearer = "Bearer #{record.fetch('token')}"
      expect(request_as(:get, '/api/v3/receipt/recent', bearer)).to eq(200)
      bearer
    end

    it 'retires a same-second token even after a replacement key is issued', :aggregate_failures do
      cust, secret_id = sign_up
      now             = Time.now
      allow(Time).to receive(:now).and_return(now)
      allow(Familia).to receive(:now).and_return(now.to_f)

      bearer = bearer_from_new_key(cust)

      expect(follow_link(secret_id)).to eq(200), last_response.body
      expect(request_as(:get, '/api/v3/receipt/recent', bearer)).to eq(401)

      bearer_from_new_key(Onetime::Customer.load(cust.objid))
      expect(request_as(:get, '/api/v3/receipt/recent', bearer)).to eq(401)
    end

    it 'stops working once the link is followed, and so do the tokens minted with it' do
      cust, secret_id = sign_up
      api_key         = cust.regenerate_apitoken
      # Made a minute ago, so that the token is older than the verification.
      cust.last_apitoken_update!(Familia.now.to_i - 60)
      expect(request_as(:post, '/api/v3/token', basic(cust, api_key))).to eq(200), last_response.body
      token           = JSON.parse(last_response.body).dig('record', 'token')
      expect(request_as(:get, '/api/v3/receipt/recent', "Bearer #{token}")).to eq(200), last_response.body
      expect(request_as(:get, '/api/account/', basic(cust, api_key))).to eq(200), last_response.body
      sleep 1.1

      expect(follow_link(secret_id)).to eq(200), last_response.body

      stored = Onetime::Customer.load(cust.objid)
      expect(stored.account_verified?).to be(true)
      expect(stored.apitoken.to_s).to eq('')
      expect(request_as(:get, '/api/account/', basic(cust, api_key))).to eq(401)
      expect(request_as(:get, '/api/v3/receipt/recent', "Bearer #{token}")).to eq(401)
    end

    it 'leaves the account unverified, and the link working, when it cannot be removed' do
      cust, secret_id = sign_up
      cust.regenerate_apitoken
      broken          = true
      allow_any_instance_of(Onetime::Customer).to receive(:remove_field).and_wrap_original do |original, *args|
        raise Redis::CannotConnectError if broken && args.first == :apitoken

        original.call(*args)
      end

      expect(follow_link(secret_id)).to be >= 500
      expect(Onetime::Customer.load(cust.objid).account_verified?).to be(false)

      broken = false
      expect(follow_link(secret_id)).to eq(200), last_response.body
      stored = Onetime::Customer.load(cust.objid)
      expect(stored.account_verified?).to be(true)
      expect(stored.apitoken.to_s).to eq('')
    end

    # The operator may have made the key.
    it 'is kept when an operator verifies the customer' do
      cust,   = sign_up
      api_key = cust.regenerate_apitoken

      Auth::Operations::SetCustomerVerification.new(
        customer: cust, verified: true, verified_by: 'cli_provision', db: nil,
      ).call

      expect(Onetime::Customer.load(cust.objid).account_verified?).to be(true)
      expect(request_as(:get, '/api/account/', basic(cust, api_key))).to eq(200), last_response.body
    end

    # An anonymous visitor can follow a second open link of an account that is
    # verified by then, and the key is its owner's.
    it 'is kept when it was made after the verification and another link is followed' do
      cust, secret_id = sign_up
      later_link      = second_link(cust)
      expect(follow_link(secret_id)).to eq(200), last_response.body
      cust.refresh!
      expect(cust.account_verified?).to be(true)
      api_key         = cust.regenerate_apitoken

      # V2 ShowSecret, which stamps again for an anonymous visitor.
      anonymous_visit
      get "/api/v3/guest/secret/#{later_link}", continue: 'true'
      expect(last_response.status).to eq(200), last_response.body

      expect(request_as(:get, '/api/account/', basic(cust, api_key))).to eq(200), last_response.body
    end
  end

  # A change of address waits up to a day for the link that was mailed to the
  # new address. Following that link needs no sign-in, so a change requested
  # before the account's own address was proven goes when it is.
  describe 'a change of address that was requested before the link was followed' do
    let(:new_email) { "verify-link-changed-#{SecureRandom.hex(8)}@integration-test.example.com" }

    before { @created_emails << new_email }

    def operator_sets(cust, verified:)
      Auth::Operations::SetCustomerVerification.new(
        customer: Onetime::Customer.load(cust.objid), verified: verified,
        verified_by: verified ? 'cli_provision' : nil, db: nil,
      ).call
    end

    # Requested with the password while the account is open.
    def request_change(cust)
      json_post('/auth/login', anonymous_visit, login: cust.email, password: 'integration-test-pw')
      expect(last_response.status).to eq(200), last_response.body
      header 'Content-Type', nil
      get '/'
      json_post('/api/account/change-email', last_response.headers['X-CSRF-Token'],
        password: 'integration-test-pw', new_email: new_email)
      expect(last_response.status).to eq(200), last_response.body
      cust.pending_email_change.value.tap { |token| expect(token.to_s).not_to be_empty }
    end

    def unverified_with_change
      cust, secret_id = sign_up
      expect(operator_sets(cust, verified: true)).to eq(:success)
      token = request_change(cust)
      expect(operator_sets(cust, verified: false)).to eq(:success)
      [cust, secret_id, token]
    end

    def follow_link(secret_id)
      json_post("/api/v3/guest/secret/#{secret_id}/reveal", anonymous_visit, continue: true)
      last_response.status
    end

    def confirm_change(token)
      json_post('/api/account/confirm-email-change', anonymous_visit, token: token)
      last_response.status
    end

    def expect_cancelled(cust, token)
      expect(confirm_change(token)).to eq(404), last_response.body
      stored = Onetime::Customer.load(cust.objid)
      expect(stored.email).to eq(cust.email)
      expect(stored.pending_email_change.value).to be_nil
      expect(stored.pending_email_delivery_status.value).to be_nil
      expect(Onetime::Secret.find_by_identifier(token)).to be_nil
    end

    it 'is cancelled', :aggregate_failures do
      cust, secret_id, token = unverified_with_change

      expect(follow_link(secret_id)).to eq(200), last_response.body

      expect(Onetime::Customer.load(cust.objid).account_verified?).to be(true)
      expect_cancelled(cust, token)
    end

    it 'leaves the account unverified, and the link working, when it cannot be cancelled', :aggregate_failures do
      cust, secret_id, token = unverified_with_change
      broken                 = true
      allow_any_instance_of(Onetime::Secret).to receive(:destroy!).and_wrap_original do |original, *args|
        raise Redis::CannotConnectError if broken

        original.call(*args)
      end

      expect(follow_link(secret_id)).to be >= 500
      expect(Onetime::Customer.load(cust.objid).account_verified?).to be(false)

      broken = false
      expect(follow_link(secret_id)).to eq(200), last_response.body
      expect(Onetime::Customer.load(cust.objid).account_verified?).to be(true)
      expect_cancelled(cust, token)
    end

    # The change is the owner's own by then.
    it 'is kept when it was requested on the verified account and another link is followed', :aggregate_failures do
      cust, secret_id = sign_up
      expect(operator_sets(cust, verified: true)).to eq(:success)
      token           = request_change(cust)

      # V2 ShowSecret, which stamps again for an anonymous visitor.
      anonymous_visit
      get "/api/v3/guest/secret/#{secret_id}", continue: 'true'
      expect(last_response.status).to eq(200), last_response.body

      expect(confirm_change(token)).to eq(200), last_response.body
      expect(Onetime::Customer.load(cust.objid).email).to eq(new_email)
    end
  end
end
