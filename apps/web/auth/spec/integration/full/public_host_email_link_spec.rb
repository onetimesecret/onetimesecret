# apps/web/auth/spec/integration/full/public_host_email_link_spec.rb
#
# frozen_string_literal: true

# Delivered credential email integration: a verified domain, an active
# membership of the target account and an account that was created on that
# domain retain tenant reset links and redemption. Every other recipient
# receives canonical links and canonical branding.
# Run: tests/lanes/run full-pg-agnostic --only apps/web/auth/spec/integration/full/public_host_email_link_spec.rb

require_relative '../../spec_helper'
require 'rack/test'

RSpec.describe 'delivered email links use the public host (#4221)', type: :integration do
  include Rack::Test::Methods

  # The domains axis has to be ON for these examples to mean anything: with it
  # off DomainStrategy short-circuits, every request classifies :canonical and
  # env['onetime.display_domain'] IS the canonical host, so Auth::PublicHost
  # would decline on every example here and all of them would pass vacuously
  # against the unchanged stock derivation. `canonical_host` below is the
  # parseable operator host the context installs; the mechanics (and why an IP
  # site.host cannot serve as one) live in the shared context.
  include_context 'domains enabled'

  before(:all) { boot_onetime_app }

  let(:run_id) { SecureRandom.hex(6) }

  # The origin target a Host-rewriting proxy puts in `Host:`. Also the host
  # every assertion below uses as the NEGATIVE — it is what the defect
  # produced.
  let(:origin_host) { canonical_host }

  # tr('_', '-'): an underscore is not legal in a hostname label and
  # DomainStrategy silently falls back to the canonical host for one
  # (basically_valid? fails), which would make the example pass vacuously.
  let(:tenant_domain) { "mail-#{run_id}.tenant-example.com" }

  let(:account_email) { unique_test_email('reset') }

  # A registered custom domain that has opted into sign-in.
  #
  # The SigninConfig is a PRECONDITION, not the subject: Auth::SigninGate lists
  # :reset_password_request among its SIGNIN_ROUTES, so on a custom host with
  # no opt-in the POST 404s before Rodauth ever composes an email and every
  # example here would fail on an empty mailbox instead of a wrong host.
  # restrict_to is left unset — an enabled SigninConfig with no restriction
  # resolves :unrestricted, so Auth::RestrictTo cannot interfere either.
  let!(:tenant) { build_signin_domain(tenant_domain) }

  let!(:account_id) { seed_account_with_password(account_email) }
  let(:authorized_recipient) { true }

  def build_signin_domain(host)
    owner = Onetime::Customer.new(email: "owner-#{run_id}@test.local")
    owner.save
    org = Onetime::Organization.create!("PublicHost Org #{run_id}", owner, 'contact@test.local')

    domain = Onetime::CustomDomain.new(display_domain: host, org_id: org.org_id)
    # TXT-verified: Auth::PublicHost (finding G-01) only builds email links on
    # a domain whose ownership is proven; unverified stays on the canonical.
    domain.verified = true
    domain.save
    Onetime::CustomDomain.display_domain_index.put(host, domain.domainid)

    Onetime::CustomDomain::SigninConfig.create!(
      domain_id: domain.identifier,
      enabled: true,
      signin_enabled: true,
      sso_enabled: false,
    )

    (@fixtures ||= []) << [org, domain, owner, host]
    domain
  end

  # The domain the recipient's account was created on, if any.
  let(:signup_domain) { tenant }

  before do
    if authorized_recipient
      organization = @fixtures.first[0]
      customer = Onetime::Customer.find_by_extid(auth_db[:accounts].where(id: account_id).get(:external_id))
      organization.add_members_instance(customer, through_attrs: { role: 'member', status: 'active' })
      customer.signup_domain_id!(signup_domain.identifier) if signup_domain
    end
    # The delivery seam. Auth::Config::Email::Delivery's send_email hook hands
    # Rodauth's rendered Mail object to the publisher as a plain hash; capturing
    # it here is the closest observation point to an actual send.
    @delivered = []
    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email_raw) do |email, **_kwargs|
      @delivered << email
      true
    end
  end

  after do
    Array(@fixtures).each do |org, domain, owner, host|
      Onetime::CustomDomain::SigninConfig.delete_for_domain!(domain.identifier)
      Onetime::CustomDomain::SignupConfig.delete_for_domain!(domain.identifier)
      Onetime::CustomDomain.display_domain_index.remove(host)
      domain.destroy!
      org.destroy!
      owner.destroy!
    rescue StandardError => ex
      warn "[public_host_email_link spec] cleanup failed for #{host}: #{ex.message}"
    end
  end

  # POST the reset request with an explicit topology.
  #
  # CSRF matters: check_csrf runs before the Rodauth route, so a token-less POST
  # would be rejected upstream and the example would pass for the wrong reason.
  # csrf_json_post's GET /auth carries the same headers, so the token is minted
  # on the same host the POST claims.
  #
  # @param host [String] the `Host:` header (what the proxy rewrote it to)
  # @param forwarded [String, nil] `X-Forwarded-Host` (what the browser asked for)
  def request_password_reset(host:, forwarded: nil)
    clear_cookies
    header 'Host', host
    header 'X-Forwarded-Host', forwarded
    csrf_json_post('/auth/reset-password-request', login: account_email)
  end

  # The one email Rodauth composed for this request.
  def delivered_email
    expect(@delivered.size).to eq(1),
      "expected exactly one delivered email, got #{@delivered.size}. " \
      "Last response: #{last_response.status} #{last_response.body.to_s[0, 300]}"
    @delivered.first
  end

  # The clickable reset URL, lifted out of the rendered text body the same way
  # a recipient's mail client would find it.
  #
  # The path is `/reset-password`, NOT `/auth/reset-password`: Rodauth's
  # `route_path` is `"#{prefix}/#{route}"` with prefix deliberately empty
  # (Rack::URLMap already strips the /auth mount, so setting it would
  # double-strip — see #3323), and the SPA owns `/reset-password?key=` at the
  # site root (src/router/guards.routes.ts:407). That split is not this
  # issue's subject; asserting the literal shape here means a future
  # SCRIPT_NAME-aware `route_path` shows up as a failure to be looked at
  # rather than a silent change to what recipients click.
  def reset_link
    body = delivered_email[:body].to_s
    link = body[%r{https?://\S+?/reset-password\?key=\S+}]
    expect(link).not_to be_nil,
      "no /reset-password link found in the delivered body:\n#{body[0, 600]}"
    link
  end

  describe 'behind a Host-rewriting proxy (X-Forwarded-Host)' do
    before { request_password_reset(host: origin_host, forwarded: tenant_domain) }

    it 'sends a reset link on the host the browser asked for, not the origin target' do
      expect(URI.parse(reset_link).host).to eq(tenant_domain)
      expect(reset_link).not_to include(origin_host)
    end

    it 'delivers a WORKING credential — the emailed key actually resets the password' do
      # The point of the example: without it, everything above would still pass
      # if the host rewrite had mangled the token, and the recipient would get
      # a correctly-addressed link that fails on arrival. Redeeming the key
      # Rodauth put IN THE EMAIL is the only assertion that rules that out.
      # (The stored column cannot be compared byte-for-byte — hmac_secret is
      # set, so what the email carries is the token and what the row holds is
      # its HMAC.)
      key          = Rack::Utils.parse_query(URI.parse(reset_link).query.to_s)['key'].to_s
      new_password = 'RedeemedByTheLink123!'

      header 'Host', origin_host
      header 'X-Forwarded-Host', tenant_domain
      response = csrf_json_post(
        '/auth/reset-password',
        key: key, password: new_password, 'password-confirm': new_password,
      )

      expect(response.status).to be_between(200, 302),
        "redeeming the emailed key returned #{response.status}: #{response.body.to_s[0, 300]}"
      expect(auth_db[:account_password_reset_keys].where(id: account_id).count).to eq(0),
        'the reset key row survived redemption — the key was not actually consumed'
    end

    it 'retains an authorized tenant origin when site.host is unset' do
      saved_host = OT.conf.get('site.host')
      begin
        OT.conf.get('site')['host'] = nil
        @delivered.clear
        auth_db[:account_password_reset_keys].where(id: account_id).delete
        request_password_reset(host: origin_host, forwarded: tenant_domain)
        expect(URI.parse(reset_link).host).to eq(tenant_domain)
        expect(auth_db[:account_password_reset_keys].where(id: account_id).count).to eq(1)
      ensure
        OT.conf.get('site')['host'] = saved_host
      end
    end

    it 'brands the subject with the public host too' do
      # public_display_domain, not request.host: a link on the tenant domain
      # inside an email that says "Reset your password (canonical.example)"
      # reads as a phishing attempt.
      expect(delivered_email[:subject].to_s).to include(tenant_domain)
      expect(delivered_email[:subject].to_s).not_to include(origin_host)
    end
  end

  describe 'when the proxy preserves the custom domain in Host' do
    it 'still sends the link on that domain' do
      request_password_reset(host: tenant_domain)

      expect(URI.parse(reset_link).host).to eq(tenant_domain)
    end
  end

  describe 'an unrelated recipient on a verified tenant domain' do
    let(:authorized_recipient) { false }

    it 'delivers the credential and branding on the canonical origin' do
      request_password_reset(host: origin_host, forwarded: tenant_domain)

      expect(URI.parse(reset_link).host).to eq(URI.parse(Auth::PublicHost.canonical_base_url).host)
      expect(delivered_email[:subject].to_s).to include(Auth::PublicHost.canonical_host)
      expect(delivered_email[:body].to_s).not_to include(tenant_domain)
    end
  end

  # Membership does not say that the account belongs to the organization: an
  # invited person, or the owner, usually signed up on the main site.
  describe 'a member whose account was not created on the domain' do
    let(:signup_domain) { nil }

    def expect_canonical_reset_mail
      expect(URI.parse(reset_link).host).to eq(URI.parse(Auth::PublicHost.canonical_base_url).host)
      expect(delivered_email[:subject].to_s).to include(Auth::PublicHost.canonical_host)
      expect(delivered_email[:subject].to_s).not_to include(tenant_domain)
      expect(delivered_email[:body].to_s).not_to include(tenant_domain)
    end

    it 'gets the link and the branding of the main site behind a proxy', :aggregate_failures do
      request_password_reset(host: origin_host, forwarded: tenant_domain)
      expect_canonical_reset_mail
    end

    it 'gets the link and the branding of the main site with the domain in Host', :aggregate_failures do
      request_password_reset(host: tenant_domain)
      expect_canonical_reset_mail
    end

    context 'when the account was created on another custom domain' do
      let(:signup_domain) { instance_double(Onetime::CustomDomain, identifier: "other-#{run_id}") }

      it 'gets the link and the branding of the main site', :aggregate_failures do
        request_password_reset(host: tenant_domain)
        expect_canonical_reset_mail
      end
    end
  end

  # DomainStrategy serves the request as the main site then, but the host the
  # browser asked for is still in the env (Rack::DetectHost).
  describe 'when custom domains are off' do
    it 'does not build the link on a registered domain', :aggregate_failures do
      OT.conf.get('features')['domains'] = OT.conf.get('features.domains').merge('enabled' => false)
      Onetime::Middleware::DomainStrategy.initialize_from_config

      request_password_reset(host: origin_host, forwarded: tenant_domain)

      expect(last_request.env[Rack::DetectHost.result_field_name]).to eq(tenant_domain)
      expect(URI.parse(reset_link).host).to eq(URI.parse(Auth::PublicHost.canonical_base_url).host)
      expect(delivered_email[:body].to_s).not_to include(tenant_domain)
    end
  end

  describe 'a password account registered through the tenant, without an invitation' do
    # Override the eager parent fixture: these accounts must come from HTTP signup,
    # not seed_account_with_password or the parent's membership injection.
    let(:account_id) { nil }
    let(:authorized_recipient) { false }
    let(:password) { 'TenantSignupPassword123!' }

    before do
      conf = OT.conf
      allow(OT).to receive(:conf).and_return(
        OT::Config.wrap(conf.merge('site' => conf.get('site').merge('host' => canonical_host))),
      )
      # The lane boots these optional features OFF. Configure a router subclass
      # with the production modules, leaving the shared one-shot router untouched.
      allow(Onetime.auth_config).to receive(:verify_account_enabled?).and_return(true)
      allow(Onetime.auth_config).to receive(:email_auth_enabled?).and_return(true)
      router = Class.new(Auth::Router)
      router.plugin :rodauth do
        Auth::Config::Features::AccountManagement.configure(self)
        Auth::Config::Email::VerifyAccount.configure(self)
        Auth::Config::Hooks::Account.configure(self)
        Auth::Config::Features::EmailAuth.configure(self)
        Auth::Config::Hooks::EmailAuth.configure(self)
        Auth::Config::Hooks::EmailLoginRequest.configure(self)
        Auth::Config::Hooks::RestrictTo.configure_email_auth(self)
      end
      allow_any_instance_of(Auth::Application).to receive(:build_router).and_return(router)
      @signup_app = build_rack_app
      # Building the middleware reinitializes DomainStrategy; retain the shared
      # context's classification rather than accidentally exercising :canonical.
      Onetime::Middleware::DomainStrategy.initialize_from_config

      Onetime::CustomDomain::SignupConfig.create!(
        domain_id: tenant.identifier, enabled: true, signup_enabled: true,
      )
      signin = Onetime::CustomDomain::SigninConfig.find_by_domain_id(tenant.identifier)
      signin.email_auth_enabled = true
      signin.save
    end

    def app
      @signup_app || super
    end

    def on_host(host)
      clear_cookies
      header 'Host', host
      header 'X-Forwarded-Host', nil
    end

    def expect_success
      expect(last_response.status).to eq(200), last_response.body
      expect(json_body['success']).to be_a(String)
      expect(json_body['error']).to be_nil
    end

    def expect_personal_workspace
      customer = Onetime::Customer.find_by_extid(@signup_account.fetch(:external_id))
      expect(customer).not_to be_nil
      expect(customer.email).to eq(account_email)
      workspaces = customer.organization_instances.to_a
      expect(workspaces.size).to eq(1)
      workspace = workspaces.first
      expect(workspace.is_default).to be(true)
      expect(workspace.created_by).to eq(customer.objid)
      expect(workspace.org_id).not_to eq(tenant.org_id)
      expect(@fixtures.first[0].member?(customer)).to be(false)
      expect(Onetime::OrganizationMembership.find_by_org_customer(tenant.org_id, customer.objid)).to be_nil
      customer
    end

    def canonical_email_key(path)
      email = delivered_email
      expect(email[:to]).to eq([account_email])
      # Welcome uses the product name; reset and magic-link subjects use the host.
      expect(email[:subject]).to include(canonical_host) unless path == '/verify-account'
      expect(email[:subject]).not_to include(tenant_domain)
      expect(email[:body]).not_to include(tenant_domain)
      link = email[:body].to_s[%r{https?://\S+?#{Regexp.escape(path)}\?key=\S+}]
      expect(link).not_to be_nil, "missing #{path} link in delivered email"
      uri = URI.parse(link)
      expect(uri.host).to eq(canonical_host)
      expect(uri.scheme).to eq(URI.parse(Auth::PublicHost.canonical_base_url).scheme)
      key = Rack::Utils.parse_query(uri.query).fetch('key')
      expect(key).not_to be_empty
      key
    end

    def signup_and_verify
      expect(auth_db[:accounts].where(email: account_email).count).to eq(0)
      on_host(tenant_domain)
      csrf_json_post('/auth/create-account', login: account_email, password: password)
      expect_success
      expect(last_request.env['onetime.domain_strategy']).to eq(:custom)
      expect(json_body['next_action']).to eq('verify_email')
      @signup_account = auth_db[:accounts].where(email: account_email).first
      expect(@signup_account).not_to be_nil
      expect(@signup_account[:status_id]).to eq(AuthTestConstants::STATUS_UNVERIFIED)
      expect(auth_db[:account_password_hashes].where(id: @signup_account[:id]).count).to eq(0)
      expect(auth_db[:account_verification_keys].where(id: @signup_account[:id]).count).to eq(1)
      expect_personal_workspace
      key = canonical_email_key('/verify-account')

      on_host(canonical_host)
      csrf_json_post('/auth/verify-account', key: key, password: password)
      expect_success
      expect(last_request.env['onetime.domain_strategy']).to eq(:canonical)
      expect(auth_db[:accounts].where(id: @signup_account[:id]).get(:status_id))
        .to eq(AuthTestConstants::STATUS_VERIFIED)
      expect(auth_db[:account_verification_keys].where(id: @signup_account[:id]).count).to eq(0)
      expect(expect_personal_workspace.verified?).to be(true)
      @delivered.clear
    end

    def expect_signed_in_account
      clear_body_headers
      json_get('/auth/account.json')
      expect(last_response.status).to eq(200), last_response.body
      expect(json_body).to include(
        'id' => @signup_account[:id], 'email' => account_email,
        'email_verified' => true, 'has_password' => true,
      )
    end

    it 'verifies the emailed canonical key, then resets and logs in with the new password' do
      signup_and_verify
      request_password_reset(host: tenant_domain)
      expect_success
      expect(auth_db[:account_password_reset_keys].where(id: @signup_account[:id]).count).to eq(1)
      key = canonical_email_key('/reset-password')
      new_password = 'CanonicalResetPassword456!'

      on_host(canonical_host)
      csrf_json_post('/auth/reset-password', key: key, password: new_password)
      expect_success
      expect(auth_db[:account_password_reset_keys].where(id: @signup_account[:id]).count).to eq(0)

      # Sessions established in the reset's integer second are deliberately
      # stale (authenticated_at <= last_password_update). Log in after it.
      Timecop.travel(Time.now + 2) do
        on_host(canonical_host)
        csrf_json_post('/auth/login', login: account_email, password: password)
        expect(last_response.status).to eq(401), last_response.body
        on_host(canonical_host)
        csrf_json_post('/auth/login', login: account_email, password: new_password)
        expect_success
        expect_signed_in_account
        expect_personal_workspace
      end
    end

    it 'requests a tenant magic link and redeems the emailed canonical key for the same nonmember' do
      signup_and_verify
      on_host(tenant_domain)
      csrf_json_post('/auth/email-login-request', login: account_email)
      expect_success
      expect(auth_db[:account_email_auth_keys].where(id: @signup_account[:id]).count).to eq(1)
      key = canonical_email_key('/email-login')

      # The canonical host does not see the session that made the request on the
      # tenant host, so the link asks for a confirmation there and stays valid.
      on_host(canonical_host)
      csrf_json_post('/auth/email-login', key: key)
      expect(last_response.status).to eq(409), last_response.body
      expect(json_body).to include('reason' => 'email_auth_confirmation_required', 'email' => account_email)
      expect(auth_db[:account_email_auth_keys].where(id: @signup_account[:id]).count).to eq(1)

      csrf_json_post('/auth/email-login', key: key, confirm: true)
      expect_success
      expect(auth_db[:account_email_auth_keys].where(id: @signup_account[:id]).count).to eq(0)
      expect_signed_in_account
      expect_personal_workspace
    end

    it 'blocks reset requests on both hosts when global sign-in is disabled' do
      signup_and_verify
      # Replace the frozen authentication subtree instead of mutating it or
      # stubbing a policy verdict. Global flags narrow every host, not just the
      # canonical host; this is not a tenant-only recovery-blocking deployment.
      conf = OT.conf
      authentication = conf.get('site.authentication').merge('signin' => false).freeze
      allow(OT).to receive(:conf).and_return(
        OT::Config.wrap(conf.merge('site' => conf.get('site').merge('authentication' => authentication))),
      )
      expect(Onetime::CustomDomain::SigninConfig.global_signin_enabled).to be(false)

      [tenant_domain, canonical_host].each do |host|
        request_password_reset(host: host)
        expect(last_response.status).to eq(404), "#{host}: #{last_response.body}"
        expect(json_body['error_type']).to eq('NotFound')
        expect(@delivered).to be_empty
        expect(auth_db[:account_password_reset_keys].where(id: @signup_account[:id]).count).to eq(0)
        expect(auth_db[:accounts].where(id: @signup_account[:id]).get(:status_id))
          .to eq(AuthTestConstants::STATUS_VERIFIED)
      end
      expect_personal_workspace
    end
  end

  describe 'on the canonical host' do
    it 'leaves the stock derivation alone — no over-rewrite' do
      # Auth::PublicHost.allowlisted_base_url builds this on the request's
      # own canonical host (tier 2, canonical_request_base_url): never on the
      # tenant domain and never on request.host. The example is the guard
      # against a fix that rewrites every host onto the tenant domain.
      request_password_reset(host: origin_host)

      expect(reset_link).to include(origin_host)
      expect(reset_link).not_to include(tenant_domain)
    end
  end
end
