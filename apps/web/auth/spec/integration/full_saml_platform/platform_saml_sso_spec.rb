# apps/web/auth/spec/integration/full_saml_platform/platform_saml_sso_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration (full Rack stack, real Rodauth, real Onetime::Session::RackStore)
# =============================================================================
#
# PLATFORM SAML SSO end to end (#4450): the env-configured IdP on the
# canonical host, through the REAL OmniAuth::Strategies::RequestBoundSAML and
# rodauth-omniauth. The tenant twin (integration/full/tenant_saml_sso_spec.rb)
# cannot cover this surface: every shared lane boots the saml route as the
# tenant PLACEHOLDER and asserts the canonical host refuses. What only this
# file pins:
#
#   1. configure_provider's real-credential branch registers the route from
#      SAML_IDP_SSO_SERVICE_URL / SAML_IDP_ENTITY_ID / SAML_IDP_CERT;
#   2. Saml.platform_sp_entity_id remains the fixed AuthnRequest Issuer (and SP
#      metadata entityID) and ACS URL remain pinned to the platform host;
#   3. platform fallback on a verified custom domain is refused, including
#      first redemption of an assertion captured under the old fallback behavior;
#   4. a platform identity is keyed (route, BARE EntityID, NameID) — never ''
#      and never a tenant's domain-scoped key, so a tenant row that names the
#      same EntityID is not matched;
#   5. the InResponseTo binding, replay cache, issuer gate, signature-algorithm
#      gate, and unknown/unverified host checks still refuse;
#   6. an active tenant SAML configuration overrides the live platform config
#      on BOTH phases: the callback verifies against the tenant certificate,
#      keys the identity to the tenant, and refuses the platform key.
#
# OWN LANE. Auth::Config configures once per process and reads SAML_* then.
# The lane (tests/lanes/full-saml-platform) provides the three public strings
# AND the SAML-compatible session cookie (SESSION_COOKIE_SAME_SITE=lax,
# SESSION_COOKIE_SECURE=true — lax or none is accepted; under strict or a
# non-Secure cookie Saml.platform_options raises and the provider is SKIPPED
# at boot); the IdP KEYPAIR is minted here
# at load time and its certificate installed in ENV before the first boot, so
# no key material is checked in. If the app is already booted when this file
# loads, the environment cannot take effect — that is a loud failure, not a
# skip.
#
# EVERY REQUEST IS https://. The Secure cookie is withheld by Rack::Test on
# http and dropped by Onetime::Session::RackStore on a non-SSL request.
#
# The 'domains enabled' context is included ONLY by the off-host describe.
# With the domains feature on, DomainStrategy.canonical_host? consults the
# PARSED canonical set, which skips the test config's IP site.host
# (127.0.0.1:3000) — the tenant hook then treats the platform host itself as
# an unknown non-canonical host and redirects sso_not_configured before the
# strategy runs. With the feature off (this lane's default) site.host is
# canonical through the raw fallback, which is what the platform examples
# need; the off-host cases need the feature on for a canonical-SET peer
# (`canonical_host`, features.domains.default) and a custom domain.
#
# PUBLIC_HOST_REWRITE (#4223). Every example runs twice, with
# site.network.public_host_rewrite off and on (the describe at the end of
# the file). The outcomes are the same in both.
#
# KNOWN LIMIT: THIS LANE CANNOT PUT A HOST-REWRITING PROXY IN FRONT OF THE
# PLATFORM HOST. No request for the platform host is ever rewritten here,
# so "platform SAML with the setting on" is covered for every shape EXCEPT
# that one. The chain of reasons, each checkable in the code named:
#
#   1. The platform host is site.host, and spec/config.test.yaml writes
#      site.host as the literal '127.0.0.1:3000'. No environment variable
#      reaches it, so a lane cannot change it.
#   2. The platform ACS URL is built from site.host when the saml route
#      registers at boot and is then fixed for the process:
#      Saml.platform_registration_options records it and
#      Saml.platform_base_url returns the recorded value from then on (the
#      'keeps the actual boot ACS host' example). It cannot be moved to a
#      hostname after boot, and Auth::Config configures once per process.
#   3. Rack::DetectHost accepts no IP literal, from Host or from
#      X-Forwarded-Host. A request for 127.0.0.1:3000 has no detected host.
#   4. PublicHostRewrite#rewrite_target needs a detected host that matches
#      the display domain. With none, it returns nil and the request passes
#      through unchanged.
#
# So the proxied platform shape (Host: the origin target, X-Forwarded-Host:
# the platform host) is not sendable: step 3 drops the forwarded host and
# the request is no longer a request for the platform. Covering it needs a
# process that BOOTS with a hostname site.host, which means either making
# site.host in spec/config.test.yaml readable from a lane variable or a
# second test configuration, and then checking this file's examples that
# rely on the IP literal (the paragraph above, and 'on the platform host
# with a stale CustomDomain record'). That has not been done.
#
# What IS covered, in 'behind a Host-rewriting proxy' at the end of the
# shared group: one example pins steps 3 and 4 (the platform host is not
# rewritten in either setting), and one sends the shape that can be
# expressed, a TENANT in X-Forwarded-Host with the platform host as the
# origin target, where the request IS rewritten with the setting on.
#
# REQUIREMENTS:
# - Valkey on 2163, AUTHENTICATION_MODE=full, ORGS_SSO_ENABLED=true,
#   SAML_IDP_SSO_SERVICE_URL, SAML_IDP_ENTITY_ID, SESSION_COOKIE_SAME_SITE=lax,
#   SESSION_COOKIE_SECURE=true (lane-provided)
#
# RUN:
#   tests/lanes/run full-saml-platform
#   tests/lanes/run full-saml-platform --only apps/web/auth/spec/integration/full_saml_platform/platform_saml_sso_spec.rb
#
# =============================================================================

require_relative '../../../../../../spec/support/saml/test_idp'

require 'base64'
require 'zlib'

