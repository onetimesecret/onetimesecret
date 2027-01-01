# apps/web/auth/spec/unit/public_base_url_spec.rb
#
# frozen_string_literal: true

# Browser-origin allowlist and recipient-bound Rodauth credential email URLs.
# Run: tests/lanes/run unit --only apps/web/auth/spec/unit/public_base_url_spec.rb

require_relative '../spec_helper'

require 'sequel'
require 'roda'
require 'rodauth'

# Define the Auth::Config namespace (normally provided by auth app boot).
# Auth::Config MUST be a Rodauth::Auth subclass here, never a plain module or
# class -- see the same preamble in omniauth_tenant_helpers_spec.rb for why a
# wrong constant type poisons boot for every later spec in the process.
module Auth; end
Auth.const_set(:Config, Class.new(Rodauth::Auth)) unless defined?(Auth::Config)
Auth::Config.const_set(:Overrides, Module.new) unless Auth::Config.const_defined?(:Overrides, false)

require_relative '../../lib/logging' # the recipient-origin guards log each refusal
require_relative '../../config/overrides/public_base_url'
require_relative '../../config/overrides/login_request_enumeration'

RSpec.describe Auth::Config::Overrides::PublicBaseUrl do
  # The canonical set and the tenant registry are process state loaded from
  # config / the datastore; stub the predicates so each example states its own
  # topology instead of depending on whatever the test environment happens to
  # hold.
  #
  #   - canonical_host?      : which hosts are in the canonical set
  #   - from_display_domain  : which hosts are registered custom domains, and
  #                            whether the record is TXT-verified (finding
  #                            G-01 requires a positive, VERIFIED record)
  #   - canonical_host /      : the request-independent canonical fallback the
  #     canonical_base_url       overrides use when the resolver declines
  before do
    allow(Onetime::Middleware::DomainStrategy).to receive(:canonical_host?) do |host|
      canonical_hosts.any? do |authority|
        Onetime::Utils::DomainParser.hostname_matches?(authority, host)
      end
    end
    allow(Onetime::Middleware::DomainStrategy)
      .to receive(:canonical_domains).and_return(canonical_hosts)

    allow(Onetime::CustomDomain).to receive(:from_display_domain) do |host|
      if verified_custom_hosts.include?(host.to_s)
        double('CustomDomain', verified: true, serving_authorized?: true)
      elsif unverified_custom_hosts.include?(host.to_s)
        double('CustomDomain', verified: false, serving_authorized?: true)
      elsif orphan_custom_hosts.include?(host.to_s)
        # A real record with no organization, verified and resolving.
        Onetime::CustomDomain.new(display_domain: host.to_s).tap do |record|
          record.ownership_verified = true
          record.resolving          = true
        end
      end
    end

    allow(Auth::PublicHost).to receive(:canonical_host).and_return('onetimesecret.com')
    allow(Auth::PublicHost).to receive(:canonical_base_url).and_return('https://onetimesecret.com')
  end

  let(:canonical_hosts) { ['onetimesecret.com'] }
  let(:verified_custom_hosts) { ['secret.asi.nz', 'local-secrets4.afb.pet'] }
  let(:unverified_custom_hosts) { [] }
  let(:orphan_custom_hosts) { [] }

  # A Rack env in the shape DetectHost + DomainStrategy leave behind.
  #
  # @param host [String] the HTTP authority (what a rewriting proxy replaces)
  # @param display_domain [String, nil] env['onetime.display_domain']
  # @param scheme [String] forwarded scheme
  def env_for(host:, display_domain: nil, scheme: 'https', path: '/auth/login')
    env = Rack::MockRequest.env_for("#{scheme}://#{host}#{path}", 'HTTP_HOST' => host)
    env['HTTP_X_FORWARDED_PROTO'] = scheme
    env['onetime.display_domain'] = display_domain unless display_domain.nil?
    env
  end

  describe Auth::PublicHost do
    describe '.resolve' do
      it 'returns the display domain on a registered custom domain' do
        env = env_for(host: 'nz.onetime.co', display_domain: 'secret.asi.nz')
        expect(described_class.resolve(env)).to eq('secret.asi.nz')
      end

      it 'declines when the display domain is in the canonical set' do
        env = env_for(host: 'onetimesecret.com', display_domain: 'onetimesecret.com')
        expect(described_class.resolve(env)).to be_nil
      end

      it 'declines when the middleware did not run' do
        expect(described_class.resolve(env_for(host: 'example.com'))).to be_nil
      end

      # Finding G-01, vector A: display_domain is written for ANY syntactically
      # valid host, so a non-canonical host with no tenant record must NOT be
      # honored — otherwise a genuine service email links to an attacker origin.
      it 'declines a non-canonical host with no registered custom domain' do
        env = env_for(host: 'attacker.evil.example', display_domain: 'attacker.evil.example')
        expect(described_class.resolve(env)).to be_nil
      end

      # Registration is not ownership: anyone can create a record for a host
      # they don't control. Until the TXT challenge verifies, auth links must
      # stay on the canonical host.
      it 'declines a registered custom domain that is not TXT-verified' do
        unverified_custom_hosts << 'pending.tenant.example'
        env = env_for(host: 'nz.onetime.co', display_domain: 'pending.tenant.example')
        expect(described_class.resolve(env)).to be_nil
      end

      # A record with no organization is never served
      # (CustomDomain#serving_authorized?), whatever its verified flag says.
      it 'declines a verified custom domain that has no organization' do
        orphan_custom_hosts << 'secrets.orphan-tenant.com'
        env = env_for(host: 'nz.onetime.co', display_domain: 'secrets.orphan-tenant.com')

        expect(Onetime::CustomDomain.from_display_domain('secrets.orphan-tenant.com').verified).to be(true)
        expect(described_class.resolve(env)).to be_nil
      end

      # Fail CLOSED: a datastore failure must never widen the accepted hosts.
      it 'declines (fails closed) when the tenant lookup raises' do
        allow(Onetime::CustomDomain).to receive(:from_display_domain)
          .and_raise(Redis::BaseError.new('boom'))
        env = env_for(host: 'nz.onetime.co', display_domain: 'secret.asi.nz')
        expect(described_class.resolve(env)).to be_nil
      end
    end

    describe '.webauthn_host and .webauthn_base_url' do
      it 'uses the classified public subdomain instead of a rewritten backend host' do
        env = env_for(host: 'app.internal', display_domain: 'eu.onetimesecret.com')
        env['onetime.domain_strategy'] = :subdomain

        expect(described_class.webauthn_host(env)).to eq('eu.onetimesecret.com')
        expect(described_class.webauthn_base_url(env)).to eq('https://eu.onetimesecret.com')
      end

      it 'uses the stashed custom-domain classification without another datastore lookup' do
        env = env_for(host: 'app.internal', display_domain: 'secret.asi.nz')
        env['onetime.domain_strategy'] = :custom
        env['onetime.custom_domain'] = double('CustomDomain')
        expect(Onetime::CustomDomain).not_to receive(:from_display_domain)

        expect(described_class.webauthn_host(env)).to eq('secret.asi.nz')
      end

      it 'refuses an unresolved custom or invalid classification' do
        unresolved = env_for(host: 'app.internal', display_domain: 'tenant.example')
        unresolved['onetime.domain_strategy'] = :custom
        invalid = env_for(host: 'app.internal', display_domain: 'attacker.example')
        invalid['onetime.domain_strategy'] = :invalid

        expect(described_class.webauthn_host(unresolved)).to be_nil
        expect(described_class.webauthn_host(invalid)).to be_nil
      end
    end

    describe '.canonical_request_host' do
      it 'returns a trusted candidate that is a member of the canonical set' do
        env = env_for(host: 'onetimesecret.com', display_domain: 'onetimesecret.com')
        expect(described_class.canonical_request_host(env)).to eq('onetimesecret.com')
      end

      it 'declines a non-canonical candidate (no widening past the allowlist)' do
        env = env_for(host: 'attacker.evil.example', display_domain: 'attacker.evil.example')
        expect(described_class.canonical_request_host(env)).to be_nil
      end

      # The raw authority is never a source: without a trusted candidate
      # (display_domain / DetectHost result) there is nothing to accept, even
      # when the Host header itself names a canonical host.
      it 'declines when the middleware left no trusted candidate' do
        expect(described_class.canonical_request_host(env_for(host: 'onetimesecret.com')))
          .to be_nil
      end

      # `canonical_host?` is port-INSENSITIVE, but the selected candidate is
      # resolved back to the trusted configured authority, including its port.
      it 'returns the configured canonical authority with its port' do
        canonical_hosts << 'localhost:7143'
        env = env_for(host: 'localhost:7143', display_domain: 'localhost:7143', scheme: 'http')
        expect(described_class.canonical_request_host(env)).to eq('localhost:7143')
      end
    end

    describe '.base_url' do
      it 'builds from the public host, never the rewritten authority' do
        env = env_for(host: 'nz.onetime.co', display_domain: 'secret.asi.nz')
        expect(described_class.base_url(env)).to eq('https://secret.asi.nz')
      end

      it 'preserves a non-default port' do
        env = env_for(host: 'localhost:7143', display_domain: 'local-secrets4.afb.pet',
                      scheme: 'http')
        expect(described_class.base_url(env)).to eq('http://local-secrets4.afb.pet:7143')
      end

      it 'follows the forwarded scheme when TLS terminates at the proxy' do
        env = env_for(host: 'nz.onetime.co', display_domain: 'secret.asi.nz')
        env['rack.url_scheme'] = 'http'
        expect(described_class.base_url(env)).to eq('https://secret.asi.nz')
      end

      it 'returns nil rather than a canonical URL when it declines' do
        expect(described_class.base_url(env_for(host: 'example.com'))).to be_nil
      end
    end

    # Canonical candidates are matched port-insensitively, then resolved back
    # to the configured authority. Its explicit port takes precedence over the
    # request authority; without one, the existing request-port behavior stays.
    describe '.canonical_request_base_url' do
      it 'retains a configured non-default port with a doubled Host header' do
        canonical_hosts << 'localhost:7143'
        env = env_for(host: 'localhost:7143', display_domain: 'localhost', scheme: 'http')
        env['HTTP_HOST'] = 'localhost:7143, localhost:7143'

        expect(described_class.canonical_request_base_url(env)).to eq('http://localhost:7143')
      end

      it 'omits a configured scheme-default port instead of using the request port' do
        canonical_hosts.replace(['onetimesecret.com:443'])
        allow(described_class).to receive(:canonical_host).and_return('onetimesecret.com:443')
        env = env_for(host: 'onetimesecret.com:8443', display_domain: 'onetimesecret.com')

        expect(described_class.canonical_request_base_url(env)).to eq('https://onetimesecret.com')
      end

      it 'does not let a request-supplied port override the configured authority' do
        canonical_hosts << 'secrets.internal:8443'
        env = env_for(host: 'secrets.internal:9443', display_domain: 'secrets.internal:9443')

        expect(described_class.canonical_request_base_url(env)).to eq('https://secrets.internal:8443')
      end

      # RFC 3986 §3.2.2: the normalizer returns an IPv6 literal bare, and a
      # bare one cannot carry a port. Re-bracket before appending.
      it 'brackets an IPv6 literal so the authority stays parseable' do
        canonical_hosts << '[2001:db8::1]:7143'
        env = env_for(host: '[2001:db8::1]:7143', display_domain: '[2001:db8::1]:7143',
                      scheme: 'http')
        expect(described_class.canonical_request_base_url(env)).to eq('http://[2001:db8::1]:7143')
      end
    end

    # The one chain both consumers read (#4517): Rodauth's base_url override
    # and OmniAuth's full_host. Tier order is the contract; the raw authority
    # is never a tier.
    describe '.allowlisted_base_url' do
      it 'tier 1: builds on a verified tenant host with the request scheme and port' do
        env = env_for(host: 'localhost:7143', display_domain: 'secret.asi.nz', scheme: 'http')
        expect(described_class.allowlisted_base_url(env)).to eq('http://secret.asi.nz:7143')
      end

      it 'tier 2: builds on the request own canonical host with the request scheme and port' do
        canonical_hosts << 'eu.onetimesecret.com'
        env = env_for(host: 'origin.internal:8443', display_domain: 'eu.onetimesecret.com')
        expect(described_class.allowlisted_base_url(env)).to eq('https://eu.onetimesecret.com:8443')
      end

      it 'tier 3: builds on the configured canonical origin when no trusted candidate is allowlisted' do
        env = env_for(host: 'attacker.evil.example', display_domain: 'attacker.evil.example')
        expect(described_class.allowlisted_base_url(env)).to eq('https://onetimesecret.com')
      end

      it 'tier 3: builds on the configured canonical origin when the middleware did not run' do
        expect(described_class.allowlisted_base_url(env_for(host: 'example.com')))
          .to eq('https://onetimesecret.com')
      end

      it 'declines only when site.host is unconfigured too' do
        allow(described_class).to receive(:canonical_base_url).and_return(nil)
        expect(described_class.allowlisted_base_url(env_for(host: 'example.com'))).to be_nil
      end

      # #4517: a doubled Host reaches Rack verbatim once StripForwardedHost has
      # removed the forwarded header. It is not a source here.
      it 'never reads the raw authority', :aggregate_failures do
        env = env_for(host: 'onetimesecret.com', display_domain: 'onetimesecret.com')

        env['HTTP_HOST'] = 'onetimesecret.com, onetimesecret.com'
        # Rack 3.2.8 (GHSA-2j8w-xcrc-x985) no longer passes an invalid
        # authority through: host_with_port is nil and base_url falls back to
        # SERVER_NAME. The doubled value is still in the env, where anything
        # reading HTTP_HOST directly would pick it up.
        expect(env['HTTP_HOST']).to include(', ')
        expect(Rack::Request.new(env).host_with_port).to be_nil
        expect(described_class.allowlisted_base_url(env)).to eq('https://onetimesecret.com')
      end
    end

    describe '.credential_base_url' do
      let(:env) { env_for(host: 'nz.onetime.co', display_domain: 'secret.asi.nz') }
      let(:recipient) { { id: 7, external_id: 'recipient-extid' } }
      let(:organization) { instance_double(Onetime::Organization, objid: 'domain-org') }
      let(:signup_domain_id) { 'domain-1' }
      let(:customer) do
        instance_double(Onetime::Customer, objid: 'recipient-customer', signup_domain_id: signup_domain_id)
      end
      let(:domain) do
        instance_double(Onetime::CustomDomain, identifier: 'domain-1', verified: true, serving_authorized?: true, primary_organization: organization)
      end
      let(:membership) { instance_double(Onetime::OrganizationMembership, active?: true, can_access_domain?: true) }

      before do
        allow(Onetime::Middleware::DomainStrategy).to receive(:domains_enabled?).and_return(true)
        allow(Onetime::CustomDomain).to receive(:from_display_domain).with('secret.asi.nz').and_return(domain)
        allow(Onetime::Customer).to receive(:find_by_extid).with('recipient-extid').and_return(customer)
        allow(Onetime::OrganizationMembership).to receive(:find_by_org_customer)
          .with('domain-org', 'recipient-customer').and_return(membership)
      end

      it 'retains the tenant for a member whose account was created on the domain' do
        expect(described_class.credential_base_url(env, recipient)).to eq('https://secret.asi.nz')
        expect(described_class.credential_display_host(env, recipient)).to eq('secret.asi.nz')
        expect(membership).to have_received(:can_access_domain?).with(domain).at_least(:once)
      end

      [nil, '', 'domain-2'].each do |other|
        context "when the member's sign-up domain is #{other.inspect}" do
          let(:signup_domain_id) { other }

          it 'uses the canonical origin and branding for credentials', :aggregate_failures do
            expect(described_class.credential_base_url(env, recipient)).to eq('https://onetimesecret.com')
            expect(described_class.credential_display_host(env, recipient)).to eq('onetimesecret.com')
          end

          it 'keeps the tenant for a mail with no credential', :aggregate_failures do
            expect(described_class.notice_base_url(env, recipient)).to eq('https://secret.asi.nz')
            expect(described_class.notice_display_host(env, recipient)).to eq('secret.asi.nz')
          end
        end
      end

      it 'uses the canonical origin when custom domains are off', :aggregate_failures do
        allow(Onetime::Middleware::DomainStrategy).to receive(:domains_enabled?).and_return(false)
        expect(described_class.credential_base_url(env, recipient)).to eq('https://onetimesecret.com')
        expect(described_class.credential_display_host(env, recipient)).to eq('onetimesecret.com')
        expect(described_class.notice_base_url(env, recipient)).to eq('https://onetimesecret.com')
      end

      it 'uses the canonical origin when the recipient has no membership', :aggregate_failures do
        allow(Onetime::OrganizationMembership).to receive(:find_by_org_customer).and_return(nil)
        expect(described_class.credential_base_url(env, recipient)).to eq('https://onetimesecret.com')
        expect(described_class.notice_base_url(env, recipient)).to eq('https://onetimesecret.com')
      end

      it 'uses the canonical origin for inactive membership' do
        allow(membership).to receive(:active?).and_return(false)
        expect(described_class.credential_base_url(env, recipient)).to eq('https://onetimesecret.com')
      end

      it 'uses the canonical origin for a sibling-domain membership' do
        allow(membership).to receive(:can_access_domain?).with(domain).and_return(false)
        expect(described_class.credential_base_url(env, recipient)).to eq('https://onetimesecret.com')
      end

      it 'does not use request or signup data in place of a recipient account' do
        expect(described_class.credential_base_url(env, nil)).to eq('https://onetimesecret.com')
        expect(described_class.credential_base_url(env, { email: 'recipient@example.com' }))
          .to eq('https://onetimesecret.com')
      end

      it 'uses canonical branding and origin when membership lookup fails' do
        allow(Onetime::OrganizationMembership).to receive(:find_by_org_customer).and_raise(Redis::BaseError, 'unavailable')
        expect(described_class.credential_base_url(env, recipient)).to eq('https://onetimesecret.com')
        expect(described_class.credential_display_host(env, recipient)).to eq('onetimesecret.com')
        expect(described_class.allowlisted_base_url(env)).to eq('https://secret.asi.nz')
      end

      it 'refuses an unbound recipient when no canonical origin is configured' do
        allow(Onetime::OrganizationMembership).to receive(:find_by_org_customer).and_return(nil)
        allow(described_class).to receive(:canonical_base_url).and_return(nil)
        expect { described_class.required_credential_base_url!(env, recipient) }
          .to raise_error(described_class::MissingAllowlistedOrigin)
      end
    end

    describe '.allowlisted_host' do
      it 'follows the same tiers as .allowlisted_base_url', :aggregate_failures do
        tenant    = env_for(host: 'nz.onetime.co', display_domain: 'secret.asi.nz')
        canonical = env_for(host: 'onetimesecret.com', display_domain: 'onetimesecret.com')
        unknown   = env_for(host: 'attacker.evil.example', display_domain: 'attacker.evil.example')

        expect(described_class.allowlisted_host(tenant)).to eq('secret.asi.nz')
        expect(described_class.allowlisted_host(canonical)).to eq('onetimesecret.com')
        expect(described_class.allowlisted_host(unknown)).to eq('onetimesecret.com')
      end

      it 'declines only when site.host is unconfigured too' do
        allow(described_class).to receive(:canonical_host).and_return(nil)
        expect(described_class.allowlisted_host(env_for(host: 'example.com'))).to be_nil
      end
    end
  end

  # Exercises the override the way Rodauth does: a real configuration, a real
  # request. The canonical fallback (finding G-01) replaces the former
  # `super()` fallback, so a canonical or unresolved request builds on the
  # canonical host — never on request.host.
  describe 'wired into a Rodauth configuration' do
    # rodauth's post_configure reads a Sequel connection even for routes that
    # never touch the database; nothing here queries it.
    let(:app) do
      db = Sequel.sqlite
      Class.new(Roda) do
        plugin :rodauth do
          enable :login
          db db
          RodauthTestHelper.configure_defaults(self)
          Auth::Config::Overrides::PublicBaseUrl.configure(self)
        end

        route do |r|
          r.get 'probe' do
            "#{rodauth.base_url} #{rodauth.public_display_domain}"
          end
        end
      end
    end

    # @return [Array<String>] [base_url, public_display_domain]
    def probe(**opts)
      _status, _headers, body = app.call(env_for(path: '/probe', **opts))
      body.first.split(' ')
    end

    it 'uses canonical links for an unbound recipient even on a verified custom domain' do
      expect(probe(host: 'nz.onetime.co', display_domain: 'secret.asi.nz'))
        .to eq(['https://onetimesecret.com', 'onetimesecret.com'])
    end

    it 'builds on the canonical host, not request.host, on a canonical request' do
      expect(probe(host: 'onetimesecret.com', display_domain: 'onetimesecret.com'))
        .to eq(['https://onetimesecret.com', 'onetimesecret.com'])
    end

    # A split deployment: the request arrives on a SECONDARY canonical host
    # (link_domains / features.domains.default). Its links build on that host
    # — not rewritten to site.host — while the value still comes from the
    # trusted candidate, never request.host.
    it 'keeps a secondary canonical host on itself instead of rewriting to site.host' do
      canonical_hosts << 'eu.onetimesecret.com'
      expect(probe(host: 'eu.onetimesecret.com', display_domain: 'eu.onetimesecret.com'))
        .to eq(['https://eu.onetimesecret.com', 'eu.onetimesecret.com'])
    end

    it 'builds on the canonical host, not request.host, when the middleware did not run' do
      expect(probe(host: 'example.com')).to eq(['https://onetimesecret.com', 'onetimesecret.com'])
    end

    # The shape the full-auth E2E lane runs in (HOST=localhost:7143, SSL=false,
    # DOMAINS_ENABLED=false). Every `*_email_link` is `base_url` + a path, so a
    # doubled port here ships a dead link in the verification email.
    it 'mints a parseable link when the canonical host is configured with a port' do
      canonical_hosts << 'localhost:7143'
      base_url, display_domain =
        probe(host: 'localhost:7143', display_domain: 'localhost:7143', scheme: 'http')

      expect(base_url).to eq('http://localhost:7143')
      expect { URI.parse("#{base_url}/verify-account?key=abc") }.not_to raise_error
      expect(display_domain).to eq('localhost:7143')
    end

    # Finding G-01, vector B: an attacker sets X-Forwarded-Host on a plain
    # canonical request. The override never reads request.host, so the link
    # must NOT carry the forged host regardless of any middleware.
    it 'ignores a forged X-Forwarded-Host and builds on the canonical host' do
      env = env_for(host: 'onetimesecret.com', display_domain: 'onetimesecret.com',
                    path: '/probe')
      env['HTTP_X_FORWARDED_HOST'] = 'attacker.example'
      _status, _headers, body = app.call(env)
      base_url, display_domain = body.first.split(' ')

      expect(base_url).to eq('https://onetimesecret.com')
      expect(display_domain).to eq('onetimesecret.com')
      expect(base_url).not_to include('attacker.example')
    end
  end

  # RISK-2026-08-14-M03: a recipient with no credential origin (verified
  # tenant host, no canonical origin, no membership) made the magic-link and
  # resend requests raise for an existing account while a missing login got
  # 200. EmailAuthOrigin and VerifyAccountOrigin answer it like a missing
  # account before any key write, as ResetPasswordOrigin does for reset.
  # Integration twin: integration/full_mfa/login_request_credential_origin_spec.rb.
  describe 'recipient-origin guards on the login-request routes', :aggregate_failures do
    let(:db) { create_test_database }
    let(:sent) { [] }

    # Accounts here carry no external_id, so no tenant membership can bind
    # them; with no canonical origin either, every recipient is refused.
    before { allow(Auth::PublicHost).to receive(:canonical_base_url).and_return(nil) }

    def login_request_app(guards:, features: [:json, :login, :reset_password, :email_auth, :verify_account])
      app_db       = db
      deliveries   = sent
      app_features = features
      Class.new(Roda) do
        plugin :sessions, secret: SecureRandom.hex(64)
        plugin :json
        plugin :halt
        plugin :json_parser, content_type_regexp: %r{\Aapplication/json\b}i
        plugin :rodauth do
          db app_db
          enable(*app_features)
          RodauthTestHelper.configure_defaults(self)
          login_column :email
          only_json? true
          require_mail? false
          set_deadline_values? true
          # Like Rodauth's own email builders, each send reads base_url for
          # the link.
          send_reset_password_email { deliveries << :reset_password if base_url }
          send_email_auth_email { deliveries << :email_auth if base_url } if app_features.include?(:email_auth)
          send_verify_account_email { deliveries << :verify_account if base_url } if app_features.include?(:verify_account)
          Auth::Config::Overrides::PublicBaseUrl.configure(self)
          Auth::Config::Overrides::LoginRequestEnumeration.configure(self)
          Auth::Config::Overrides::PublicBaseUrl.configure_recipient_origins(self) if guards
        end

        route(&:rodauth)
      end
    end

    # POST a JSON login to a route on the verified tenant host.
    def post_login(app, path, login)
      status, _headers, body = app.call(
        Rack::MockRequest.env_for(
          "https://nz.onetime.co#{path}",
          method: 'POST',
          input: JSON.generate(login: login),
          'CONTENT_TYPE' => 'application/json',
          'HTTP_ACCEPT' => 'application/json',
          'HTTP_X_FORWARDED_PROTO' => 'https',
        ).merge('onetime.display_domain' => 'secret.asi.nz'),
      )
      [status, JSON.parse(body.join)]
    end

    def seed(email, status_id)
      db[:accounts].insert(email: email, status_id: status_id)
    end

    context 'without the guards (the oracle)' do
      it 'raises for an existing account where a missing login answers 200' do
        app = login_request_app(guards: false)
        seed('member@example.com', AuthTestConstants::STATUS_VERIFIED)

        expect(post_login(app, '/email-auth-request', 'nobody@example.com').first).to eq(200)
        expect { post_login(app, '/email-auth-request', 'member@example.com') }
          .to raise_error(Auth::PublicHost::MissingAllowlistedOrigin)
      end
    end

    context 'with the guards' do
      it 'answers an open account on email-auth-request like a missing login, writing nothing' do
        app      = login_request_app(guards: true)
        id       = seed('member@example.com', AuthTestConstants::STATUS_VERIFIED)
        db[:account_email_auth_keys].insert(id: id, key: 'existing', deadline: Time.now + 7200, email_last_sent: Time.now - 3600)
        original = db[:account_email_auth_keys].where(id: id).first

        answer = post_login(app, '/email-auth-request', 'member@example.com')

        expect(answer.first).to eq(200)
        expect(answer).to eq(post_login(app, '/email-auth-request', 'nobody@example.com'))
        expect(db[:account_email_auth_keys].where(id: id).first).to eq(original)
        expect(sent).to be_empty
      end

      it 'answers an unverified account on verify-account-resend like a missing login, writing nothing' do
        app      = login_request_app(guards: true)
        id       = seed('pending@example.com', AuthTestConstants::STATUS_UNVERIFIED)
        db[:account_verification_keys].insert(id: id, key: 'existing', email_last_sent: Time.now - 3600)
        original = db[:account_verification_keys].where(id: id).first

        answer = post_login(app, '/verify-account-resend', 'pending@example.com')

        expect(answer.first).to eq(200)
        expect(answer).to eq(post_login(app, '/verify-account-resend', 'nobody@example.com'))
        expect(db[:account_verification_keys].where(id: id).first).to eq(original)
        expect(sent).to be_empty
      end

      it 'chains with the enumeration override instead of replacing it' do
        klass = login_request_app(guards: true).rodauth

        expect(klass.ancestors.index(described_class::VerifyAccountOrigin)).to be < klass.ancestors.index(klass)
        expect(klass.instance_method(:verify_account_email_resend).super_method.owner).to eq(klass)
      end
    end

    context 'with only reset_password enabled' do
      it 'prepends only the reset guard' do
        ancestors = login_request_app(guards: true, features: [:json, :login, :reset_password]).rodauth.ancestors

        expect(ancestors).to include(described_class::ResetPasswordOrigin)
        expect(ancestors).not_to include(described_class::EmailAuthOrigin, described_class::VerifyAccountOrigin)
      end
    end
  end
end
