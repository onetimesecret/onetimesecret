# apps/web/auth/spec/integration/full/tenant_saml_sso_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration (full Rack stack, real Rodauth, real Onetime::Session::RackStore)
# =============================================================================
#
# Tenant SAML SSO end to end (#4450).
#
# Drives the REAL OmniAuth::Strategies::RequestBoundSAML — not OmniAuth
# test_mode — through rodauth-omniauth on a tenant custom domain:
#
#   POST /auth/sso/saml            tenant hook injects the domain's IdP trio
#                                  and per-request SP identifiers; the strategy
#                                  redirects to the IdP with an AuthnRequest
#   POST /auth/sso/saml/callback   a REAL signed response (SamlSpec::TestIdp)
#                                  answering that AuthnRequest
#
# and asserts what the whole feature exists to guarantee:
#
#   1. the identity row is keyed (route, "<domain_id>|<idp_entity_id>", uid)
#      — the issuer column holds the TENANT's IdP EntityID scoped to the
#      domain that pinned the certificate (Onetime::SsoProvider::Saml
#      .tenant_issuer), never '' and never our own SP EntityID;
#   2. two tenants whose IdPs assert the SAME NameID get two identities and
#      two accounts (no cross-tenant collapse);
#   3. a response signed by tenant A's IdP is refused on tenant B, whether it
#      names A's EntityID honestly or forges B's — and tenant B CONFIGURING
#      A's EntityID with B's own certificate cannot reach A's identities;
#   4. the SP metadata served on a tenant host names that tenant's identifiers,
#      and a host with no resolvable tenant config emits none.
#
# The route exists because ORGS_SSO_ENABLED=true registers the saml
# PLACEHOLDER (blank trust anchors) at boot; no platform SAML_* var is set in
# any lane, so every usable value below came from the tenant record.
#
# REQUIREMENTS:
# - Valkey on 2163, AUTHENTICATION_MODE=full, ORGS_SSO_ENABLED=true
#
# RUN:
#   tests/lanes/run full-sqlite --only apps/web/auth/spec/integration/full/tenant_saml_sso_spec.rb
#
# =============================================================================

require_relative '../../spec_helper'
require_relative '../../support/external_https_browser'
require_relative '../../../../../../spec/support/saml/test_idp'

require 'base64'
require 'zlib'
require 'climate_control'

# Namespaced: a constant assigned inside an RSpec.describe block lands on
# Object, and other specs in this lane already define a top-level `Tenant`.
module TenantSamlSsoSpec
  Tenant       = Struct.new(:host, :org, :owner, :domain, :idp, :sso_url, keyword_init: true)
  AuthnRequest = Struct.new(:id, :acs_url, :sp_entity_id, :destination, keyword_init: true)
end