module PlatformSamlSsoSpec
  AuthnRequest   = Struct.new(:id, :acs_url, :sp_entity_id, :destination, keyword_init: true)
  OverrideTenant = Struct.new(:host, :base, :owner, :org, :domain, :idp, :sso_url, :origin, keyword_init: true)

  ENTITY_ID = ENV.fetch('SAML_IDP_ENTITY_ID', '').freeze
  SSO_URL   = ENV.fetch('SAML_IDP_SSO_SERVICE_URL', '').freeze

  # The platform IdP for this process. Built at load time, and BEFORE the
  # spec_helper require below: in full mode the helper loads the auth
  # application (#3234), which configures Rodauth, and configure_provider
  # reads SAML_IDP_CERT at that moment. Set any later, the saml route
  # registers as the tenant placeholder.
  IDP = SamlSpec::TestIdp.new(entity_id: ENTITY_ID, key: OpenSSL::PKey::RSA.new(2048))

  if defined?(Onetime) && Onetime.respond_to?(:ready?) && Onetime.ready?
    raise 'platform_saml_sso_spec loaded after the app booted: SAML_IDP_CERT cannot take effect. ' \
          'Run it through tests/lanes/run full-saml-platform (own process).'
  end

  ENV['SAML_IDP_CERT'] = IDP.cert_pem
end

require_relative '../../spec_helper'