# :shared_db_state — fixtures are built per example under unique ids and torn
# down in `after`; see tenant_sso_proxy_host_spec.rb for why the per-example
# Valkey flush cannot be relied on to run before `let!`.
RSpec.describe 'Tenant SAML SSO', :shared_db_state, type: :integration do
  include Rack::Test::Methods

  include_context 'domains enabled'

  before(:all) { boot_onetime_app }

  let(:db) { Auth::Database.connection }
  let(:identities) { db[:account_identities] }
  let(:run_id) { SecureRandom.hex(6) }

  # A tenant: organization + verified custom domain + saml SsoConfig
  # pointing at its OWN IdP (own keypair, own EntityID, own origin).
  def build_tenant(label)
    host  = "secrets-#{label}-#{run_id}.saml-tenant.example.com"
    owner = Onetime::Customer.new(email: "owner-#{label}-#{run_id}@saml-tenant.example.com")
    owner.save
    org = Onetime::Organization.create!("SAML Org #{label} #{run_id}", owner, "contact-#{label}-#{run_id}@saml-tenant.example.com")

    domain          = Onetime::CustomDomain.new(display_domain: host, org_id: org.org_id)
    # Verified: Auth::PublicHost only roots auth URLs (and so the SAML
    # ACS / SP EntityID) on a domain whose ownership is accepted. By Colonel
    # override, so the host also proves its email namespace for tenant JIT
    # under the test install's passthrough strategy (#4734,
    # CustomDomain#ownership_proven?).
    domain.verified             = true
    domain.verified_by_override = true
    domain.save
    Onetime::CustomDomain.display_domain_index.put(host, domain.domainid)

    idp     = SamlSpec::TestIdp.new(
      entity_id: "https://idp-#{label}.example.net/saml/metadata/#{run_id}",
      key: OpenSSL::PKey::RSA.new(2048),
    )
    sso_url = "https://login.idp-#{label}.example.net/saml/sso"

    Onetime::CustomDomain::SsoConfig.create!(
      domain_id: domain.identifier,
      provider_type: 'saml',
      display_name: "SAML #{label}",
      idp_sso_service_url: sso_url,
      idp_entity_id: idp.entity_id,
      idp_cert: idp.cert_pem,
      enabled: true,
    )

    TenantSamlSsoSpec::Tenant.new(host: host, org: org, owner: owner, domain: domain, idp: idp, sso_url: sso_url)
  end

  let!(:tenant_a) { build_tenant('a') }
  let!(:tenant_b) { build_tenant('b') }

  let(:created_emails) { [] }

  before do
    unless Onetime.auth_config.orgs_sso_enabled?
      skip 'ORGS_SSO_ENABLED not set at boot — /auth/sso/* routes are not registered'
    end
  end

  # Teardown in foreign-key order (#4539). A completed sign-in writes
  # active-session, audit-log and activity rows that reference the account
  # and do not cascade (migrations/001_initial.rb), so a bare `accounts`
  # delete raises on SQLite. AuthAccountFactory#cleanup_account walks
  # RODAUTH_TABLES in dependency order; it swallows per-table errors, so the
  # row count is checked afterwards. A cleanup error is a real problem and is
  # allowed to surface rather than leave stray rows in the shared in-memory
  # DB and a Customer in the shared test Valkey.
  after do
    created_emails.each do |email|
      db[:accounts].where(email: email).select_map(:id).each do |account_id|
        identities.where(account_id: account_id).delete
        cleanup_account(db: db, account_id: account_id)
      end
      remaining = db[:accounts].where(email: email).count
      raise "[tenant_saml_sso_spec] cleanup left #{remaining} accounts row(s) for #{OT::Utils.obscure_email(email)}" if remaining.positive?

      Onetime::Customer.find_by_email(email)&.destroy!
    end

    [tenant_a, tenant_b].each do |tenant|
      Onetime::CustomDomain::SsoConfig.delete_for_domain!(tenant.domain.identifier) rescue nil
      Onetime::CustomDomain.display_domain_index.remove(tenant.host) rescue nil
      tenant.domain&.destroy! rescue nil
      tenant.org&.destroy! rescue nil
      tenant.owner&.destroy! rescue nil
    end
  end

  # ── flow helpers ──────────────────────────────────────────────────────────

  # How a flow request names the tenant: its host in Host. The proxy group
  # at the end of the file replaces this with the shape a Host-rewriting
  # proxy sends.
  def address(tenant)
    header 'Host', tenant.host
  end

  # The peer the IdP's cross-site POST arrives from: a public address of this
  # example's own.
  let(:callback_peer) { "2001:db8:#{run_id.scan(/.{4}/).join(':')}::1" }

  # Request phase on the tenant's host. Returns what the SP actually asked the
  # IdP for — the response below answers THAT, the way a real IdP would.
  def start_login(tenant)
    address(tenant)
    post '/auth/sso/saml'

    expect(last_response.status).to eq(302), "request phase: #{last_response.status} #{last_response.body[0, 200]}"
    location = last_response.headers['Location'].to_s
    expect(location).to start_with("#{tenant.sso_url}?"), "expected a redirect to the tenant IdP, got #{location}"

    query = Rack::Utils.parse_query(URI.parse(location).query)
    xml   = Zlib::Inflate.new(-Zlib::MAX_WBITS).inflate(Base64.decode64(query.fetch('SAMLRequest')))

    TenantSamlSsoSpec::AuthnRequest.new(
      id: xml[/<samlp:AuthnRequest[^>]*\sID=['"]([^'"]+)['"]/, 1],
      acs_url: xml[/AssertionConsumerServiceURL=['"]([^'"]+)['"]/, 1],
      sp_entity_id: xml[%r{<saml:Issuer[^>]*>([^<]+)</saml:Issuer>}, 1],
      destination: xml[/Destination=['"]([^'"]+)['"]/, 1],
    )
  end

  # Callback phase: the HTTP-POST binding, as the IdP's auto-submitting form
  # delivers it — a cross-site POST carrying the IdP's Origin. On the
  # successful path the transport MUST stage it — 303 to the handle, no
  # cookie written — before the browser completes with a GET; that contract
  # is asserted here so this suite cannot pass without the staging
  # middleware. Examples that send a POST the stack is expected to refuse
  # pass expect_staged: false and assert on the POST themselves. follow:
  # false stops after staging so an example can act between staging and
  # completion.
  def post_callback(tenant, saml_response, origin: URI.join(tenant.sso_url, '/').to_s.chomp('/'), expect_staged: true, follow: true)
    address(tenant)
    header 'Origin', origin
    post '/auth/sso/saml/callback', { 'SAMLResponse' => saml_response }, { 'REMOTE_ADDR' => callback_peer }
    return unless expect_staged

    expect(last_response.status).to eq(303), "staging: #{last_response.status} #{last_response.body[0, 200]}"
    expect(last_response.headers['Location'].to_s).to include('saml_handle=')
    expect(last_response.headers['Set-Cookie']).to be_nil
    return unless follow

    header 'Origin', nil
    # This suite supplies Host separately from Rack::Test's request URI.
    # Keep that convention on the staged GET so its cookie jar is unchanged.
    get last_response.headers['Location']
  ensure
    header 'Origin', nil
  end

  def sign_in(tenant, name_id:, email:, idp: tenant.idp, **overrides)
    created_emails << email
    request = start_login(tenant)
    post_callback(tenant, idp.response(
      in_response_to: request.id, acs_url: request.acs_url, audience: request.sp_entity_id,
      name_id: name_id, attributes: { 'email' => [email] }, **overrides
    ))
  end

  def identity_rows(uid)
    identities.where(uid: uid).all
  end

  # Corrupt one of tenant A's AAD-bound trust anchors by copying tenant B's
  # ciphertext for the same field into A's record (the swap
  # try/unit/models/custom_domain/sso_config_saml_try.rb proves unreadable).
  def swap_trust_anchor_from_b_into_a(field)
    config_a = Onetime::CustomDomain::SsoConfig.find_by_domain_id(tenant_a.domain.identifier)
    config_b = Onetime::CustomDomain::SsoConfig.find_by_domain_id(tenant_b.domain.identifier)
    Familia.dbclient.hset(config_a.dbkey, field.to_s, Familia.dbclient.hget(config_b.dbkey, field.to_s))
  end

  def audit_events
    events = []
    allow(Auth::Logging).to receive(:log_auth_event).and_wrap_original do |original, event, **fields|
      events << [event, fields]
      original.call(event, **fields)
    end
    events
  end

  # The issuer a tenant's identity rows carry: the IdP EntityID scoped to the
  # domain (see Onetime::SsoProvider::Saml.tenant_issuer).
  def tenant_issuer(tenant)
    Onetime::SsoProvider::Saml.tenant_issuer(tenant.domain.identifier, tenant.idp.entity_id)
  end

  # ── request phase ─────────────────────────────────────────────────────────

  describe 'request phase on a tenant domain' do
    it 'sends the tenant IdP an AuthnRequest naming per-request SP identifiers on the PUBLIC host' do
      request = start_login(tenant_a)

      expect(request.id).not_to be_nil
      expect(request.destination).to eq(tenant_a.sso_url)
      expect(request.acs_url).to eq("http://#{tenant_a.host}/auth/sso/saml/callback")
      expect(request.sp_entity_id).to eq("http://#{tenant_a.host}/auth/sso/saml/metadata")
    end

    it 'follows a Host-rewriting proxy: identifiers name the tenant domain, not the origin target' do
      header 'Host', canonical_host
      header 'X-Forwarded-Host', tenant_a.host
      post '/auth/sso/saml'
      header 'X-Forwarded-Host', nil

      xml = Zlib::Inflate.new(-Zlib::MAX_WBITS).inflate(
        Base64.decode64(Rack::Utils.parse_query(URI.parse(last_response.headers['Location']).query).fetch('SAMLRequest')),
      )

      expect(xml).to include("#{tenant_a.host}/auth/sso/saml/callback")
      expect(xml).not_to include(canonical_host)
    end

    it 'refuses (never redirects to an IdP) when the stored certificate has expired' do
      config          = Onetime::CustomDomain::SsoConfig.find_by_domain_id(tenant_a.domain.identifier)
      config.idp_cert = SamlSpec::TestIdp.new(cert_not_after: Time.now - 60).cert_pem
      config.commit_fields

      header 'Host', tenant_a.host
      post '/auth/sso/saml'

      expect(last_response.status).to eq(302)
      expect(last_response.headers['Location']).to include('auth_error=sso_config_unusable')
      expect(last_response.headers['Location']).not_to include('SAMLRequest')
    end

    # The joined path the model tryout and the stubbed hook spec each pin one
    # half of: build_saml_options wraps a reveal failure into Onetime::Problem
    # and inject_tenant_credentials rescues ONLY that into the
    # sso_config_unusable refusal. A regression in either half would 500 here
    # instead, and the expired-certificate case above (ArgumentError, not a
    # reveal failure) would stay green.
    %i[idp_cert idp_entity_id].each do |field|
      it "refuses, with an audit event, when the stored #{field} cannot be decrypted" do
        events = audit_events
        # A pending flow first, so the session-cleanup assertion below has
        # something to clear: the refusal must drop the markers AND the
        # parked AuthnRequest id (see the repaired-record block further down).
        start_login(tenant_a)
        swap_trust_anchor_from_b_into_a(field)

        header 'Host', tenant_a.host
        post '/auth/sso/saml'

        expect(last_response.status).to eq(302)
        expect(last_response.headers['Location']).to include('auth_error=sso_config_unusable')
        expect(last_response.headers['Location']).not_to include('SAMLRequest')
        expect(last_request.env['rack.session'].to_h.keys.map(&:to_s))
          .not_to include('omniauth_tenant_domain_id', 'saml_authn_request_id')

        unusable = events.find { |event, _| event == :omniauth_tenant_config_unusable }
        expect(unusable).not_to be_nil
        expect(unusable.last).to include(level: :error, provider_type: 'saml', domain_id: tenant_a.domain.identifier)
        expect(unusable.last[:error]).to include('unreadable')
        expect(unusable.last.values).to all(be_a(String).or(be_a(Symbol)))
      end
    end
  end

  # ── the domain moves to another organization ──────────────────────────────

  describe 'after an operator transfers the domain to another organization' do
    let(:name_id) { "nameid-moved-#{run_id}" }
    let(:email) { "member-moved-#{run_id}@#{tenant_a.host}" }

    def transfer(to_org)
      result = Onetime::Operations::Domains::Transfer.new(
        domain: Onetime::CustomDomain.find_by_identifier(tenant_a.domain.identifier),
        to_org: to_org,
        actor: 'ur1colonelpub',
        dry_run: false,
      ).call
      expect(result.status).to eq(:transferred)
    end

    def configure_sso(idp)
      Onetime::CustomDomain::SsoConfig.create!(
        domain_id: tenant_a.domain.identifier, provider_type: 'saml', idp_sso_service_url: tenant_a.sso_url,
        idp_entity_id: idp.entity_id, idp_cert: idp.cert_pem, enabled: true,
      )
    end

    def moved_issuer(generation)
      Onetime::SsoProvider::Saml.tenant_issuer(tenant_a.domain.identifier, tenant_a.idp.entity_id, generation: generation)
    end

    def session_status
      address(tenant_a)
      header 'Accept', 'application/json'
      get '/auth/account'
      last_response.status
    ensure
      header 'Accept', nil
    end

    it 'does not resolve the former identities when the new organization names the same EntityID' do
      sign_in(tenant_a, name_id: name_id, email: email)
      former_row = identity_rows(name_id).fetch(0)
      expect(former_row[:issuer]).to eq(moved_issuer(0))

      transfer(tenant_b.org)
      impostor = SamlSpec::TestIdp.new(entity_id: tenant_a.idp.entity_id, key: tenant_b.idp.key, cert: tenant_b.idp.cert)
      configure_sso(impostor)
      clear_cookies
      sign_in(tenant_a, name_id: name_id, email: "other-moved-#{run_id}@#{tenant_a.host}", idp: impostor)

      expect(last_response.location).not_to include('auth_error')
      rows = identity_rows(name_id)
      expect(rows.map { |row| row[:issuer] }).to contain_exactly(moved_issuer(0), moved_issuer(1))
      expect(last_request.env['rack.session'].to_h['account_id']).not_to eq(former_row[:account_id])
      expect(identities.where(id: former_row[:id]).first).to eq(former_row)
    end

    it 'does not match them again when the domain comes back to the first organization' do
      sign_in(tenant_a, name_id: name_id, email: email)
      transfer(tenant_b.org)
      transfer(tenant_a.org)
      configure_sso(tenant_a.idp)
      clear_cookies
      sign_in(tenant_a, name_id: name_id, email: email)

      # The address has an account, and an address does not link an identity.
      expect(last_response.location).to include('auth_error')
      expect(identity_rows(name_id).map { |row| row[:issuer] }).to eq([moved_issuer(0)])
    end

    it 'removes the SSO config and ends the sessions SSO opened on the domain' do
      sign_in(tenant_a, name_id: name_id, email: email)
      expect(session_status).to eq(200)

      transfer(tenant_b.org)

      expect(Onetime::CustomDomain::SsoConfig.find_by_domain_id(tenant_a.domain.identifier)).to be_nil
      expect(session_status).to eq(401)
      post '/auth/sso/saml'
      expect(last_response.headers['Location'].to_s).not_to include('SAMLRequest')
    end

    it 'refuses a sign-in that was in progress, and joins nobody to the new organization' do
      created_emails << email
      request = start_login(tenant_a)
      post_callback(tenant_a, tenant_a.idp.response(
        in_response_to: request.id, acs_url: request.acs_url, audience: request.sp_entity_id,
        name_id: name_id, attributes: { 'email' => [email] }
      ), follow: false)
      completion = last_response.location
      transfer(tenant_b.org)
      get completion

      expect(identity_rows(name_id)).to be_empty
      expect(db[:accounts].where(email: email).count).to eq(0)
    end

    it 'accepts the next request of a session SSO opened since the transfer' do
      transfer(tenant_b.org)
      configure_sso(tenant_a.idp)
      sign_in(tenant_a, name_id: name_id, email: email)

      expect(identity_rows(name_id).map { |row| row[:issuer] }).to eq([moved_issuer(1)])
      expect(session_status).to eq(200)
    end

    # The callback has passed its check of the domain when these run.
    context 'when the domain moves after the callback was validated' do
      def transfer_after_validation
        allow(Auth::Config::Hooks::OmniAuthTenant).to receive(:enforce_tenant_email_domain!).and_wrap_original do |original, *args, **kwargs|
          original.call(*args, **kwargs)
          transfer(tenant_b.org)
        end
      end

      it 'creates no account in the new organization' do
        transfer_after_validation
        sign_in(tenant_a, name_id: name_id, email: email)

        expect(last_response.location).to include('auth_error')
        expect(db[:accounts].where(email: email).count).to eq(0)
        expect(identity_rows(name_id)).to be_empty
      end

      it 'joins no returning member to the new organization, and ends the session' do
        sign_in(tenant_a, name_id: name_id, email: email)
        clear_cookies
        transfer_after_validation
        sign_in(tenant_a, name_id: name_id, email: email)

        expect(tenant_b.org.member?(Onetime::Customer.find_by_email(email))).to be(false)
        expect(session_status).to eq(401)
      end
    end

    # The request reads the domain record first and the SSO config later.
    it 'refuses a callback whose domain moved after the request read its record' do
      created_emails << email
      request = start_login(tenant_a)
      moved   = false
      allow(Auth::Config::Hooks::OmniAuthTenant).to receive(:inject_tenant_credentials).and_wrap_original do |original, *args|
        original.call(*args)
        transfer(tenant_b.org) unless moved
        moved = true
      end
      post_callback(tenant_a, tenant_a.idp.response(
        in_response_to: request.id, acs_url: request.acs_url, audience: request.sp_entity_id,
        name_id: name_id, attributes: { 'email' => [email] }
      ))

      expect(moved).to be(true)
      expect(last_response.status).to eq(403)
      expect(identity_rows(name_id)).to be_empty
      expect(tenant_b.org.member_count).to eq(1)
    end
  end

  # ── callback: identity keying ─────────────────────────────────────────────

  describe 'callback with a signed response from the tenant IdP' do
    let(:name_id) { "nameid-#{run_id}" }
    # Each at its tenant's own proven domain: tenant SSO creates accounts
    # only for addresses inside one (#4734).
    let(:email_a) { "user-a-#{run_id}@#{tenant_a.host}" }
    let(:email_b) { "user-b-#{run_id}@#{tenant_b.host}" }

    [nil, 'true'].each do |flag|
      it "handles a real native-tenant null-origin callback with operator flag #{flag.inspect}" do
        ClimateControl.modify(SAML_ALLOW_NULL_ORIGIN: flag) do
          created_emails << email_a
          request = start_login(tenant_a)
          response = tenant_a.idp.response(
            in_response_to: request.id, acs_url: request.acs_url, audience: request.sp_entity_id,
            name_id: name_id, attributes: { 'email' => [email_a] },
          )
          post_callback(tenant_a, response, origin: 'null', expect_staged: flag == 'true')

          if flag == 'true'
            expect(last_response.status).to eq(302), last_response.body[0, 300]
            expect(last_response.headers['Location'].to_s).not_to include('auth_error')
            expect(identity_rows(name_id).size).to eq(1)
          else
            expect(last_response.status).to eq(403)
            expect(identity_rows(name_id)).to be_empty
            expect(db[:accounts].where(email: email_a).count).to eq(0)
          end
        end
      end
    end

    it 'keys the identity on (route, domain-scoped IdP EntityID, NameID)' do
      sign_in(tenant_a, name_id: name_id, email: email_a)

      expect(last_response.status).to eq(302), last_response.body[0, 300]
      expect(last_response.headers['Location'].to_s).not_to include('auth_error')

      rows = identity_rows(name_id)
      expect(rows.size).to eq(1)
      expect(rows.first).to include(provider: 'saml', issuer: tenant_issuer(tenant_a), uid: name_id)
      expect(rows.first[:issuer]).to eq("#{tenant_a.domain.identifier}|#{tenant_a.idp.entity_id}")

      account = db[:accounts].where(id: rows.first[:account_id]).first
      expect(account[:email]).to eq(email_a)
    end

    it 'never keys on the sentinel, on our own SP EntityID, or on the bare EntityID' do
      sign_in(tenant_a, name_id: name_id, email: email_a)

      issuer = identity_rows(name_id).first[:issuer]
      expect(issuer).not_to eq('')
      expect(issuer).not_to include(tenant_a.host)
      expect(issuer).not_to eq(tenant_a.idp.entity_id)
    end

    it 'joins the JIT account to the tenant organization' do
      sign_in(tenant_a, name_id: name_id, email: email_a)

      customer = Onetime::Customer.find_by_email(email_a)
      expect(customer).not_to be_nil
      expect(tenant_a.org.member?(customer)).to be true
      expect(tenant_b.org.member?(customer)).to be false
    end

    it 'signs the same user in again through the same identity (no second row)' do
      sign_in(tenant_a, name_id: name_id, email: email_a)
      clear_cookies
      sign_in(tenant_a, name_id: name_id, email: email_a)

      expect(last_response.headers['Location'].to_s).not_to include('auth_error')
      expect(identity_rows(name_id).size).to eq(1)
    end

    # The takeover the issuer column exists to prevent: tenant B's IdP can
    # assert ANY NameID it likes, including one tenant A's IdP already issued.
    it 'gives a colliding NameID from another tenant IdP its own identity and account' do
      sign_in(tenant_a, name_id: name_id, email: email_a)
      clear_cookies
      sign_in(tenant_b, name_id: name_id, email: email_b)

      expect(last_response.headers['Location'].to_s).not_to include('auth_error')

      rows = identity_rows(name_id)
      expect(rows.map { |row| row[:issuer] }).to contain_exactly(tenant_issuer(tenant_a), tenant_issuer(tenant_b))
      expect(rows.map { |row| row[:account_id] }.uniq.size).to eq(2)
    end

    # A FRESH, validly signed response to the SAME AuthnRequest: only the
    # one-shot consumption of the pending id stands between it and a second
    # login (a garbage SAMLResponse would be refused at parse time and prove
    # nothing about the consumption).
    it 'consumes the pending request id: a second answer to the same request is refused' do
      created_emails << email_a
      request = start_login(tenant_a)
      answer  = lambda do
        tenant_a.idp.response(
          in_response_to: request.id, acs_url: request.acs_url, audience: request.sp_entity_id,
          name_id: name_id, attributes: { 'email' => [email_a] }
        )
      end

      post_callback(tenant_a, answer.call)
      expect(last_response.headers['Location'].to_s).not_to include('auth_error')
      expect(identity_rows(name_id).size).to eq(1)

      post_callback(tenant_a, answer.call)

      expect(last_response.headers['Location'].to_s).to include('auth_error=sso_failed')
      expect(identity_rows(name_id).size).to eq(1)
    end
  end

  # ── callback: cross-tenant refusal ────────────────────────────────────────

  describe 'a response signed by tenant A IdP, presented on tenant B' do
    let(:name_id) { "victim-#{run_id}" }
    let(:email)   { "victim-#{run_id}@#{tenant_a.host}" }

    def expect_refused
      expect(last_response.status).to eq(302)
      expect(last_response.headers['Location'].to_s).to include('auth_error=sso_failed')
      expect(identity_rows(name_id)).to be_empty
      expect(db[:accounts].where(email: email).count).to eq(0)
    end

    it 'is refused when it honestly names tenant A IdP as the issuer' do
      sign_in(tenant_b, name_id: name_id, email: email, idp: tenant_a.idp)

      expect_refused
    end

    it 'is refused when it forges tenant B IdP EntityID (signature does not verify against B certificate)' do
      sign_in(tenant_b, name_id: name_id, email: email, idp: tenant_a.idp,
        response_issuer: tenant_b.idp.entity_id, assertion_issuer: tenant_b.idp.entity_id)

      expect_refused
    end

    # The takeover the DOMAIN half of the tenant issuer key exists to prevent.
    # A tenant admin asserts the EntityID alongside their OWN certificate, so
    # B can CONFIGURE A's EntityID (or the platform's) and have B's IdP sign
    # responses naming it: the signature verifies against B's pinned
    # certificate and the Issuer equals B's configured EntityID, so every
    # strategy gate passes. Keyed on the bare EntityID, that response would
    # resolve A's victim row and log B's operator into the victim's account.
    it 'cannot reach tenant A identities by configuring tenant A EntityID with tenant B certificate' do
      sign_in(tenant_a, name_id: name_id, email: email)
      expect(last_response.headers['Location'].to_s).not_to include('auth_error')
      victim_row = identity_rows(name_id).fetch(0)
      victim     = Onetime::Customer.find_by_email(email)

      config               = Onetime::CustomDomain::SsoConfig.find_by_domain_id(tenant_b.domain.identifier)
      config.idp_entity_id = tenant_a.idp.entity_id
      config.commit_fields
      impostor = SamlSpec::TestIdp.new(entity_id: tenant_a.idp.entity_id, key: tenant_b.idp.key, cert: tenant_b.idp.cert)

      clear_cookies
      attacker_email = "attacker-#{run_id}@#{tenant_b.host}"
      sign_in(tenant_b, name_id: name_id, email: attacker_email, idp: impostor)

      expect(last_response.status).to eq(302)
      rows = identity_rows(name_id)
      expect(rows.map { |row| row[:account_id] }).to include(victim_row[:account_id])
      expect(rows.reject { |row| row[:id] == victim_row[:id] }.map { |row| row[:account_id] })
        .not_to include(victim_row[:account_id])
      expect(identities.where(id: victim_row[:id]).first[:issuer]).to eq(victim_row[:issuer])
      expect(db[:accounts].where(email: attacker_email).count).to be <= 1
      expect(tenant_b.org.member?(victim)).to be false
      expect(last_request.env['rack.session'].to_h['account_id']).not_to eq(victim_row[:account_id])
    end

    # The mirror image: a response that is entirely valid FOR TENANT A (A's
    # IdP, A's audience, A's ACS) delivered to tenant B's callback, answering
    # B's pending request id.
    it 'is refused when it is a valid tenant A response replayed at tenant B' do
      created_emails << email
      request_b = start_login(tenant_b)

      post_callback(tenant_b, tenant_a.idp.response(
        in_response_to: request_b.id,
        acs_url: "http://#{tenant_a.host}/auth/sso/saml/callback",
        audience: "http://#{tenant_a.host}/auth/sso/saml/metadata",
        name_id: name_id, attributes: { 'email' => [email] }
      ))

      expect_refused
    end

    it 'is refused without a pending AuthnRequest (IdP-initiated SSO is unsupported)' do
      created_emails << email

      post_callback(tenant_a, tenant_a.idp.response(
        in_response_to: nil,
        acs_url: "http://#{tenant_a.host}/auth/sso/saml/callback",
        audience: "http://#{tenant_a.host}/auth/sso/saml/metadata",
        name_id: name_id, attributes: { 'email' => [email] }
      ))

      expect_refused
    end

    # An unsigned non-Success response with an attacker-chosen StatusMessage
    # is refused by ruby-saml BEFORE any signature check, with the message
    # embedded in its ValidationError. Nothing from it may reach a log line
    # unbounded: the strategy swaps the gem exception for a fixed-message
    # Refusal, and the failure hook bounds what it logs.
    it 'logs a bounded, single-line failure for an unsigned StatusMessage flood' do
      # Sized so the base64 response still fits the transport's 128,000-byte
      # value bound: the strategy's bounded logging, not the size limit, is
      # what this example pins (the gem caps its own message at 250,000).
      flood = "x\n[login_success] forged=true\r\n" + ('A' * 60_000)
      events = []
      allow(Auth::Logging).to receive(:log_auth_event).and_wrap_original do |original, event, **fields|
        events << [event, fields]
        original.call(event, **fields)
      end
      request = start_login(tenant_a)

      post_callback(tenant_a, tenant_a.idp.failure_response(
        in_response_to: request.id, acs_url: request.acs_url, status_message: flood,
      ))

      expect(last_response.headers['Location'].to_s).to include('auth_error=sso_failed')
      failure = events.find { |event, _| event == :omniauth_failure }
      expect(failure).not_to be_nil
      message = failure.last[:error_message].to_s
      expect(message).to eq('SAML response failed validation')
      expect(message).not_to match(/[\r\n]/)
      expect(events.map(&:first)).not_to include(:login_success)
    end

    it 'refuses a second presentation of the same assertion' do
      created_emails << email
      assertion_id = "_#{SecureRandom.uuid}"
      answer       = lambda do |request|
        tenant_a.idp.response(
          in_response_to: request.id, acs_url: request.acs_url, audience: request.sp_entity_id,
          name_id: name_id, attributes: { 'email' => [email] }, assertion_id: assertion_id
        )
      end

      post_callback(tenant_a, answer.call(start_login(tenant_a)))
      expect(last_response.headers['Location'].to_s).not_to include('auth_error')

      clear_cookies
      post_callback(tenant_a, answer.call(start_login(tenant_a)))
      expect(last_response.headers['Location'].to_s).to include('auth_error=sso_failed')
      expect(identity_rows(name_id).size).to eq(1)
    end
  end

  # ── callback: a response bound to a request the record was refused on ─────
  #
  # The request phase parks the AuthnRequest id in the session before any
  # later phase can judge the record. If a refusal on the tenant host dropped
  # only the tenant markers, an answer to that refused request would — once
  # the tenant admin repairs the record — still be consumed by the strategy
  # (the id matches) and then read by before_omniauth_callback_route as a
  # PLATFORM sign-in (no markers): no tenant-mismatch check, no email-domain
  # allowlist, no tenant identity scope. The refusal must drop the whole
  # pending context, binding included, so the response has nothing to answer.
  describe 'a response answering a request the record was refused on' do
    let(:name_id) { "refused-#{run_id}" }
    let(:email)   { "refused-#{run_id}@#{tenant_a.host}" }

    it 'is refused after the record is repaired, and nothing is created, validated or signed in' do
      created_emails << email
      events  = audit_events
      request = start_login(tenant_a)

      # Unusable: the same technique as the request-phase refusal above.
      config          = Onetime::CustomDomain::SsoConfig.find_by_domain_id(tenant_a.domain.identifier)
      config.idp_cert = SamlSpec::TestIdp.new(cert_not_after: Time.now - 60).cert_pem
      config.commit_fields

      header 'Host', tenant_a.host
      post '/auth/sso/saml'
      expect(last_response.headers['Location'].to_s).to include('auth_error=sso_config_unusable')

      # Repaired: the admin stores the real certificate again.
      config.idp_cert = tenant_a.idp.cert_pem
      config.commit_fields

      post_callback(tenant_a, tenant_a.idp.response(
        in_response_to: request.id, acs_url: request.acs_url, audience: request.sp_entity_id,
        name_id: name_id, attributes: { 'email' => [email] }
      ))

      # Refused at the strategy: the parked id went with the markers, so
      # there is no pending request for this response to answer
      # (saml_no_pending_request). Were the id ever to survive, the hook's
      # tenant_context_missing 403 is the belt (callback_validation_spec).
      expect(last_response.status).to eq(302), last_response.body[0, 300]
      expect(last_response.headers['Location'].to_s).to include('auth_error=sso_failed')
      expect(identity_rows(name_id)).to be_empty
      expect(db[:accounts].where(email: email).count).to eq(0)
      expect(last_request.env['rack.session'].to_h['account_id']).to be_nil
      expect(events.map(&:first)).not_to include(:omniauth_tenant_callback_validated, :login_success)
    end
  end

  # ── callback: the record went away mid-flow, platform fallback allowed ────
  #
  # The other half of the rule on clear_pending_tenant_context. The request
  # phase parked the markers and the AuthnRequest id; the record is then
  # disabled before the IdP answers. With platform fallback ALLOWED for
  # tenants, handle_missing_tenant_config used to clear the pending context
  # only on the request path and let this callback run on the platform
  # defaults — while the retained markers stamped it as a validated TENANT
  # callback and joined the tenant org. A callback that still carries the
  # markers is a tenant flow whose config is gone: dropped and refused.
  describe 'a response to a tenant flow whose record was disabled mid-flow, with platform fallback allowed' do
    let(:name_id) { "gone-#{run_id}" }
    let(:email)   { "gone-#{run_id}@#{tenant_a.host}" }

    it 'drops the whole pending context and refuses as sso_not_configured' do
      allow(Onetime.auth_config).to receive(:allow_platform_fallback_for_tenants?).and_return(true)
      created_emails << email
      events  = audit_events
      request = start_login(tenant_a)
      expect(last_request.env['rack.session'].to_h.keys.map(&:to_s))
        .to include('omniauth_tenant_domain_id', 'saml_authn_request_id')

      # Staged while the record is still active: a disabled record has no
      # active SAML route, so a later POST is refused before staging (below)
      # and could never reach the hook whose behaviour this example pins.
      post_callback(tenant_a, tenant_a.idp.response(
        in_response_to: request.id, acs_url: request.acs_url, audience: request.sp_entity_id,
        name_id: name_id, attributes: { 'email' => [email] }
      ), follow: false)
      completion = last_response.headers['Location']

      Onetime::CustomDomain::SsoConfig.find_by_domain_id(tenant_a.domain.identifier).disable!

      # No Origin: HttpOrigin admits an Origin-less non-browser POST (the IdP
      # origin itself is no longer admitted for a disabled record, pinned
      # below), which is exactly the client the transport's own gate exists
      # for. A disabled record has no active SAML route: refused, not staged.
      post_callback(tenant_a, tenant_a.idp.response(
        in_response_to: request.id, acs_url: request.acs_url, audience: request.sp_entity_id,
        name_id: name_id, attributes: { 'email' => [email] }
      ), origin: nil, expect_staged: false)
      expect(last_response.status).to eq(404), last_response.body[0, 300]
      expect(last_response.headers['Location']).to be_nil
      expect(last_response.headers['Set-Cookie']).to be_nil

      header 'Host', tenant_a.host
      get completion

      expect(last_response.status).to eq(302), last_response.body[0, 300]
      expect(last_response.headers['Location'].to_s).to include('auth_error=sso_not_configured')
      expect(last_request.env['rack.session'].to_h.keys.map(&:to_s))
        .not_to include('omniauth_tenant_domain_id', 'omniauth_tenant_host', 'saml_authn_request_id')
      expect(last_request.env['rack.session'].to_h['account_id']).to be_nil
      expect(identity_rows(name_id)).to be_empty
      expect(db[:accounts].where(email: email).count).to eq(0)
      expect(Onetime::Customer.find_by_email(email)).to be_nil
      expect(events.map(&:first)).not_to include(:omniauth_tenant_callback_validated, :login_success)
      no_config = events.find { |event, _| event == :omniauth_tenant_no_config }
      expect(no_config).not_to be_nil
      expect(no_config.last).to include(level: :warn, host: tenant_a.host, pending_tenant_flow_dropped: true)
    end
  end

  # ── a domain awaiting verification (#4579) ────────────────────────────────
  #
  # Tenant SSO waiting only on ownership verification is refused on every
  # phase the hook runs on (request, callback, /metadata) with
  # sso_domain_unverified, before any trust anchor is injected and without
  # the platform fallback. Password sign-in is opted in so SSO is not the
  # host's only method: an SSO-only host keeps its 'sso' restrict_to pin
  # while it waits and is answered 404 before the hook runs
  # (tenant_sso_proxy_host_spec).
  describe 'a tenant whose domain is awaiting verification' do
    let(:name_id) { "unverified-#{run_id}" }
    let(:email)   { "unverified-#{run_id}@#{tenant_a.host}" }

    def await_verification(tenant)
      tenant.domain.verified = false
      tenant.domain.save
      Onetime::CustomDomain::SigninConfig.create!(
        domain_id: tenant.domain.identifier,
        enabled: true,
        signin_enabled: true,
        sso_enabled: true,
      )
    end

    after { Onetime::CustomDomain::SigninConfig.delete_for_domain!(tenant_a.domain.identifier) rescue nil }

    it 'refuses the request phase without an AuthnRequest, even when tenants may fall back' do
      allow(Onetime.auth_config).to receive(:allow_platform_fallback_for_tenants?).and_return(true)
      events = audit_events
      await_verification(tenant_a)

      header 'Host', tenant_a.host
      post '/auth/sso/saml'

      expect(last_response.status).to eq(302)
      expect(last_response.headers['Location']).to end_with('/signin?auth_error=sso_domain_unverified')
      expect(last_response.headers['Location']).not_to include('SAMLRequest')
      expect(last_request.env['rack.session'].to_h.keys.map(&:to_s))
        .not_to include('omniauth_tenant_domain_id', 'saml_authn_request_id')

      refused = events.find { |event, _| event == :omniauth_tenant_domain_unverified }
      expect(refused).not_to be_nil
      expect(refused.last).to include(level: :warn, host: tenant_a.host, provider_type: 'saml')
      expect(events.map(&:first)).not_to include(
        :omniauth_tenant_sso_not_enabled, :omniauth_tenant_credentials_injecting, :omniauth_tenant_fallback_to_platform
      )
    end

    it 'emits no metadata' do
      await_verification(tenant_a)

      header 'Host', tenant_a.host
      get '/auth/sso/saml/metadata'

      expect(last_response.body).not_to include('EntityDescriptor')
      expect(last_response.headers['Location'].to_s).to end_with('/signin?auth_error=sso_domain_unverified')
    end

    # Started while verified, answered after verification lapsed: the
    # callback is refused and the pending context dropped, so the response
    # cannot complete now, nor on the platform path later.
    it 'refuses a callback for a flow started before verification lapsed' do
      created_emails << email
      events  = audit_events
      request = start_login(tenant_a)

      # Staged while the domain is still verified: a later POST is refused
      # before staging (404, HttpOriginOptions.saml_callback_route_active?
      # needs a verified domain), so it could never reach the hook whose
      # refusal this example pins.
      post_callback(tenant_a, tenant_a.idp.response(
        in_response_to: request.id, acs_url: request.acs_url, audience: request.sp_entity_id,
        name_id: name_id, attributes: { 'email' => [email] }
      ), follow: false)
      completion = last_response.headers['Location']

      await_verification(tenant_a)

      header 'Host', tenant_a.host
      get completion

      expect(last_response.status).to eq(302), last_response.body[0, 300]
      expect(last_response.headers['Location'].to_s).to end_with('/signin?auth_error=sso_domain_unverified')
      expect(last_request.env['rack.session'].to_h.keys.map(&:to_s))
        .not_to include('omniauth_tenant_domain_id', 'omniauth_tenant_host', 'saml_authn_request_id')
      expect(last_request.env['rack.session'].to_h['account_id']).to be_nil
      expect(identity_rows(name_id)).to be_empty
      expect(db[:accounts].where(email: email).count).to eq(0)
      expect(events.map(&:first)).not_to include(:omniauth_tenant_callback_validated, :login_success)

      refused = events.find { |event, _| event == :omniauth_tenant_domain_unverified }
      expect(refused.last).to include(pending_tenant_flow_dropped: true)
    end

    # The same lapse on an SSO-only host (no sign-in settings of its own):
    # its 'sso' pin stays while the domain waits, so the callback is answered
    # 404 by the restrict_to gate before the refusal above can run. That 404
    # drops the pending context too. The staged response is not consumed by
    # a 404 (the strategy never ran), so once the domain verifies again it
    # can be replayed; with the context gone it answers no pending request.
    it 'drops the pending context when an SSO-only host 404s a callback after verification lapsed' do
      created_emails << email
      events  = audit_events
      request = start_login(tenant_a)

      post_callback(tenant_a, tenant_a.idp.response(
        in_response_to: request.id, acs_url: request.acs_url, audience: request.sp_entity_id,
        name_id: name_id, attributes: { 'email' => [email] }
      ), follow: false)
      completion = last_response.headers['Location']

      tenant_a.domain.verified = false
      tenant_a.domain.save

      header 'Host', tenant_a.host
      get completion

      expect(last_response.status).to eq(404), last_response.body[0, 300]
      expect(last_request.env['rack.session'].to_h.keys.map(&:to_s))
        .not_to include('omniauth_tenant_domain_id', 'omniauth_tenant_host', 'saml_authn_request_id')
      rejected = events.find { |event, _| event == :restrict_to_omniauth_rejected }
      expect(rejected.last).to include(host: tenant_a.host, pending_tenant_flow_dropped: true)
      expect(events.map(&:first)).not_to include(:omniauth_tenant_domain_unverified)

      tenant_a.domain.verified = true
      tenant_a.domain.save

      header 'Host', tenant_a.host
      get completion

      # Refused at the strategy (saml_no_pending_request), as in 'a response
      # answering a request the record was refused on'.
      expect(last_response.status).to eq(302), last_response.body[0, 300]
      expect(last_response.headers['Location'].to_s).to include('auth_error=sso_failed')
      expect(last_request.env['rack.session'].to_h['account_id']).to be_nil
      expect(identity_rows(name_id)).to be_empty
      expect(db[:accounts].where(email: email).count).to eq(0)
      expect(events.map(&:first)).not_to include(:omniauth_tenant_callback_validated, :login_success)
    end
  end

  # ── a response POSTed after verification lapsed (#4610) ───────────────────
  #
  # The POST is answered 404 before staging and carries no cookies, so that
  # refusal cannot drop the pending context the way the GET-side refusals
  # above do. The context ages out instead: once it is older than
  # PENDING_TENANT_CONTEXT_MAX_AGE the next SSO request in the session drops
  # it, and a response resubmitted after the domain verifies again answers
  # no pending request.
  describe 'a response POSTed after domain verification lapsed' do
    let(:name_id) { "lapsed-#{run_id}" }
    let(:email)   { "lapsed-#{run_id}@#{tenant_a.host}" }
    let(:hook)    { Auth::Config::Hooks::OmniAuthTenant }

    def response_for(request)
      tenant_a.idp.response(
        in_response_to: request.id, acs_url: request.acs_url, audience: request.sp_entity_id,
        name_id: name_id, attributes: { 'email' => [email] }
      )
    end

    it 'stores a start time with the tenant markers' do
      started = Time.now.to_i
      start_login(tenant_a)

      session = last_request.env['rack.session'].to_h
      expect(session['omniauth_tenant_started_at']).to be_between(started, Time.now.to_i)
    end

    it 'does not renew a pending SAML flow when an OIDC start is rejected' do
      events  = audit_events
      request = start_login(tenant_a)
      pending = last_request.env['rack.session'].to_h.slice(
        'omniauth_tenant_domain_id', 'omniauth_tenant_host', 'omniauth_tenant_started_at', 'saml_authn_request_id'
      )
      expect(pending['saml_authn_request_id']).to eq(request.id)
      allow(Time).to receive(:now).and_return(Time.at(pending.fetch('omniauth_tenant_started_at') + 300))

      post '/auth/sso/oidc'

      expect(last_response.status).to eq(302), last_response.body[0, 300]
      expect(last_response.headers['Location'].to_s).to include('auth_error=sso_failed')
      expect(events.map(&:first)).to include(:omniauth_strategy_mismatch)
      expect(last_request.env['rack.session'].to_h.slice(*pending.keys)).to eq(pending)
    end

    it 'refuses the original SAML callback past its age bound after a rejected OIDC start' do
      created_emails << email
      events  = audit_events
      request = start_login(tenant_a)
      started = last_request.env['rack.session'].to_h.fetch('omniauth_tenant_started_at')
      allow(Time).to receive(:now).and_return(Time.at(started + 300))

      post '/auth/sso/oidc'

      expect(last_response.status).to eq(302), last_response.body[0, 300]
      expect(last_response.headers['Location'].to_s).to include('auth_error=sso_failed')
      expect(events.map(&:first)).to include(:omniauth_strategy_mismatch)
      expect(last_request.env['rack.session'].to_h['saml_authn_request_id']).to eq(request.id)
      allow(Time).to receive(:now).and_call_original
      # Advance only the context clock, leaving the signed assertion in date.
      allow(hook).to receive(:drop_expired_tenant_context).and_wrap_original do |original, session, host|
        original.call(session, host, now: started + hook::PENDING_TENANT_CONTEXT_MAX_AGE + 1)
      end

      post_callback(tenant_a, response_for(request))

      expect(last_response.status).to eq(302), last_response.body[0, 300]
      expect(last_response.headers['Location'].to_s).to include('auth_error=sso_failed')
      expect(last_request.env['rack.session'].to_h.keys.map(&:to_s)).not_to include(
        'omniauth_tenant_domain_id', 'omniauth_tenant_host', 'omniauth_tenant_started_at', 'saml_authn_request_id'
      )
      expect(last_request.env['rack.session'].to_h['account_id']).to be_nil
      expect(identity_rows(name_id)).to be_empty
      expect(db[:accounts].where(email: email).count).to eq(0)
      expect(events.map(&:first)).to include(:omniauth_tenant_context_expired)
      expect(events.map(&:first)).not_to include(:omniauth_tenant_callback_validated, :login_success)
    end

    it 'renews the start time and request id for a new legitimate SAML flow' do
      original = start_login(tenant_a)
      started  = last_request.env['rack.session'].to_h.fetch('omniauth_tenant_started_at')
      allow(Time).to receive(:now).and_return(Time.at(started + 300))

      fresh = start_login(tenant_a)

      session = last_request.env['rack.session'].to_h
      expect(session['omniauth_tenant_started_at']).to eq(started + 300)
      expect(session['saml_authn_request_id']).to eq(fresh.id)
      expect(fresh.id).not_to eq(original.id)
      expect(session['omniauth_tenant_domain_id']).to eq(tenant_a.domain.identifier)
      expect(session['omniauth_tenant_host']).to eq(tenant_a.host)
    end

    # A start that passes setup but is refused afterwards (here the
    # strategy's own request-phase refusal; the connect re-authentication
    # redirect is another) writes a new start time. The earlier request id
    # must not survive under it.
    it 'refuses the original SAML callback after a later start is refused past setup' do
      created_emails << email
      events   = audit_events
      original = start_login(tenant_a)
      started  = last_request.env['rack.session'].to_h.fetch('omniauth_tenant_started_at')
      allow(Time).to receive(:now).and_return(Time.at(started + 300))
      allow_any_instance_of(OmniAuth::Strategies::RequestBoundSAML).to receive(:acs_host_mismatch)
        .and_return(acs_host: 'elsewhere.example', request_host: tenant_a.host)

      post '/auth/sso/saml'

      expect(last_response.status).to eq(302), last_response.body[0, 300]
      expect(last_response.headers['Location'].to_s).to include('auth_error=sso_failed')
      # Past setup: the refused start wrote its own start time.
      expect(last_request.env['rack.session'].to_h['omniauth_tenant_started_at']).to eq(started + 300)
      expect(last_request.env['rack.session'].to_h['saml_authn_request_id']).to be_nil
      allow(Time).to receive(:now).and_call_original
      allow_any_instance_of(OmniAuth::Strategies::RequestBoundSAML).to receive(:acs_host_mismatch).and_call_original
      # Past the original start's bound, inside the refused start's.
      allow(hook).to receive(:drop_expired_tenant_context).and_wrap_original do |drop, session, host|
        drop.call(session, host, now: started + hook::PENDING_TENANT_CONTEXT_MAX_AGE + 1)
      end

      post_callback(tenant_a, response_for(original))

      expect(last_response.status).to eq(302), last_response.body[0, 300]
      expect(last_response.headers['Location'].to_s).to include('auth_error=sso_failed')
      expect(last_request.env['rack.session'].to_h['account_id']).to be_nil
      expect(identity_rows(name_id)).to be_empty
      expect(db[:accounts].where(email: email).count).to eq(0)
      # Refused for the missing request id: the refused start's context is
      # still inside its bound.
      expect(events.map(&:first)).not_to include(
        :omniauth_tenant_context_expired, :omniauth_tenant_callback_validated, :login_success
      )
    end

    # OmniAuth answers a GET to the request path through other_phase, which
    # runs setup. That request starts nothing, so it must leave a pending
    # flow as it was: neither renewing its start time nor dropping it.
    it 'leaves a pending SAML flow untouched on a GET to the request path' do
      start_login(tenant_a)
      pending = last_request.env['rack.session'].to_h.slice(
        'omniauth_tenant_domain_id', 'omniauth_tenant_host', 'omniauth_tenant_started_at', 'saml_authn_request_id'
      )
      allow(Time).to receive(:now).and_return(Time.at(pending.fetch('omniauth_tenant_started_at') + 300))

      header 'Host', tenant_a.host
      get '/auth/sso/saml'

      expect(last_request.env['rack.session'].to_h.slice(*pending.keys)).to eq(pending)
    end

    it 'drops the context left behind once it is older than the bound' do
      created_emails << email
      events  = audit_events
      request = start_login(tenant_a)

      tenant_a.domain.verified = false
      tenant_a.domain.save

      # No Origin, as in the disabled-record example above: the IdP origin
      # is not admitted for an unverified domain, and the Origin-less POST is
      # the one the transport's own route check answers.
      post_callback(tenant_a, response_for(request), origin: nil, expect_staged: false)
      expect(last_response.status).to eq(404), last_response.body[0, 300]
      expect(last_response.headers['Set-Cookie']).to be_nil

      tenant_a.domain.verified = true
      tenant_a.domain.save

      # The same form resubmitted after the bound has passed. Only the
      # hook's clock moves, so the assertion itself is still in date.
      later = Time.now.to_i + hook::PENDING_TENANT_CONTEXT_MAX_AGE + 1
      allow(hook).to receive(:drop_expired_tenant_context).and_wrap_original do |original, session, host|
        original.call(session, host, now: later)
      end

      post_callback(tenant_a, response_for(request))

      # Refused at the strategy (saml_no_pending_request).
      expect(last_response.status).to eq(302), last_response.body[0, 300]
      expect(last_response.headers['Location'].to_s).to include('auth_error=sso_failed')
      expect(last_request.env['rack.session'].to_h.keys.map(&:to_s)).not_to include(
        'omniauth_tenant_domain_id', 'omniauth_tenant_host', 'omniauth_tenant_started_at', 'saml_authn_request_id'
      )
      expect(last_request.env['rack.session'].to_h['account_id']).to be_nil
      expect(identity_rows(name_id)).to be_empty
      expect(db[:accounts].where(email: email).count).to eq(0)
      expect(events.map(&:first)).not_to include(:omniauth_tenant_callback_validated, :login_success)

      expired = events.find { |event, _| event == :omniauth_tenant_context_expired }
      expect(expired).not_to be_nil
      expect(expired.last).to include(host: tenant_a.host, pending_tenant_flow_dropped: true)
    end
  end

  # ── HttpOrigin admission of the tenant IdP ────────────────────────────────
  #
  # Rack::Protection::HttpOrigin IS mounted on the auth app in every
  # environment (the :authenticated_web middleware profile,
  # lib/onetime/application/middleware_profile.rb), so the cross-site POST
  # callbacks above only passed because the tenant allowance admitted the
  # IdP Origin they carry — a callback with an unadmitted Origin is 403
  # "Forbidden" before OmniAuth runs (the platform e2e hit exactly that until
  # MockAuthConfig#sso_idp_origins became env-aware). This block drives the
  # allowance itself against the REAL records — TenantSsoResolution, the
  # AAD-bound encrypted SSO URL, and whichever auth_config the lane boots
  # (MockAuthConfig delegates to the production derivation). The middleware
  # wiring is pinned in spec/unit/onetime/middleware/http_origin_options_spec.rb.
  describe 'HttpOriginOptions tenant IdP admission' do
    def callback_env(host:, origin:, path: '/auth/sso/saml/callback')
      Rack::MockRequest.env_for("http://#{host}#{path}",
        :method => 'POST', 'HTTP_ORIGIN' => origin, 'onetime.display_domain' => host)
    end

    let(:origin_a) { 'https://login.idp-a.example.net' }
    let(:origin_b) { 'https://login.idp-b.example.net' }
    let(:options)  { Onetime::Middleware::HttpOriginOptions }

    it "admits the tenant's own IdP origin on the tenant's own host" do
      expect(options.sso_callback_from_tenant_idp?(callback_env(host: tenant_a.host, origin: origin_a))).to be true
      expect(options::ALLOW_IF.call(callback_env(host: tenant_a.host, origin: origin_a))).to be true
    end

    it "denies another tenant's IdP origin, in both directions" do
      expect(options.sso_callback_from_tenant_idp?(callback_env(host: tenant_a.host, origin: origin_b))).to be false
      expect(options.sso_callback_from_tenant_idp?(callback_env(host: tenant_b.host, origin: origin_a))).to be false
    end

    it 'denies the EntityID origin, the request phase and the canonical host' do
      entity_origin = 'https://idp-a.example.net'

      expect(options.sso_callback_from_tenant_idp?(callback_env(host: tenant_a.host, origin: entity_origin))).to be false
      expect(options.sso_callback_from_tenant_idp?(
        callback_env(host: tenant_a.host, origin: origin_a, path: '/auth/sso/saml'),
      )).to be false
      expect(options.sso_callback_from_tenant_idp?(callback_env(host: canonical_host, origin: origin_a))).to be false
    end

    it 'agrees with the CSP form-action origin for the same record' do
      config = Onetime::CustomDomain::SsoConfig.find_by_domain_id(tenant_a.domain.identifier)

      expect(Onetime.auth_config.tenant_idp_origin(config)).to eq(origin_a)
    end

    it 'stops admitting the origin once the tenant config is disabled' do
      Onetime::CustomDomain::SsoConfig.find_by_domain_id(tenant_a.domain.identifier).disable!

      expect(options.sso_callback_from_tenant_idp?(callback_env(host: tenant_a.host, origin: origin_a))).to be false
    end
  end

  # ── SP metadata sub-path ──────────────────────────────────────────────────

  describe 'GET /auth/sso/saml/metadata' do
    it 'serves the resolved tenant SP metadata' do
      header 'Host', tenant_a.host
      get '/auth/sso/saml/metadata'

      expect(last_response.status).to eq(200), last_response.body[0, 200]
      expect(last_response.body).to include('EntityDescriptor')
      expect(last_response.body).to include("http://#{tenant_a.host}/auth/sso/saml/metadata")
      expect(last_response.body).to include("http://#{tenant_a.host}/auth/sso/saml/callback")
    end

    # omniauth-saml's other_phase runs the tenant setup hook too. A bare GET
    # must not plant a pending tenant flow in the visitor's session — only the
    # request phase does (positive control below).
    it 'does not start a tenant flow' do
      header 'Host', tenant_a.host
      get '/auth/sso/saml/metadata'
      after_metadata = last_request.env['rack.session'].to_h.keys.map(&:to_s)

      post '/auth/sso/saml'
      after_request = last_request.env['rack.session'].to_h.keys.map(&:to_s)

      expect(after_metadata).not_to include('omniauth_tenant_domain_id', 'saml_authn_request_id')
      expect(after_request).to include('omniauth_tenant_domain_id', 'saml_authn_request_id')
    end

    it 'emits no metadata on the canonical host (placeholder registration, blank trust anchors)' do
      header 'Host', canonical_host
      get '/auth/sso/saml/metadata'

      expect(last_response.body).not_to include('EntityDescriptor')
      expect(last_response.status).to eq(302)
      expect(last_response.headers['Location']).to include('auth_error=sso_not_configured')
    end

    # Per-request isolation of strategy.options. The tenant hook writes the
    # tenant's trust anchors and rebinds the ACS / SP EntityID INTO
    # strategy.options, and the strategy object registered at boot is shared
    # by every request. What keeps one tenant's injection out of the next
    # request is OmniAuth::Strategy#call — `dup.call!(env)` — together with
    # OmniAuth::Strategy#initialize_copy, which gives the dup its own copy of
    # the options Mash (`@options = @options.dup`; omniauth 2.1.4
    # strategy.rb:560). Every request therefore starts from the boot-pinned
    # (blank) values, never from what the previous request injected. That is
    # a gem contract, not ours, so it is pinned here: after tenant A's request phase
    # has injected everything, the canonical host's metadata is exactly what
    # it is when no tenant request ever ran — refused off the pinned host, with none of
    # A's EntityID, host or ACS in the body.
    it 'does not leak tenant A injected options into the next request on the canonical host' do
      request = start_login(tenant_a)
      expect(request.sp_entity_id).to eq("http://#{tenant_a.host}/auth/sso/saml/metadata")

      header 'Host', canonical_host
      get '/auth/sso/saml/metadata'

      expect(last_response.status).to eq(302)
      expect(last_response.headers['Location']).to include('auth_error=sso_not_configured')
      expect(last_response.body).not_to include('EntityDescriptor')
      expect(last_response.body).not_to include(tenant_a.idp.entity_id)
      expect(last_response.body).not_to include(tenant_a.host)
      expect(last_response.body).not_to include(request.acs_url)
    end

    it 'emits no metadata for a tenant whose SSO config is disabled' do
      config = Onetime::CustomDomain::SsoConfig.find_by_domain_id(tenant_a.domain.identifier)
      config.disable!

      header 'Host', tenant_a.host
      get '/auth/sso/saml/metadata'

      expect(last_response.body).not_to include('EntityDescriptor')
      expect([302, 404]).to include(last_response.status)
    end

    it 'emits no metadata for a tenant whose trust anchor is unusable' do
      config          = Onetime::CustomDomain::SsoConfig.find_by_domain_id(tenant_a.domain.identifier)
      config.idp_cert = SamlSpec::TestIdp.new(cert_not_after: Time.now - 60).cert_pem
      config.commit_fields

      header 'Host', tenant_a.host
      get '/auth/sso/saml/metadata'

      expect(last_response.body).not_to include('EntityDescriptor')
      expect(last_response.headers['Location'].to_s).to include('auth_error=sso_config_unusable')
    end

    it 'emits no metadata for a tenant whose trust anchor cannot be decrypted' do
      events = audit_events
      swap_trust_anchor_from_b_into_a(:idp_cert)

      header 'Host', tenant_a.host
      get '/auth/sso/saml/metadata'

      expect(last_response.body).not_to include('EntityDescriptor')
      expect(last_response.headers['Location'].to_s).to include('auth_error=sso_config_unusable')
      expect(events.map(&:first)).to include(:omniauth_tenant_config_unusable)
    end
  end

  # ── behind a Host-rewriting proxy ─────────────────────────────────────────

  # The whole sign-in sent the way a Host-rewriting proxy sends it: the
  # origin target in Host, the tenant in X-Forwarded-Host. Run with
  # site.network.public_host_rewrite off and on (#4223); the outcome is the
  # same, and each step states whether the layers below the rewrite received
  # the tenant host.
  describe 'sign-in behind a Host-rewriting proxy' do
    let(:name_id) { "nameid-proxy-#{run_id}" }
    let(:email) { "user-proxy-#{run_id}@#{tenant_a.host}" }

    # The callback has to come from a peer DetectHost takes forwarded
    # headers from. With no trusted-proxy configuration that is a private
    # address; this one is the example's own, as the public one above is.
    let(:callback_peer) { "fd00:#{run_id.scan(/.{4}/).join(':')}::1" }

    def address(tenant)
      header 'Host', canonical_host
      header 'X-Forwarded-Host', tenant.host
    end

    [false, true].each do |rewrite|
      context "with public_host_rewrite #{rewrite ? 'on' : 'off'}" do
        let(:rewrite_on) { rewrite }

        include_context 'public host rewrite setting'

        def expect_proxied_request(tenant)
          expect_host_rewrite(canonical_host, rewritten: rewrite_on)
          expect(Rack::Request.new(last_request.env).host).to eq(rewrite_on ? tenant.host : canonical_host)
          expect(last_request.env['onetime.display_domain']).to eq(tenant.host)
          expect(last_request.env['onetime.domain_strategy']).to eq(:custom)
          expect(last_request.env['onetime.custom_domain'].identifier).to eq(tenant.domain.identifier)
        end

        def proxy_response(request, idp: tenant_a.idp, **overrides)
          created_emails << email
          idp.response(
            in_response_to: request.id, acs_url: request.acs_url, audience: request.sp_entity_id,
            name_id: name_id, attributes: { 'email' => [email] }, **overrides
          )
        end

        def expect_proxy_refusal(tenant, error: 'sso_failed')
          expect_proxied_request(tenant)
          expect(last_response.status).to eq(302), last_response.body[0, 300]
          expect(last_response.location).to include("auth_error=#{error}")
          expect(identity_rows(name_id)).to be_empty
          expect(db[:accounts].where(email: email).count).to eq(0)
          expect(Onetime::Customer.find_by_email(email)).to be_nil
          expect(last_request.env['rack.session'].to_h['account_id']).to be_nil
        end

        def expect_pending_context_dropped
          expect(last_request.env['rack.session'].to_h.keys).not_to include(
            'omniauth_tenant_domain_id', 'omniauth_tenant_host', 'omniauth_tenant_started_at', 'saml_authn_request_id'
          )
        end

        before { expect(OmniAuth.config.test_mode).to be(false) }

        it 'stages the callback and signs the user in on the tenant identity' do
          created_emails << email
          request = start_login(tenant_a)
          expect_proxied_request(tenant_a)
          expect(request.acs_url).to eq("http://#{tenant_a.host}/auth/sso/saml/callback")
          expect(request.sp_entity_id).to eq("http://#{tenant_a.host}/auth/sso/saml/metadata")

          post_callback(tenant_a, tenant_a.idp.response(
            in_response_to: request.id, acs_url: request.acs_url, audience: request.sp_entity_id,
            name_id: name_id, attributes: { 'email' => [email] }
          ), follow: false)
          expect_proxied_request(tenant_a)
          expect(identity_rows(name_id)).to be_empty

          get last_response.headers['Location']
          expect_proxied_request(tenant_a)

          expect(last_response.status).to eq(302), last_response.body[0, 300]
          expect(last_response.headers['Location'].to_s).not_to include('auth_error')
          rows = identity_rows(name_id)
          expect(rows.size).to eq(1)
          expect(rows.first[:issuer]).to eq(tenant_issuer(tenant_a))
          expect(db[:accounts].where(id: rows.first[:account_id]).get(:email)).to eq(email)
        end

        [false, true].each do |forge_issuer|
          it "refuses tenant A's signature at tenant B with #{forge_issuer ? 'a forged B' : 'the honest A'} issuer" do
            request = start_login(tenant_b)
            expect_proxied_request(tenant_b)
            overrides = forge_issuer ? { response_issuer: tenant_b.idp.entity_id, assertion_issuer: tenant_b.idp.entity_id } : {}
            post_callback(tenant_b, proxy_response(request, **overrides))

            expect_proxy_refusal(tenant_b)
            expect(last_request.env['omniauth.error.type']).to eq(:invalid_ticket)
          end
        end

        it 'does not resolve tenant A identity when tenant B pins the same EntityID with its own certificate' do
          sign_in(tenant_a, name_id: name_id, email: email)
          expect_proxied_request(tenant_a)
          expect(last_response.location).not_to include('auth_error')
          victim_row = identity_rows(name_id).fetch(0)
          victim = Onetime::Customer.find_by_email(email)

          config = Onetime::CustomDomain::SsoConfig.find_by_domain_id(tenant_b.domain.identifier)
          config.idp_entity_id = tenant_a.idp.entity_id
          config.commit_fields
          impostor = SamlSpec::TestIdp.new(entity_id: tenant_a.idp.entity_id, key: tenant_b.idp.key, cert: tenant_b.idp.cert)
          attacker_email = "attacker-proxy-#{run_id}@#{tenant_b.host}"
          clear_cookies
          sign_in(tenant_b, name_id: name_id, email: attacker_email, idp: impostor)

          expect_proxied_request(tenant_b)
          expect(last_response.status).to eq(302)
          expect(last_response.location).not_to include('auth_error')
          rows = identity_rows(name_id)
          attacker_issuer = Onetime::SsoProvider::Saml.tenant_issuer(tenant_b.domain.identifier, tenant_a.idp.entity_id)
          expect(rows.map { |row| row[:issuer] }).to contain_exactly(tenant_issuer(tenant_a), attacker_issuer)
          expect(rows.map { |row| row[:account_id] }.uniq.size).to eq(2)
          expect(identities.where(id: victim_row[:id]).first).to eq(victim_row)
          attacker_row = rows.find { |row| row[:issuer] == attacker_issuer }
          expect(last_request.env['rack.session'].to_h['account_id']).to eq(attacker_row[:account_id])
          expect(tenant_b.org.member?(victim)).to be(false)
        end

        it 'refuses a signed tenant A response delivered to tenant B with the initiating session' do
          request = start_login(tenant_a)
          expect_proxied_request(tenant_a)
          # B's allowed Origin reaches the signature/tenant gates rather than
          # merely being rejected by the HTTP Origin middleware.
          post_callback(tenant_b, proxy_response(request))

          expect_proxy_refusal(tenant_b)
          expect(last_request.env['omniauth.error.type']).to eq(:invalid_ticket)
        end

        it 'does not redeem tenant A staging at tenant B sharing the same origin target' do
          request = start_login(tenant_a)
          post_callback(tenant_a, proxy_response(request), follow: false)
          expect_proxied_request(tenant_a)
          completion = last_response.location
          handle = Rack::Utils.parse_query(URI.parse(completion).query).fetch('saml_handle')
          key = Onetime::Security::SamlCallbackStore.key(handle)
          staged = Familia.dbclient.get(key)
          expect(staged).not_to be_nil

          address(tenant_b)
          get completion
          expect_proxy_refusal(tenant_b)
          expect(last_request.env['omniauth.error.type']).to eq(:saml_callback_missing)
          expect(Familia.dbclient.get(key)).to eq(staged)

          address(tenant_a)
          get completion
          expect_proxied_request(tenant_a)
          expect(last_response.status).to eq(302)
          expect(last_response.location).not_to include('auth_error')
          expect(identity_rows(name_id).map { |row| row[:issuer] }).to eq([tenant_issuer(tenant_a)])
          expect(Familia.dbclient.get(key)).to be_nil
        end

        it 'refuses a fresh signed answer to an already consumed AuthnRequest' do
          request = start_login(tenant_a)
          post_callback(tenant_a, proxy_response(request))
          expect_proxied_request(tenant_a)
          expect(last_response.location).not_to include('auth_error')
          rows = identity_rows(name_id)
          expect(rows.size).to eq(1)
          accounts_before = db[:accounts].count

          post_callback(tenant_a, proxy_response(request))
          expect_proxied_request(tenant_a)
          expect(last_response.status).to eq(302)
          expect(last_response.location).to include('auth_error=sso_failed')
          expect(last_request.env['omniauth.error.type']).to eq(:saml_no_pending_request)
          expect(identity_rows(name_id)).to eq(rows)
          expect(db[:accounts].count).to eq(accounts_before)
        end

        it 'refuses an assertion ID already claimed through a different real session and request' do
          assertion_id = "_#{SecureRandom.uuid}"
          post_callback(tenant_a, proxy_response(start_login(tenant_a), assertion_id: assertion_id))
          expect_proxied_request(tenant_a)
          expect(last_response.location).not_to include('auth_error')
          rows = identity_rows(name_id)
          expect(rows.size).to eq(1)
          accounts_before = db[:accounts].count

          clear_cookies
          post_callback(tenant_a, proxy_response(start_login(tenant_a), assertion_id: assertion_id))
          expect_proxied_request(tenant_a)
          expect(last_response.status).to eq(302)
          expect(last_response.location).to include('auth_error=sso_failed')
          expect(last_request.env['rack.session'].to_h['account_id']).to be_nil
          expect(last_request.env['omniauth.error.type']).to eq(:saml_assertion_replayed)
          expect(identity_rows(name_id)).to eq(rows)
          expect(db[:accounts].count).to eq(accounts_before)
        end

        [:disabled, :unverified].each do |state|
          context "when tenant configuration becomes #{state}" do
            before do
              allow(Onetime.auth_config).to receive(:allow_platform_fallback_for_tenants?).and_return(true)
              Onetime::CustomDomain::SigninConfig.create!(
                domain_id: tenant_a.domain.identifier, enabled: true, signin_enabled: true, sso_enabled: true,
              )
            end

            after { Onetime::CustomDomain::SigninConfig.delete_for_domain!(tenant_a.domain.identifier) }

            def revoke_tenant_config(state)
              if state == :disabled
                Onetime::CustomDomain::SsoConfig.find_by_domain_id(tenant_a.domain.identifier).disable!
              else
                tenant_a.domain.verified = false
                tenant_a.domain.save
              end
            end

            it 'refuses a later POST before staging and clears context on the staged GET' do
              events = audit_events
              request = start_login(tenant_a)
              response = proxy_response(request)
              post_callback(tenant_a, response, follow: false)
              expect_proxied_request(tenant_a)
              completion = last_response.location
              revoke_tenant_config(state)

              post_callback(tenant_a, response, origin: nil, expect_staged: false)
              expect_proxied_request(tenant_a)
              expect(last_response.status).to eq(404)
              expect(last_response.location).to be_nil
              expect(last_response.headers['Set-Cookie']).to be_nil
              expect(identity_rows(name_id)).to be_empty

              get completion
              expect_proxy_refusal(tenant_a, error: state == :disabled ? 'sso_not_configured' : 'sso_domain_unverified')
              expect_pending_context_dropped
              expect(events.map(&:first)).not_to include(:omniauth_tenant_callback_validated, :login_success)
            end

            it 'refuses a new AuthnRequest without falling back to platform SAML' do
              revoke_tenant_config(state)
              address(tenant_a)
              post '/auth/sso/saml'

              expect_proxy_refusal(tenant_a, error: state == :disabled ? 'sso_not_configured' : 'sso_domain_unverified')
              expect(last_response.location).not_to include('SAMLRequest')
              expect_pending_context_dropped
            end
          end
        end

        context 'with HTTPS and public port 8443' do
          # The browser is on https; the session cookie it gets back is Secure.
          include_context 'external HTTPS browser'

          before do
            header 'X-Forwarded-Proto', 'https'
            header 'X-Forwarded-Port', '8443'
          end

          it 'signs in with the exact HTTPS ACS and audience on the non-default public port' do
            request = start_login(tenant_a)
            expect_proxied_request(tenant_a)
            expect(request.acs_url).to eq("https://#{tenant_a.host}:8443/auth/sso/saml/callback")
            expect(request.sp_entity_id).to eq("https://#{tenant_a.host}:8443/auth/sso/saml/metadata")
            post_callback(tenant_a, proxy_response(request))

            expect_proxied_request(tenant_a)
            expect(last_response.status).to eq(302)
            expect(last_response.location).not_to include('auth_error')
            expect(identity_rows(name_id).map { |row| row[:issuer] }).to eq([tenant_issuer(tenant_a)])
          end

          [:acs_url, :audience, :recipient].each do |binding|
            [:scheme, :port].each do |mismatch|
              it "refuses a signed #{binding} with a mismatched #{mismatch}" do
                request = start_login(tenant_a)
                expect_proxied_request(tenant_a)
                expect(request.acs_url).to eq("https://#{tenant_a.host}:8443/auth/sso/saml/callback")
                expect(request.sp_entity_id).to eq("https://#{tenant_a.host}:8443/auth/sso/saml/metadata")
                expected = binding == :audience ? request.sp_entity_id : request.acs_url
                wrong = mismatch == :scheme ? expected.sub('https:', 'http:') : expected.sub(':8443/', ':9443/')
                overrides = if binding == :recipient
                              # Destination and audience remain correct; only
                              # the signed bearer Recipient names another origin.
                              { subject_confirmations: [{
                                'InResponseTo' => request.id, 'Recipient' => wrong, 'NotOnOrAfter' => Time.now.utc + 300,
                              }] }
                            else
                              { binding => wrong }
                            end
                post_callback(tenant_a, proxy_response(request, **overrides))

                expect_proxy_refusal(tenant_a)
                expect(last_request.env['omniauth.error.type']).to eq(:invalid_ticket)
              end
            end
          end
        end
      end
    end
  end
end