# The examples, as a shared group: the describe at the end of the file runs
# them with site.network.public_host_rewrite off and on (#4223).
RSpec.shared_examples 'platform SAML SSO' do
  include Rack::Test::Methods

  before(:all) { boot_onetime_app }

  let(:db) { Auth::Database.connection }
  let(:identities) { db[:account_identities] }
  let(:run_id) { SecureRandom.hex(6) }
  let(:idp) { PlatformSamlSsoSpec::IDP }
  let(:entity_id) { PlatformSamlSsoSpec::ENTITY_ID }
  let(:name_id) { "platform-nameid-#{run_id}" }
  let(:email) { "platform-user-#{run_id}@saml-platform.example.com" }
  let(:created_emails) { [] }
  let(:platform_base) { Onetime::SsoProvider::Saml.platform_base_url }
  let(:platform_acs) { "#{platform_base}/auth/sso/saml/callback" }
  let(:platform_entity_id) { Onetime::SsoProvider::Saml.platform_sp_entity_id('saml') }

  # Teardown in foreign-key order (#4539). A completed sign-in writes
  # active-session, audit-log and activity rows that reference the account
  # and do not cascade (migrations/001_initial.rb), so a bare `accounts`
  # delete raises on SQLite. AuthAccountFactory#cleanup_account walks
  # RODAUTH_TABLES in dependency order; it swallows per-table errors, so the
  # row count is checked afterwards. A cleanup error is a real problem and is
  # allowed to surface rather than leave stray rows in the shared in-memory
  # DB and a Customer in the shared test Valkey.
  after do
    created_emails.each do |address|
      db[:accounts].where(email: address).select_map(:id).each do |account_id|
        identities.where(account_id: account_id).delete
        cleanup_account(db: db, account_id: account_id)
      end
      remaining = db[:accounts].where(email: address).count
      raise "[platform_saml_sso_spec] cleanup left #{remaining} accounts row(s) for #{OT::Utils.obscure_email(address)}" if remaining.positive?

      Onetime::Customer.find_by_email(address)&.destroy!
    end
    identities.where(uid: name_id).delete
  end

  # ── flow helpers ──────────────────────────────────────────────────────────

  def start_login(base_url = platform_base, expected_sso_url: PlatformSamlSsoSpec::SSO_URL)
    post "#{base_url}/auth/sso/saml"

    expect(last_response.status).to eq(302), "request phase: #{last_response.status} #{last_response.body[0, 200]}"
    location = last_response.headers['Location'].to_s
    expect(location).to start_with("#{expected_sso_url}?"),
      "expected a redirect to #{expected_sso_url}, got #{location}"

    query = Rack::Utils.parse_query(URI.parse(location).query)
    xml   = Zlib::Inflate.new(-Zlib::MAX_WBITS).inflate(Base64.decode64(query.fetch('SAMLRequest')))

    PlatformSamlSsoSpec::AuthnRequest.new(
      id: xml[/<samlp:AuthnRequest[^>]*\sID=['"]([^'"]+)['"]/, 1],
      acs_url: xml[/AssertionConsumerServiceURL=['"]([^'"]+)['"]/, 1],
      sp_entity_id: xml[%r{<saml:Issuer[^>]*>([^<]+)</saml:Issuer>}, 1],
      destination: xml[/Destination=['"]([^'"]+)['"]/, 1],
    )
  end

  # On the successful path the transport MUST stage the IdP's POST — 303 to
  # the handle, no cookie written — before the browser completes with a GET;
  # asserted here so this suite cannot pass without the staging middleware.
  # Examples that send a POST the stack is expected to refuse pass
  # expect_staged: false and assert on the POST themselves. follow: false
  # stops after staging so an example can act between staging and
  # completion.
  def post_callback(saml_response, acs_url = platform_acs, origin: 'https://login.platform-idp.test', expect_staged: true, follow: true)
    header 'Origin', origin
    # Each example represents a different browser source; do not exhaust the
    # transport's per-source quota across this shared-datastore suite.
    post acs_url, { 'SAMLResponse' => saml_response }, { 'REMOTE_ADDR' => "2001:db8:#{run_id.scan(/.{4}/).join(':')}::1" }
    return unless expect_staged

    expect(last_response.status).to eq(303), "staging: #{last_response.status} #{last_response.body[0, 200]}"
    expect(last_response.headers['Location'].to_s).to include('saml_handle=')
    expect(last_response.headers['Set-Cookie']).to be_nil
    return unless follow

    header 'Origin', nil
    follow_redirect!
  ensure
    header 'Origin', nil
  end

  def pending_request_id
    last_request.env['rack.session'].to_h[OmniAuth::Strategies::RequestBoundSAML::REQUEST_ID_KEY]
  end

  def answer(request, signer: idp, address: email, **overrides)
    signer.response(
      in_response_to: request.id, acs_url: request.acs_url, audience: request.sp_entity_id,
      name_id: name_id, attributes: { 'email' => [address] }, **overrides
    )
  end

  def sign_in(base_url: platform_base, **overrides)
    created_emails << email
    request = start_login(base_url)
    post_callback(answer(request, **overrides), request.acs_url)
  end

  def identity_rows
    identities.where(uid: name_id).all
  end

  # The strategy logs one scalar [saml_response_refused] event per refusal
  # (lib/onetime/sso_provider/request_bound_saml.rb fail!/refuse!). Gem-level
  # refusals all surface as reason 'invalid_ticket'; `detail` names the gate.
  def saml_refusals
    refusals    = []
    auth_logger = Onetime.get_logger('Auth')
    allow(auth_logger).to receive(:warn).and_wrap_original do |original, *args, &block|
      refusals << args[1] if args[0] == '[saml_response_refused]'
      original.call(*args, &block)
    end
    allow(Onetime).to receive(:get_logger).and_call_original
    allow(Onetime).to receive(:get_logger).with('Auth').and_return(auth_logger)
    refusals
  end

  def expect_refused
    expect(last_response.status).to eq(302)
    expect(last_response.headers['Location'].to_s).to include('auth_error=sso_failed')
    expect(identity_rows).to be_empty
    expect(db[:accounts].where(email: email).count).to eq(0)
  end

  # ── registration and request phase ────────────────────────────────────────

  describe 'registration from the environment' do
    it 'registered the saml route with the real trust anchors (not the placeholder)' do
      # The lane's cookie env is load-bearing: any other cookie skips the provider.
      expect(Onetime::SsoProvider::Saml.session_cookie_problem).to be_nil
      expect(Onetime::SsoProvider::Saml.platform_usable?).to be true

      request = start_login
      expect(request.id).not_to be_nil
      expect(request.destination).to eq(PlatformSamlSsoSpec::SSO_URL)
      expect(pending_request_id).to eq(request.id)
    end

    it 'names the pinned platform ACS URL and the derived platform SP EntityID as Issuer' do
      request = start_login

      expect(request.acs_url).to eq(platform_acs)
      expect(request.acs_url).to eq(Onetime::SsoProvider::Saml.platform_acs_url('saml'))
      expect(request.sp_entity_id).to eq(platform_entity_id)
      expect(request.sp_entity_id).to end_with('/auth/sso/saml/metadata')
      expect(request.sp_entity_id).not_to be_empty
      expect(URI.parse(request.acs_url).host).to eq(URI.parse(request.sp_entity_id).host)
    end

    it 'keeps the actual boot ACS host when live site settings change' do
      request = start_login
      original_host = URI.parse(request.acs_url).host
      original_conf = OT.conf
      allow(OT).to receive(:conf).and_return(OT::Config.wrap(original_conf.merge(
        'site' => original_conf.get('site').merge('host' => 'changed.example.net', 'ssl' => false)
      )))

      expect(Onetime::SsoProvider::Saml.platform_usable?).to be true
      expect(Onetime::SsoProvider::Saml.platform_host?(original_host)).to be true
      expect(Onetime::SsoProvider::Saml.platform_host?('changed.example.net')).to be false
      expect(Onetime::SsoProvider::Saml.platform_acs_url('saml')).to eq(request.acs_url)
    end

    it 'serves SP metadata naming the platform SP EntityID and the pinned ACS URL' do
      get "#{platform_base}/auth/sso/saml/metadata"

      expect(last_response.status).to eq(200), last_response.body[0, 200]
      expect(last_response.body).to include('EntityDescriptor')
      expect(last_response.body).to match(/entityID=['"]#{Regexp.escape(platform_entity_id)}['"]/)
      expect(last_response.body).to include(platform_acs)
      expect(last_response.body).not_to include(DomainsEnabledContext::CANONICAL_HOST)
    end
  end

  # ── stale CustomDomain record on the platform host ────────────────────────
  #
  # site.host moved onto a host a tenant had already registered (the creation
  # guard blocks only NEW registrations, so the record is written the way the
  # off-host fixtures write theirs: new + save + index put). omniauth_setup
  # reads the record BEFORE it asks whether the host is canonical, finds no
  # SsoConfig and lands in handle_missing_tenant_config — which must admit
  # the pinned platform host WITHOUT rebinding the ACS, because /signin
  # advertises platform SAML there (ConfigSerializer#platform_saml_host?).
  # Domains stay OFF here, as for the platform examples above: with the
  # feature on the IP site.host drops out of the parsed canonical set.
  #
  # The test config's site.host is an IP literal, which CustomDomain#init
  # refuses (PublicSuffix), so the record is saved with a parseable
  # display_domain and then re-pointed at the platform host with a raw write
  # (loading a record does not run init). The lookup the hook reads
  # (resolve_custom_domain -> load_by_display_domain) returns a record only
  # when it is stored under the name looked up, so both the record's stored
  # display_domain and its display_domain_index entry carry the platform
  # host. The hook consumes nothing but the record's identifier.
  describe 'on the platform host with a stale CustomDomain record' do
    let(:platform_host) { URI.parse(platform_base).host }

    it 'starts and completes a platform SAML round trip with the pinned ACS when fallback is allowed' do
      record_host = "stale-#{run_id}.saml-platform.example.com"
      owner       = Onetime::Customer.new(email: "stale-owner-#{run_id}@saml-platform.example.com")
      owner.save
      org         = Onetime::Organization.create!("Stale Org #{run_id}", owner, "stale-contact-#{run_id}@saml-platform.example.com")
      domain      = Onetime::CustomDomain.new(display_domain: record_host, org_id: org.org_id)
      domain.verified = true
      domain.save
      Onetime::CustomDomain.dbclient.hset(domain.dbkey, 'display_domain', Familia::JsonSerializer.dump(platform_host))
      Onetime::CustomDomain.display_domain_index.put(platform_host, domain.domainid)
      allow(Onetime.auth_config).to receive(:allow_platform_fallback_for_tenants?).and_return(true)
      allow(Auth::Config::Hooks::OmniAuthTenant).to receive(:handle_missing_tenant_config).and_call_original

      begin
        # Preconditions: the hook resolves this record for the platform host,
        # which is the pinned platform host.
        expect(Onetime::CustomDomain.load_by_display_domain(platform_host)&.identifier).to eq(domain.identifier)
        expect(Onetime::CustomDomain::SsoConfig.find_by_domain_id(domain.identifier)).to be_nil
        expect(Onetime::SsoProvider::Saml.platform_host?(platform_host)).to be true

        request = start_login
        session = last_request.env['rack.session'].to_h

        # The host IS canonical (raw fallback; the class state exists once the
        # middleware has served a request), yet the tenant path was taken —
        # the record is read before the canonical check — and admitted.
        expect(Auth::Config::Hooks::OmniAuthTenant.canonical_domain?(platform_host)).to be true
        expect(Auth::Config::Hooks::OmniAuthTenant).to have_received(:handle_missing_tenant_config)
          .with(platform_host, anything, request: anything)
        expect(request.acs_url).to eq(platform_acs)
        expect(request.sp_entity_id).to eq(platform_entity_id)
        expect(session['omniauth_tenant_domain_id'] || session[:omniauth_tenant_domain_id]).to be_nil

        created_emails << email
        post_callback(answer(request), request.acs_url)

        expect(last_response.status).to eq(302), last_response.body[0, 300]
        expect(last_response.headers['Location'].to_s).not_to include('auth_error')
        expect(identity_rows).to contain_exactly(include(provider: 'saml', issuer: entity_id, uid: name_id))
        expect(last_request.env['rack.session'].to_h['validated_omniauth_domain_id']).to be_nil
      ensure
        Onetime::CustomDomain.display_domain_index.remove(platform_host) rescue nil
        Onetime::CustomDomain.display_domain_index.remove(record_host) rescue nil
        domain.destroy! rescue nil
        org.destroy! rescue nil
        owner.destroy! rescue nil
      end
    end
  end

  # ── custom-domain platform fallback ───────────────────────────────────────

  describe 'off the platform host' do
    include_context 'domains enabled'

    def expect_refused_before_the_idp(error: 'sso_failed')
      expect(last_response.status).to eq(302), "#{last_response.status} #{last_response.body[0, 200]}"
      expect(last_response.headers['Location'].to_s).to include("auth_error=#{error}")
      expect(last_response.headers['Location'].to_s).not_to include('SAMLRequest')
      expect(pending_request_id).to be_nil
    end

    it 'refuses a start on a secondary canonical-set host (not site.host)' do
      expect(Onetime::Middleware::DomainStrategy.canonical_host?(canonical_host)).to be true
      expect(Onetime::SsoProvider::Saml.platform_host?(canonical_host)).to be false

      post "https://#{canonical_host}/auth/sso/saml"

      expect_refused_before_the_idp(error: 'sso_not_configured')
    end

    it 'refuses platform-origin callbacks on a secondary canonical host regardless of fallback' do
      expect(Onetime::Middleware::DomainStrategy.canonical_host?(canonical_host)).to be true
      [false, true].each do |fallback|
        allow(Onetime.auth_config).to receive(:allow_platform_fallback_for_tenants?).and_return(fallback)
        post_callback('untrusted-response', "https://#{canonical_host}/auth/sso/saml/callback", expect_staged: false)
        expect(last_response.status).to eq(403)
        expect(last_response.headers['Location']).to be_nil
      end
    end

    [false, true].each do |without_strategy|
      context(without_strategy ? 'when the tenant host has no classification strategy' : 'with normal custom-domain classification') do
        it 'refuses platform SAML starts and metadata on a verified custom host, despite fallback opt-in' do
          tenant_host = "fallback-#{run_id}.saml-platform.example.com"
          tenant_base = "https://#{tenant_host}"
          owner        = Onetime::Customer.new(email: "fallback-owner-#{run_id}@saml-platform.example.com")
          owner.save
          org          = Onetime::Organization.create!("Fallback Org #{run_id}", owner, "fallback-contact-#{run_id}@saml-platform.example.com")
          domain       = Onetime::CustomDomain.new(display_domain: tenant_host, org_id: org.org_id)
          domain.verified = true
          domain.save
          Onetime::CustomDomain.display_domain_index.put(tenant_host, domain.domainid)
          allow(Onetime.auth_config).to receive(:allow_platform_fallback_for_tenants?).and_return(true)
          allow(Auth::Operations::JoinDomainOrganization).to receive(:new).and_call_original
          if without_strategy
            chooser = Onetime::Middleware::DomainStrategy::Chooserator
            allow(chooser).to receive(:classify).and_call_original
            allow(chooser).to receive(:classify)
              .with(tenant_host, anything, anchor_domains: anything)
              .and_return(chooser::Classification.new(strategy: nil, custom_domain: nil))
          end

          begin
            expect(Onetime::CustomDomain::SsoConfig.find_by_domain_id(domain.identifier)).to be_nil

            [false, true].each do |fallback|
              allow(Onetime.auth_config).to receive(:allow_platform_fallback_for_tenants?).and_return(fallback)
              post_callback('untrusted-response', "#{tenant_base}/auth/sso/saml/callback", expect_staged: false)
              expect(last_response.status).to eq(403)
              expect(last_response.headers['Location']).to be_nil
            end

            post "#{tenant_base}/auth/sso/saml"
            expect_refused_before_the_idp(error: 'sso_not_configured')

            get "#{tenant_base}/auth/sso/saml/metadata"
            expect_refused_before_the_idp(error: 'sso_not_configured')
            expect(last_response.body).not_to include('EntityDescriptor')
            expect(identity_rows).to be_empty
            expect(Auth::Operations::JoinDomainOrganization).not_to have_received(:new)
          ensure
            Onetime::CustomDomain.display_domain_index.remove(tenant_host) rescue nil
            domain.destroy! rescue nil
            org.destroy! rescue nil
            owner.destroy! rescue nil
          end
        end

      end
    end

    it 'refuses first redemption of a captured legacy custom-host assertion for an existing platform identity' do
      tenant_host = "revoked-#{run_id}.saml-platform.example.com"
      tenant_base = "https://#{tenant_host}"
      owner        = Onetime::Customer.new(email: "revoked-owner-#{run_id}@saml-platform.example.com")
      owner.save
      org          = Onetime::Organization.create!("Revoked Org #{run_id}", owner, "revoked-contact-#{run_id}@saml-platform.example.com")
      domain       = Onetime::CustomDomain.new(display_domain: tenant_host, org_id: org.org_id)
      domain.verified = true
      domain.save
      Onetime::CustomDomain.display_domain_index.put(tenant_host, domain.domainid)
      allow(Onetime.auth_config).to receive(:allow_platform_fallback_for_tenants?).and_return(true)

      begin
        # A victim already has a linked platform identity; no JIT or email
        # linking gate can protect the subsequent attacker-session callback.
        # The row is written directly, as in 'does not match a tenant row'
        # above: a real platform sign-in cannot run under this describe's
        # domains-enabled axis, where the test config's IP-literal site.host
        # is never detected as a host, so the request's public host resolves
        # to `canonical_host` (Auth::PublicHost.canonical_request_host) and
        # the boot-pinned ACS on site.host refuses the start as
        # :saml_acs_host_mismatch (#4517).
        created_emails << email
        victim_account = db[:accounts].insert(email: email, status_id: 2)
        identities.insert(account_id: victim_account, provider: 'saml', issuer: entity_id, uid: name_id)
        expect(identity_rows).to contain_exactly(include(provider: 'saml', issuer: entity_id, uid: name_id))
        victim_identity = identity_rows.first

        # Reconstruct a request issued by the old fallback behavior (including
        # its server-side pending id), then restore the real hook before the
        # FIRST presentation of the signed response. Replay rejection alone
        # must not be what protects the existing victim account.
        helpers = Auth::Config::Hooks::OmniAuthTenant
        allow(helpers).to receive(:handle_missing_tenant_config).and_wrap_original do |original, host, rodauth, request:|
          if host == tenant_host && request.env['omniauth.strategy'].on_request_path?
            request.env['omniauth.strategy'].options[:assertion_consumer_service_url] = "#{tenant_base}/auth/sso/saml/callback"
          else
            original.call(host, rodauth, request: request)
          end
        end
        request = start_login(tenant_base)
        expect(request.acs_url).to eq("#{tenant_base}/auth/sso/saml/callback")
        expect(request.sp_entity_id).to eq(platform_entity_id)
        expect(pending_request_id).to eq(request.id)
        captured_response = answer(request)
        allow(helpers).to receive(:handle_missing_tenant_config).and_call_original

        # An attacker can submit from their own host, regardless of whether
        # the platform IdP origin is admitted by HttpOrigin. A verified custom
        # host with no SAML record of its own has no active SAML route, so
        # the transport refuses to stage the captured response at all: it is
        # never stored, never read, never validated.
        post_callback(captured_response, request.acs_url, origin: tenant_base, expect_staged: false)

        expect(last_response.status).to eq(404)
        expect(last_response.headers['Location']).to be_nil
        expect(last_response.headers['Set-Cookie']).to be_nil
        expect(last_request.env['rack.session'].to_h['account_id']).to be_nil
        expect(last_request.env['rack.session'].to_h['validated_omniauth_domain_id']).to be_nil
        expect(identity_rows).to eq([victim_identity])
        expect(db[:accounts].where(email: email).count).to eq(1)
      ensure
        Onetime::CustomDomain.display_domain_index.remove(tenant_host) rescue nil
        domain.destroy! rescue nil
        org.destroy! rescue nil
        owner.destroy! rescue nil
      end
    end

    it 'refuses an unknown host even when platform fallback is enabled' do
      allow(Onetime.auth_config).to receive(:allow_platform_fallback_for_tenants?).and_return(true)

      post "https://unknown-#{run_id}.saml-platform.example.com/auth/sso/saml"

      expect_refused_before_the_idp(error: 'sso_not_configured')
    end

    it 'refuses an unverified custom domain even when platform fallback is enabled' do
      tenant_host = "unverified-#{run_id}.saml-platform.example.com"
      owner        = Onetime::Customer.new(email: "unverified-owner-#{run_id}@saml-platform.example.com")
      owner.save
      org          = Onetime::Organization.create!("Unverified Org #{run_id}", owner, "unverified-contact-#{run_id}@saml-platform.example.com")
      domain       = Onetime::CustomDomain.new(display_domain: tenant_host, org_id: org.org_id)
      domain.save
      Onetime::CustomDomain.display_domain_index.put(tenant_host, domain.domainid)
      allow(Onetime.auth_config).to receive(:allow_platform_fallback_for_tenants?).and_return(true)

      begin
        post "https://#{tenant_host}/auth/sso/saml"

        expect_refused_before_the_idp(error: 'sso_not_configured')
      ensure
        Onetime::CustomDomain.display_domain_index.remove(tenant_host) rescue nil
        domain.destroy! rescue nil
        org.destroy! rescue nil
        owner.destroy! rescue nil
      end
    end

    # A verified custom domain with an ACTIVE tenant SAML config (own IdP
    # keypair, EntityID and origin) while the platform registration is live.
    # Its ownership is accepted by Colonel override, so the host also proves
    # an email namespace for tenant JIT under the test install's passthrough
    # strategy (#4734, CustomDomain#ownership_proven?).
    def with_override_tenant
      tenant_host = "override-#{run_id}.saml-platform.example.com"
      owner        = Onetime::Customer.new(email: "override-owner-#{run_id}@saml-platform.example.com")
      owner.save
      org          = Onetime::Organization.create!("Override Org #{run_id}", owner, "override-contact-#{run_id}@saml-platform.example.com")
      domain       = Onetime::CustomDomain.new(display_domain: tenant_host, org_id: org.org_id)
      domain.verified             = true
      domain.verified_by_override = true
      domain.save
      Onetime::CustomDomain.display_domain_index.put(tenant_host, domain.domainid)
      tenant_idp = SamlSpec::TestIdp.new(entity_id: "https://override-idp.test/#{run_id}", key: OpenSSL::PKey::RSA.new(2048))
      tenant_sso_url = "https://login.override-idp.test/#{run_id}"
      Onetime::CustomDomain::SsoConfig.create!(
        domain_id: domain.identifier, provider_type: 'saml', display_name: 'Override SAML',
        idp_sso_service_url: tenant_sso_url, idp_entity_id: tenant_idp.entity_id,
        idp_cert: tenant_idp.cert_pem, enabled: true
      )

      yield PlatformSamlSsoSpec::OverrideTenant.new(
        host: tenant_host, base: "https://#{tenant_host}", owner: owner, org: org, domain: domain,
        idp: tenant_idp, sso_url: tenant_sso_url, origin: 'https://login.override-idp.test',
      )
    ensure
      Onetime::CustomDomain::SsoConfig.delete_for_domain!(domain.identifier) rescue nil
      Onetime::CustomDomain.display_domain_index.remove(tenant_host) rescue nil
      domain.destroy! rescue nil
      org.destroy! rescue nil
      owner.destroy! rescue nil
    end

    it 'lets an active tenant SAML config override the live platform config' do
      with_override_tenant do |tenant|
        request = start_login(tenant.base, expected_sso_url: tenant.sso_url)

        expect(request.destination).to eq(tenant.sso_url)
        expect(request.destination).not_to eq(PlatformSamlSsoSpec::SSO_URL)
        expect(request.acs_url).to eq("#{tenant.base}/auth/sso/saml/callback")
      end
    end

    it 'refuses a tenant callback after its config is disabled rather than falling back to the live platform IdP' do
      allow(Onetime.auth_config).to receive(:allow_platform_fallback_for_tenants?).and_return(true)
      with_override_tenant do |tenant|
        request = start_login(tenant.base, expected_sso_url: tenant.sso_url)
        expect(pending_request_id).to eq(request.id)
        # Staged while the record is still active; a disabled record has no
        # active SAML route and a later POST is refused before staging.
        post_callback(answer(request, signer: tenant.idp), request.acs_url, origin: tenant.origin, follow: false)
        completion = URI.join(request.acs_url, last_response.headers['Location']).to_s
        Onetime::CustomDomain::SsoConfig.find_by_domain_id(tenant.domain.identifier).disable!

        [false, true].each do |fallback|
          allow(Onetime.auth_config).to receive(:allow_platform_fallback_for_tenants?).and_return(fallback)
          post_callback(answer(request), request.acs_url, expect_staged: false)
          expect(last_response.status).to eq(403)
          expect(last_response.headers['Location']).to be_nil
        end

        post_callback(answer(request, signer: tenant.idp), request.acs_url, origin: tenant.base, expect_staged: false)
        expect(last_response.status).to eq(404)
        expect(last_response.headers['Location']).to be_nil

        get completion

        expect(last_response.status).to eq(302)
        expect(last_response.headers['Location']).to include('auth_error=sso_not_configured')
        expect(last_request.env['rack.session'].to_h.keys.map(&:to_s))
          .not_to include('omniauth_tenant_domain_id', 'omniauth_tenant_host', 'saml_authn_request_id', 'account_id')
        expect(identity_rows).to be_empty
      end
    end

    # The setup hook runs again on the callback phase, and that run picks the
    # trust anchor: a tenant-signed response must verify against the TENANT
    # certificate and key the identity to the tenant while the platform
    # certificate is live in the same process.
    it 'completes a tenant-signed round trip on the override host keyed to the tenant issuer with an organization join' do
      with_override_tenant do |tenant|
        allow(Auth::Operations::JoinDomainOrganization).to receive(:new).and_call_original
        tenant_issuer = Onetime::SsoProvider::Saml.tenant_issuer(tenant.domain.identifier, tenant.idp.entity_id)

        request = start_login(tenant.base, expected_sso_url: tenant.sso_url)
        expect(last_request.env['rack.session'].to_h['omniauth_tenant_domain_id']).to eq(tenant.domain.identifier)

        # A tenant JIT creation is minted only inside a domain the tenant
        # organization has proven (#4734): the override host itself, whose
        # ownership is accepted by Colonel override (with_override_tenant).
        tenant_email = "override-user-#{run_id}@#{tenant.host}"
        created_emails << tenant_email
        post_callback(answer(request, signer: tenant.idp, address: tenant_email), request.acs_url, origin: tenant.origin)

        expect(last_response.status).to eq(302), last_response.body[0, 300]
        expect(last_response.headers['Location'].to_s).not_to include('auth_error')
        expect(identity_rows).to contain_exactly(include(provider: 'saml', issuer: tenant_issuer, uid: name_id))
        expect(Auth::Operations::JoinDomainOrganization).to have_received(:new)
        customer = Onetime::Customer.find_by_email(tenant_email)
        expect(customer).not_to be_nil
        expect(Onetime::OrganizationMembership.find_by_org_customer(tenant.org.objid, customer.objid)).not_to be_nil
      end
    end

    it 'refuses a platform-signed response on the override host at the issuer gate' do
      with_override_tenant do |tenant|
        refusals = saml_refusals
        created_emails << email
        request = start_login(tenant.base, expected_sso_url: tenant.sso_url)

        # Use an admitted tenant origin to exercise the issuer check behind
        # HttpOrigin; the platform origin itself is now refused on this host.
        post_callback(answer(request), request.acs_url, origin: tenant.origin)

        expect_refused
        expect(refusals.map { |fields| fields[:reason] }).to eq(['invalid_ticket'])
        expect(refusals.first[:detail]).to match(/issuer/i)
      end
    end

    # The issuer gate refuses the honest platform Issuer above; this one names
    # the tenant EntityID so only the certificate check is left to refuse it.
    # The gem checks the Issuer before the signature, so "Fingerprint mismatch"
    # is reachable only once issuer, InResponseTo and audience all match.
    it 'refuses a response naming the tenant EntityID but signed by the live platform key at the certificate check' do
      with_override_tenant do |tenant|
        refusals = saml_refusals
        forged   = SamlSpec::TestIdp.new(entity_id: tenant.idp.entity_id, key: idp.key, cert: idp.cert)
        created_emails << email
        request = start_login(tenant.base, expected_sso_url: tenant.sso_url)

        post_callback(answer(request, signer: forged), request.acs_url, origin: tenant.origin)

        expect_refused
        expect(refusals.map { |fields| fields[:reason] }).to eq(['invalid_ticket'])
        expect(refusals.first[:detail]).to match(/Fingerprint mismatch/)
      end
    end
  end

  # ── callback: an existing account that has a password ────────────────────

  describe 'callback for an existing account that has a password' do
    it 'ends on the linking page, which answers only in the browser that signed in', :aggregate_failures do
      allow(Onetime.auth_config).to receive(:trust_email_for_linking?).and_return(false)
      created_emails << email
      account_id = seed_account_with_password(email)

      # The cross-site POST is staged without the session cookie, and the GET
      # that follows it runs in the session that started the sign-in. That is
      # the session the linking page is minted for.
      request = start_login
      post_callback(answer(request), request.acs_url)
      expect(last_response.status).to eq(302)
      token = last_response.headers['Location'].to_s.split('/link-sso/').last.to_s
      expect(token).not_to be_empty

      header 'Accept', 'application/json'
      get "#{platform_base}/auth/link-sso/#{token}"
      expect(last_response.status).to eq(200), last_response.body
      expect(JSON.parse(last_response.body)['provider']).to eq('saml')

      another = Rack::Test::Session.new(Rack::MockSession.new(app))
      another.get "#{platform_base}/auth/link-sso/#{token}", {}, { 'HTTP_ACCEPT' => 'application/json' }
      expect(another.last_response.status).to eq(404)

      get "#{platform_base}/auth", {}, { 'HTTP_ACCEPT' => 'application/json' }
      csrf = last_response.headers['X-CSRF-Token']
      header 'Content-Type', 'application/json'
      header 'X-CSRF-Token', csrf
      post "#{platform_base}/auth/link-sso",
        JSON.generate(token: token, password: AuthTestConstants::TEST_PASSWORD, shrimp: csrf)
      expect(last_response.status).to eq(200), last_response.body
      expect(identities.where(uid: name_id).get(:account_id)).to eq(account_id)
    ensure
      header 'Content-Type', nil
      header 'X-CSRF-Token', nil
    end
  end

  # ── callback: identity keying ─────────────────────────────────────────────

  describe 'callback with a signed response from the platform IdP' do
    it 'keys the identity on (route, BARE IdP EntityID, NameID)' do
      sign_in

      expect(last_response.status).to eq(302), last_response.body[0, 300]
      expect(last_response.headers['Location'].to_s).not_to include('auth_error')

      rows = identity_rows
      expect(rows.size).to eq(1)
      expect(rows.first).to include(provider: 'saml', issuer: entity_id, uid: name_id)
      expect(rows.first[:issuer]).not_to eq('')
      expect(rows.first[:issuer]).not_to include(Onetime::SsoProvider::Saml::TENANT_ISSUER_SEPARATOR)
      expect(db[:accounts].where(id: rows.first[:account_id]).first[:email]).to eq(email)
    end

    # #4466: the SAML sign-in reaches login_session through rodauth-omniauth's
    # login("omniauth"), and the app's clear_session (session.destroy) ends
    # the id the request phase ran on.
    it 'signs in under a new session id and ends the one the request phase used', :aggregate_failures do
      store   = Onetime::Operations::Sessions::Store
      codec   = Onetime::Session::Codec.from_config
      created_emails << email
      request = start_login
      old_sid = rack_mock_session.cookie_jar['onetime.session']
      expect(old_sid).not_to be_nil
      expect(store.find_key(Familia.dbclient, old_sid)).not_to be_nil

      post_callback(answer(request), request.acs_url)
      expect(last_response.headers['Location'].to_s).not_to include('auth_error')

      new_sid = rack_mock_session.cookie_jar['onetime.session']
      expect(new_sid).not_to be_nil
      expect(new_sid).not_to eq(old_sid)
      expect(store.find_key(Familia.dbclient, old_sid)).to be_nil
      expect(Onetime::Session::Ended.ended?(old_sid)).to be(true)

      account_id = db[:accounts].where(email: email).get(:id)
      blob       = store.load_data(Familia.dbclient, store.find_key(Familia.dbclient, new_sid), codec: codec)
      expect(blob).to include('authenticated' => true, 'account_id' => account_id)

      status_for = lambda do |sid|
        other = Rack::Test::Session.new(Rack::MockSession.new(app))
        other.set_cookie("onetime.session=#{sid}", URI(platform_base))
        other.get "#{platform_base}/api/account/", {}, { 'HTTP_ACCEPT' => 'application/json' }
        other.last_response.status
      end
      expect(status_for.call(new_sid)).to eq(200)
      expect(status_for.call(old_sid)).to eq(401)
    end

    it 'signs the same user in again through the same identity' do
      sign_in
      clear_cookies
      sign_in

      expect(last_response.headers['Location'].to_s).not_to include('auth_error')
      expect(identity_rows.size).to eq(1)
    end

    # The reverse direction of the tenant scoping: a tenant that configured
    # the platform's EntityID has rows keyed "<domain>|<EntityID>". A platform
    # login must neither match nor rewrite such a row.
    it 'does not match a tenant row that names the same EntityID and NameID' do
      tenant_email = "tenant-victim-#{run_id}@saml-platform.example.com"
      created_emails << tenant_email
      tenant_account = db[:accounts].insert(email: tenant_email, status_id: 2)
      tenant_key     = Onetime::SsoProvider::Saml.tenant_issuer("cd_tenant_#{run_id}", entity_id)
      identities.insert(account_id: tenant_account, provider: 'saml', issuer: tenant_key, uid: name_id)

      sign_in

      expect(last_response.headers['Location'].to_s).not_to include('auth_error')
      rows = identity_rows
      expect(rows.map { |row| row[:issuer] }).to contain_exactly(tenant_key, entity_id)
      expect(rows.find { |row| row[:issuer] == tenant_key }[:account_id]).to eq(tenant_account)
      expect(rows.find { |row| row[:issuer] == entity_id }[:account_id]).not_to eq(tenant_account)
      expect(last_request.env['rack.session'].to_h['account_id']).not_to eq(tenant_account)
    end

    it 'never writes a sentinel-issuer row' do
      sign_in

      expect(identities.where(uid: name_id, issuer: '').count).to eq(0)
    end
  end

  # ── callback: refusals ────────────────────────────────────────────────────

  describe 'refusals on the platform surface' do
    it 'refuses a response with no pending AuthnRequest (IdP-initiated SSO)' do
      created_emails << email
      post_callback(idp.response(
        in_response_to: nil,
        acs_url: platform_acs,
        audience: platform_entity_id,
        name_id: name_id, attributes: { 'email' => [email] }
      ))

      expect_refused
    end

    it 'refuses a response from an IdP with another EntityID, even one signed by the platform key' do
      other = SamlSpec::TestIdp.new(entity_id: 'https://other-idp.test/saml/metadata', key: idp.key, cert: idp.cert)
      sign_in(signer: other)

      expect_refused
    end

    it 'refuses a response signed by another key' do
      impostor = SamlSpec::TestIdp.new(entity_id: entity_id, key: OpenSSL::PKey::RSA.new(2048))
      sign_in(signer: impostor)

      expect_refused
    end

    it 'refuses an RSA-SHA1 signed response' do
      sign_in(signature_method: XMLSecurity::Document::RSA_SHA1)

      expect_refused
    end

    it 'refuses a second presentation of the same assertion' do
      created_emails << email
      assertion_id = "_#{SecureRandom.uuid}"

      post_callback(answer(start_login, assertion_id: assertion_id))
      expect(last_response.headers['Location'].to_s).not_to include('auth_error')

      clear_cookies
      post_callback(answer(start_login, assertion_id: assertion_id))

      expect(last_response.headers['Location'].to_s).to include('auth_error=sso_failed')
      expect(identity_rows.size).to eq(1)
    end

    it 'refuses a second answer to an already-consumed AuthnRequest' do
      created_emails << email
      request = start_login

      post_callback(answer(request))
      expect(last_response.headers['Location'].to_s).not_to include('auth_error')

      post_callback(answer(request))

      expect(last_response.headers['Location'].to_s).to include('auth_error=sso_failed')
      expect(identity_rows.size).to eq(1)
    end

    # The binding must be in the SIGNED assertion: a valid signed assertion
    # whose SubjectConfirmationData carries no InResponseTo, rewrapped in a
    # Response naming this session's pending request id, passes ruby-saml.
    it 'refuses an unclaimed signed assertion rewrapped to name the pending request' do
      sign_in(subject_confirmations: [nil])

      expect_refused
    end

    # omniauth runs the callback phase for any method. A cross-site GET (an
    # <img> on any page the user visits mid-login) must not consume the
    # pending id, or the IdP's real POST is refused.
    it 'does not let a GET to the callback path burn the pending request' do
      created_emails << email
      request = start_login

      get platform_acs
      expect(last_response.status).to eq(302)
      expect(last_response.headers['Location'].to_s).to include('auth_error=sso_failed')

      post_callback(answer(request))

      expect(last_response.headers['Location'].to_s).not_to include('auth_error')
      expect(identity_rows.size).to eq(1)
    end
  end

  # ==========================================================================
  # Proxy shapes (#4223)
  # ==========================================================================
  #
  # See KNOWN LIMIT in the file header: the platform host of this lane is
  # the IP-literal site.host, Rack::DetectHost accepts no IP literal, and so
  # a Host-rewriting proxy in front of the PLATFORM host cannot be expressed
  # here. The first example pins the mechanism, so a change that makes the
  # platform host detectable fails it and points back at that note.
  #
  # What can be expressed is the proxy in front of a TENANT whose origin
  # target is the platform host. The raw Host then names the platform, and
  # platform SAML must still answer as it does for the tenant.
  describe 'behind a Host-rewriting proxy' do
    include_context 'domains enabled'

    let(:platform_authority) { URI.parse(platform_base).authority }

    it 'does not rewrite a request for the platform host, which is why the proxied platform shape is not covered' do
      get "#{platform_base}/auth/sso/saml/metadata"

      # Step 3 of KNOWN LIMIT: no detected host for an IP literal.
      expect(last_request.env[Rack::DetectHost.result_field_name]).to be_nil,
        'The platform host is now detectable. The KNOWN LIMIT note in this file header no longer ' \
        'holds: add the Host-rewriting-proxy rows for the platform host and remove the note.'
      # Step 4: nothing to rewrite to, with the setting on as well.
      expect_host_rewrite(platform_authority, rewritten: false)

      # The same from the proxy side: the platform host in X-Forwarded-Host
      # is dropped, so the request resolves on its Host and never becomes a
      # request for the platform.
      header 'X-Forwarded-Host', platform_authority
      get 'https://origin-target.internal/auth/sso/saml/metadata'
      expect(last_request.env[Rack::DetectHost.result_field_name]).to eq('origin-target.internal')
      expect(Onetime::SsoProvider::Saml.platform_host?(last_request.env['onetime.display_domain'])).to be(false)
    ensure
      header 'X-Forwarded-Host', nil
    end

    it 'refuses platform SAML for a tenant in X-Forwarded-Host when the origin target is the platform host' do
      tenant_host = "proxied-#{run_id}.saml-platform.example.com"
      owner       = Onetime::Customer.new(email: "proxied-owner-#{run_id}@saml-platform.example.com")
      owner.save
      org         = Onetime::Organization.create!("Proxied Org #{run_id}", owner, "proxied-contact-#{run_id}@saml-platform.example.com")
      domain      = Onetime::CustomDomain.new(display_domain: tenant_host, org_id: org.org_id)
      domain.verified = true
      domain.save
      Onetime::CustomDomain.display_domain_index.put(tenant_host, domain.domainid)
      allow(Onetime.auth_config).to receive(:allow_platform_fallback_for_tenants?).and_return(true)

      # What the layers below the rewrite received: the tenant, classified
      # :custom, with Rack's host following the setting.
      expect_proxied_tenant = lambda do
        env = last_request.env
        expect(env['onetime.domain_strategy']).to eq(:custom)
        expect(env['onetime.display_domain']).to eq(tenant_host)
        expect_host_rewrite(platform_authority, rewritten: rewrite_on)
        expect(Rack::Request.new(env).host).to eq(rewrite_on ? tenant_host : URI.parse(platform_base).host)
      end

      begin
        header 'X-Forwarded-Host', tenant_host

        post "#{platform_base}/auth/sso/saml"
        expect_proxied_tenant.call
        expect(last_response.status).to eq(302), "#{last_response.status} #{last_response.body[0, 200]}"
        expect(last_response.headers['Location'].to_s).to include('auth_error=sso_not_configured')
        expect(last_response.headers['Location'].to_s).not_to include('SAMLRequest')
        expect(pending_request_id).to be_nil

        get "#{platform_base}/auth/sso/saml/metadata"
        expect_proxied_tenant.call
        expect(last_response.headers['Location'].to_s).to include('auth_error=sso_not_configured')
        expect(last_response.body).not_to include('EntityDescriptor')

        header 'Origin', 'https://login.platform-idp.test'
        post "#{platform_base}/auth/sso/saml/callback", { 'SAMLResponse' => 'untrusted-response' }
        expect_proxied_tenant.call
        expect(last_response.status).to eq(403)
        expect(last_response.headers['Location']).to be_nil
        expect(identity_rows).to be_empty
      ensure
        header 'Origin', nil
        header 'X-Forwarded-Host', nil
        Onetime::CustomDomain.display_domain_index.remove(tenant_host) rescue nil
        domain.destroy! rescue nil
        org.destroy! rescue nil
        owner.destroy! rescue nil
      end
    end
  end
end

# :full_auth_mode is explicit, as in integration/full_mfa: the directory-derived
# tag (spec/spec_helper.rb) matches only /integration/full/, and that tag is
# what installs the full-mode suite database and MockAuthConfig before boot.
RSpec.describe 'Platform SAML SSO', :full_auth_mode, :shared_db_state, type: :integration,
  lane_env: { 'ORGS_SSO_ENABLED' => 'true', 'SAML_ENABLED' => 'true', 'SAML_IDP_ENTITY_ID' => PlatformSamlSsoSpec::ENTITY_ID } do
  # Every example with the setting off (the default) and on. The outcomes
  # are the same: platform SAML keys on the display domain and the pinned
  # ACS, not on Rack's host.
  [false, true].each do |rewrite|
    context "with public_host_rewrite #{rewrite ? 'on' : 'off'}" do
      let(:rewrite_on) { rewrite }

      include_context 'public host rewrite setting'
      include_examples 'platform SAML SSO'
    end
  end
end
