# apps/web/auth/spec/integration/full/omniauth_tenant_helpers_spec.rb
#
# frozen_string_literal: true

# Unit tests for OmniAuthTenant HELPERS module methods
#
# Issue: #2786 - Per-domain SSO credential injection
#
# These tests verify the credential injection, strategy matching,
# options merging, and OIDC memoization clearing logic in isolation.
# No Valkey, no HTTP -- pure Ruby method testing with doubles.
#
# Run:
#   pnpm run test:rspec apps/web/auth/spec/integration/full/omniauth_tenant_helpers_spec.rb

require_relative '../../spec_helper'

# Define the Auth::Config namespace (normally provided by auth app boot).
# Auth::Config MUST be a Rodauth::Auth subclass here, never a plain
# `module Config` or `class Config`: if this file is ever loaded in a process
# that also boots the real app, the application registry reopens
# `class Config < Rodauth::Auth`. A plain module/class fixes the constant to the
# wrong type, so the reopen raises a TypeError ("Config is not a class") and boot
# is marked permanently not-ready for every later spec in the process.
require 'rodauth'

# Load the OmniAuth strategy classes the verifying doubles below reference.
# This spec deliberately skips the app boot, so nothing else in the process
# pulls the provider gems in; without these requires every
# `instance_double(OmniAuth::Strategies::X)` raises NameError.
require 'omniauth_openid_connect'
require 'omniauth-entra-id'
require 'omniauth-github'
require 'omniauth-google-oauth2'

module Auth; end
Auth.const_set(:Config, Class.new(Rodauth::Auth)) unless defined?(Auth::Config)
Auth::Config.const_set(:Hooks, Module.new) unless Auth::Config.const_defined?(:Hooks, false)

# Require Auth::Logging (used by the hook for audit events)
require_relative '../../../lib/logging'

# Require the hook module under test
require_relative '../../../config/hooks/omniauth_tenant'

# The model + fixtures, for the provider-type tripwire and the SAML arm (#4450)
require 'onetime/models/custom_domain/sso_config'
# The request's shared lookup, which refuse_unavailable_domain reads (#4668)
require 'onetime/models/custom_domain/lookup'
require_relative '../../support/domain_sso_test_fixtures'

RSpec.describe Auth::Config::Hooks::OmniAuthTenant do
  let(:helpers) { described_class }

  # Stub Auth::Logging globally -- these are unit tests, not audit tests
  before do
    allow(Auth::Logging).to receive(:log_auth_event)
  end

  # ==========================================================================
  # strategy_matches?
  # ==========================================================================

  describe '.strategy_matches?' do
    context 'with a matching strategy class' do
      it 'returns true for OpenIDConnect strategy matched to :openid_connect' do
        strategy = instance_double(OmniAuth::Strategies::OpenIDConnect)
        allow(strategy).to receive_message_chain(:class, :name).and_return('OmniAuth::Strategies::OpenIDConnect')

        expect(helpers.strategy_matches?(strategy, :openid_connect)).to be true
      end

      it 'returns true for EntraId strategy matched to :entra_id' do
        strategy = instance_double(OmniAuth::Strategies::EntraId)
        allow(strategy).to receive_message_chain(:class, :name).and_return('OmniAuth::Strategies::EntraId')

        expect(helpers.strategy_matches?(strategy, :entra_id)).to be true
      end

      it 'returns true for AzureActivedirectoryV2 (legacy Entra alias)' do
        # rubocop:disable RSpec/VerifiedDoubleReference -- the legacy alias
        # constant no longer exists in the entra-id gem; the string form
        # deliberately skips verification.
        strategy = instance_double('OmniAuth::Strategies::AzureActivedirectoryV2')
        # rubocop:enable RSpec/VerifiedDoubleReference
        allow(strategy).to receive_message_chain(:class, :name).and_return('OmniAuth::Strategies::AzureActivedirectoryV2')

        expect(helpers.strategy_matches?(strategy, :entra_id)).to be true
      end

      it 'returns true for GoogleOauth2 strategy' do
        strategy = instance_double(OmniAuth::Strategies::GoogleOauth2)
        allow(strategy).to receive_message_chain(:class, :name).and_return('OmniAuth::Strategies::GoogleOauth2')

        expect(helpers.strategy_matches?(strategy, :google_oauth2)).to be true
      end

      it 'returns true for GitHub strategy' do
        strategy = instance_double(OmniAuth::Strategies::GitHub)
        allow(strategy).to receive_message_chain(:class, :name).and_return('OmniAuth::Strategies::GitHub')

        expect(helpers.strategy_matches?(strategy, :github)).to be true
      end
    end

    # #4450. Compared by class NAME, so neither this spec nor the hook loads
    # omniauth-saml.
    context 'with SAML' do
      def strategy_named(name)
        double(name).tap { |s| allow(s).to receive_message_chain(:class, :name).and_return(name) }
      end

      it 'returns true for the request-bound subclass' do
        strategy = strategy_named('OmniAuth::Strategies::RequestBoundSAML')

        expect(helpers.strategy_matches?(strategy, :request_bound_saml)).to be true
      end

      # Every SAML-specific gate lives in the subclass. Tenant trust anchors
      # injected into the gem's own strategy would run with none of them.
      it 'returns false for the plain omniauth-saml strategy' do
        strategy = strategy_named('OmniAuth::Strategies::SAML')

        expect(helpers.strategy_matches?(strategy, :request_bound_saml)).to be false
      end
    end

    # Drift tripwire. A provider type whose :strategy has no entry here
    # validates, saves, renders its button — and then 400s provider_mismatch
    # on every login.
    context 'with every configurable tenant provider type' do
      it 'has a STRATEGY_CLASS_MAP entry for the strategy the model dispatches' do
        trio = {
          idp_sso_service_url: 'https://idp.example.com/saml/sso',
          idp_entity_id: 'https://idp.example.com/saml/metadata',
          idp_cert: DomainSsoTestFixtures.saml_cert_pem,
        }

        strategies = Onetime::CustomDomain::SsoConfig::PROVIDER_TYPES.map do |provider_type|
          config = Onetime::CustomDomain::SsoConfig.new(
            domain_id: 'dom_tripwire', provider_type: provider_type, tenant_id: SecureRandom.uuid
          )
          allow(config).to receive_messages(custom_domain: double(extid: 'cd_tripwire'), saml_trio: trio)
          config.to_omniauth_options[:strategy]
        end

        expect(strategies - described_class::STRATEGY_CLASS_MAP.keys).to eq([])
      end
    end

    context 'with a mismatched strategy class' do
      it 'returns false when Google credentials target an OIDC strategy' do
        strategy = instance_double(OmniAuth::Strategies::OpenIDConnect)
        allow(strategy).to receive_message_chain(:class, :name).and_return('OmniAuth::Strategies::OpenIDConnect')

        expect(helpers.strategy_matches?(strategy, :google_oauth2)).to be false
      end

      it 'returns false when Entra credentials target a GitHub strategy' do
        strategy = instance_double(OmniAuth::Strategies::GitHub)
        allow(strategy).to receive_message_chain(:class, :name).and_return('OmniAuth::Strategies::GitHub')

        expect(helpers.strategy_matches?(strategy, :entra_id)).to be false
      end
    end

    context 'with nil or missing inputs' do
      it 'returns false when strategy is nil' do
        expect(helpers.strategy_matches?(nil, :openid_connect)).to be false
      end

      it 'returns false when expected_type is nil' do
        strategy = instance_double(OmniAuth::Strategies::OpenIDConnect)
        allow(strategy).to receive_message_chain(:class, :name).and_return('OmniAuth::Strategies::OpenIDConnect')

        expect(helpers.strategy_matches?(strategy, nil)).to be false
      end

      it 'returns false when both are nil' do
        expect(helpers.strategy_matches?(nil, nil)).to be false
      end

      it 'returns false for an unknown expected_type symbol' do
        strategy = instance_double(OmniAuth::Strategies::OpenIDConnect)
        allow(strategy).to receive_message_chain(:class, :name).and_return('OmniAuth::Strategies::OpenIDConnect')

        expect(helpers.strategy_matches?(strategy, :saml)).to be false
      end
    end
  end

  # ==========================================================================
  # canonical_domain?
  # ==========================================================================

  # ==========================================================================
  # public_host
  # ==========================================================================

  describe '.public_host' do
    # The regression this method exists for: behind Approximated (and any
    # Host-rewriting proxy) request.host is the origin target while the
    # browser's custom domain rides in env['onetime.display_domain'], so a
    # tenant lookup keyed on request.host misses and the SSO POST 302s to
    # auth_error=sso_not_configured.
    def request_double(host:, display_domain:, detected_host: nil)
      env = {}
      env['onetime.display_domain'] = display_domain unless display_domain.nil?
      env[Rack::DetectHost.result_field_name] = detected_host unless detected_host.nil?
      instance_double(Rack::Request, host: host, env: env)
    end

    it 'prefers the display domain over a rewritten Host header' do
      request = request_double(host: 'nz.onetime.co', display_domain: 'nz.metalbaum.com')

      expect(helpers.public_host(request)).to eq('nz.metalbaum.com')
    end

    it 'falls back to request.host when the middleware did not run' do
      request = request_double(host: 'example.com', display_domain: nil)

      expect(helpers.public_host(request)).to eq('example.com')
    end

    it 'falls back to request.host when the display domain is blank' do
      request = request_double(host: 'example.com', display_domain: '')

      expect(helpers.public_host(request)).to eq('example.com')
    end

    # The second half of the same regression: DomainStrategy pins
    # display_domain to the CANONICAL host whenever the domains feature is off
    # (it never classifies the request at all) or a detected host fails
    # validation. Reading that as the public host makes every custom-domain
    # lookup miss — and, because the setup hook then exits early, makes
    # before_omniauth_callback_route skip tenant validation wholesale. Only
    # DetectHost's result still holds the host the browser used.
    context 'when DomainStrategy pinned the display domain to the canonical host' do
      before do
        allow(Onetime::Middleware::DomainStrategy)
          .to receive(:canonical_host?) { |host| host.to_s == 'onetimesecret.com' }
      end

      it 'reads the detected host rather than the canonical pin' do
        request = request_double(
          host: 'onetimesecret.com',
          display_domain: 'onetimesecret.com',
          detected_host: 'nz.metalbaum.com',
        )

        expect(helpers.public_host(request)).to eq('nz.metalbaum.com')
      end

      # Rack 3.2's request.host prefers X-Forwarded-Host/Forwarded from ANY
      # client; DetectHost honors them only behind trusted infrastructure, so
      # it is the fallback and request.host is merely the no-middleware floor.
      it 'still prefers a resolved display domain over the detected host' do
        request = request_double(
          host: 'nz.onetime.co',
          display_domain: 'nz.metalbaum.com',
          detected_host: 'spoofed.example.com',
        )

        expect(helpers.public_host(request)).to eq('nz.metalbaum.com')
      end

      it 'falls back to request.host when DetectHost did not run either' do
        request = request_double(host: 'example.com', display_domain: 'onetimesecret.com')

        expect(helpers.public_host(request)).to eq('example.com')
      end
    end
  end

  describe '.canonical_domain?' do
    it 'returns false for an empty host' do
      expect(helpers.canonical_domain?('')).to be false
    end

    # Split deployment: site.host serves the app while
    # features.domains.default anchors generated links. Both hosts are
    # canonical to the DomainStrategy middleware, so the auth hook must
    # agree — otherwise SSO initiation on site.host resolves as a tenant
    # request and dead-ends in handle_missing_tenant_config.
    context 'with a split-deployment canonical set' do
      before do
        require 'onetime/middleware/domain_strategy'

        allow(OT).to receive(:conf).and_return(
          OT::Config.wrap({
            'site' => { 'host' => 'api.example.com' },
            'features' => { 'domains' => { 'enabled' => true, 'default' => 'secrets.example.com' } },
          }),
        )
        Onetime::Middleware::DomainStrategy.reset!
        Onetime::Middleware::DomainStrategy.configure(enabled: true, default: 'secrets.example.com')
      end

      after do
        Onetime::Middleware::DomainStrategy.reset!
      end

      it 'treats site.host as canonical' do
        expect(helpers.canonical_domain?('api.example.com')).to be true
      end

      it 'treats the default link domain as canonical' do
        expect(helpers.canonical_domain?('secrets.example.com')).to be true
      end

      it 'rejects a host outside the canonical set' do
        expect(helpers.canonical_domain?('tenant.example.org')).to be false
      end
    end
  end

  # ==========================================================================
  # merge_strategy_options
  # ==========================================================================

  describe '.merge_strategy_options' do
    let(:options_hash) { {} }
    let(:strategy) do
      double('strategy').tap do |s|
        allow(s).to receive(:options).and_return(options_hash)
      end
    end

    context 'with flat options' do
      it 'writes simple key/value pairs into strategy.options' do
        helpers.merge_strategy_options(strategy, { issuer: 'https://idp.example.com', pkce: true })

        expect(options_hash[:issuer]).to eq('https://idp.example.com')
        expect(options_hash[:pkce]).to be true
      end
    end

    # #4450. omniauth-saml builds ruby-saml Settings WITHOUT
    # keep_security_attributes, so whatever :security hash the strategy holds
    # REPLACES ruby-saml's defaults and every absent key reads as nil. The
    # tenant arm always supplies the FULL hash; replacement (not a key-by-key
    # merge) is what guarantees the strategy ends up with exactly that set.
    context 'with a nested SAML security hash' do
      let(:registered_security) do
        { want_assertions_signed: false, digest_method: 'sha1', registered_only_key: true }
      end
      let(:options_hash) { { security: registered_security } }

      it 'replaces the registered hash wholesale with the full tenant hash' do
        full = Onetime::SsoProvider::Saml::SECURITY.dup

        helpers.merge_strategy_options(strategy, { security: full })

        expect(options_hash[:security]).to eq(full)
        expect(options_hash[:security]).not_to have_key(:registered_only_key)
        expect(options_hash[:security][:want_assertions_signed]).to be true
      end

      it 'does not mutate the shared frozen constant' do
        helpers.merge_strategy_options(strategy, Onetime::SsoProvider::Saml.hardened_options)

        expect(options_hash[:security]).not_to be(Onetime::SsoProvider::Saml::SECURITY)
        expect(Onetime::SsoProvider::Saml::SECURITY).to be_frozen
      end
    end

    context 'with nested client_options' do
      it 'deep-merges client_options into strategy.options[:client_options]' do
        helpers.merge_strategy_options(
          strategy,
          {
            client_options: { identifier: 'my-client', secret: 'my-secret' },
          },
        )

        expect(options_hash[:client_options][:identifier]).to eq('my-client')
        expect(options_hash[:client_options][:secret]).to eq('my-secret')
      end

      it 'preserves existing client_options keys not in the merge' do
        options_hash[:client_options] = { host: 'existing.example.com' }

        helpers.merge_strategy_options(
          strategy,
          {
            client_options: { identifier: 'new-client' },
          },
        )

        expect(options_hash[:client_options][:host]).to eq('existing.example.com')
        expect(options_hash[:client_options][:identifier]).to eq('new-client')
      end

      it 'overwrites conflicting client_options keys' do
        options_hash[:client_options] = { identifier: 'old-client', secret: 'old-secret' }

        helpers.merge_strategy_options(
          strategy,
          {
            client_options: { identifier: 'new-client' },
          },
        )

        expect(options_hash[:client_options][:identifier]).to eq('new-client')
        expect(options_hash[:client_options][:secret]).to eq('old-secret')
      end

      it 'initializes client_options hash when it does not exist' do
        helpers.merge_strategy_options(
          strategy,
          {
            client_options: { identifier: 'first-client' },
          },
        )

        expect(options_hash[:client_options]).to be_a(Hash)
        expect(options_hash[:client_options][:identifier]).to eq('first-client')
      end
    end

    context 'with mixed flat and nested options' do
      it 'handles both in a single call' do
        helpers.merge_strategy_options(
          strategy,
          {
            issuer: 'https://idp.example.com',
            discovery: true,
            client_options: { identifier: 'cid', secret: 'csecret' },
          },
        )

        expect(options_hash[:issuer]).to eq('https://idp.example.com')
        expect(options_hash[:discovery]).to be true
        expect(options_hash[:client_options][:identifier]).to eq('cid')
        expect(options_hash[:client_options][:secret]).to eq('csecret')
      end
    end
  end

  # ==========================================================================
  # clear_oidc_memoization
  # ==========================================================================

  describe '.clear_oidc_memoization' do
    context 'when strategy has discovery enabled' do
      let(:strategy) do
        obj = Object.new
        obj.instance_variable_set(:@config, { some: 'cached_config' })
        obj.instance_variable_set(:@client, double('OpenIDConnect::Client'))

        # Provide an options hash with discovery: true
        opts = { discovery: true }
        obj.define_singleton_method(:options) { opts }
        obj.define_singleton_method(:respond_to?) { |m, *| m == :options ? true : super(m) }
        obj
      end

      it 'clears @config instance variable' do
        helpers.clear_oidc_memoization(strategy)
        expect(strategy.instance_variable_get(:@config)).to be_nil
      end

      it 'clears @client instance variable' do
        helpers.clear_oidc_memoization(strategy)
        expect(strategy.instance_variable_get(:@client)).to be_nil
      end
    end

    context 'when strategy does not have discovery enabled' do
      let(:strategy) do
        obj  = Object.new
        obj.instance_variable_set(:@config, { some: 'data' })
        obj.instance_variable_set(:@client, double('client'))
        opts = { discovery: false }
        obj.define_singleton_method(:options) { opts }
        obj
      end

      it 'does not clear @config' do
        helpers.clear_oidc_memoization(strategy)
        expect(strategy.instance_variable_get(:@config)).not_to be_nil
      end

      it 'does not clear @client' do
        helpers.clear_oidc_memoization(strategy)
        expect(strategy.instance_variable_get(:@client)).not_to be_nil
      end
    end

    context 'when strategy has no memoized ivars' do
      let(:strategy) do
        obj  = Object.new
        opts = { discovery: true }
        obj.define_singleton_method(:options) { opts }
        obj
      end

      it 'does not raise' do
        expect { helpers.clear_oidc_memoization(strategy) }.not_to raise_error
      end
    end

    context 'when strategy does not respond to options' do
      let(:strategy) { Object.new }

      it 'does not raise' do
        expect { helpers.clear_oidc_memoization(strategy) }.not_to raise_error
      end
    end
  end

  # ==========================================================================
  # platform SAML fallback
  # ==========================================================================

  describe '.handle_missing_tenant_config with platform SAML' do
    let(:options) do
      {
        name: 'saml',
        sp_entity_id: 'urn:example:platform-sp',
        assertion_consumer_service_url: 'https://canonical.example/auth/sso/saml/callback',
        idp_entity_id: 'https://platform-idp.example/metadata',
        idp_cert: 'PLATFORM CERT',
      }
    end
    let(:strategy) do
      double('OmniAuth::Strategies::RequestBoundSAML').tap do |s|
        allow(s).to receive_message_chain(:class, :name).and_return('OmniAuth::Strategies::RequestBoundSAML')
        allow(s).to receive_messages(
          options: options,
          full_host: 'https://tenant.example',
          callback_path: '/auth/sso/saml/callback',
          on_request_path?: true,
        )
      end
    end
    let(:request) { double('Rack::Request', env: { 'omniauth.strategy' => strategy }) }
    let(:session) do
      {
        omniauth_tenant_domain_id: 'stale-domain-id',
        omniauth_tenant_host: 'tenant.example',
      }
    end
    let(:rodauth) do
      double('Rodauth', session: session).tap do |r|
        allow(r).to receive(:redirect) { throw :halt }
      end
    end

    before do
      allow(Onetime.auth_config).to receive(:allow_platform_fallback_for_tenants?).and_return(true)
      allow(Onetime::CustomDomain::SigninConfig).to receive(:global_auth_enabled).and_return(true)
      # No host in this group is site.host or canonical unless a case says so.
      # DomainStrategy's canonical set is nil until the middleware serves a
      # request, so canonical_domain? is pinned explicitly rather than left
      # to that accident.
      allow(Onetime::SsoProvider::Saml).to receive(:platform_host?).and_return(false)
      allow(Onetime::Middleware::DomainStrategy).to receive(:canonical_host?).and_return(false)
    end

    # A CustomDomain record keyed on site.host itself (the host moved onto one
    # a tenant had registered) sends the request down the tenant path, and an
    # absent SsoConfig lands it here. /signin advertises platform SAML on that
    # host (ConfigSerializer#platform_saml_host?), and the boot-time ACS
    # already names it, so the start must proceed with the ACS untouched.
    # PublicHost refuses the whole canonical set, so it must not be the gate.
    context 'when on the pinned platform host with a stale CustomDomain record' do
      before do
        allow(Onetime::SsoProvider::Saml).to receive(:platform_host?).with('canonical.example').and_return(true)
        # Both are canonical-set hosts; only canonical.example is site.host.
        allow(Onetime::Middleware::DomainStrategy).to receive(:canonical_host?)
          .with('canonical.example').and_return(true)
        allow(Onetime::Middleware::DomainStrategy).to receive(:canonical_host?)
          .with('secrets.example').and_return(true)
        allow(Auth::PublicHost).to receive(:resolve).and_return(nil)
      end

      it 'proceeds with platform defaults without rebinding the ACS' do
        result = catch(:halt) do
          helpers.handle_missing_tenant_config('canonical.example', rodauth, request: request)
          :allowed
        end

        expect(result).to eq(:allowed)
        expect(options[:assertion_consumer_service_url]).to eq('https://canonical.example/auth/sso/saml/callback')
        expect(Auth::PublicHost).not_to have_received(:resolve)
        expect(rodauth).not_to have_received(:redirect)
        expect(session).not_to include(:omniauth_tenant_domain_id, :omniauth_tenant_host)
      end

      it 'compares the host the tenant record was resolved by, not the strategy host' do
        # A secondary canonical-set host (link_domains) is not site.host: the
        # pinned ACS does not name it and PublicHost refuses it, so the start
        # is refused exactly as it is without a record.
        catch(:halt) do
          helpers.handle_missing_tenant_config('secrets.example', rodauth, request: request)
        end

        expect(rodauth).to have_received(:redirect).with('/signin?auth_error=sso_not_configured')
        expect(options[:assertion_consumer_service_url]).to eq('https://canonical.example/auth/sso/saml/callback')
      end

      it 'checks the resolved public host against the pinned platform host' do
        catch(:halt) do
          helpers.handle_missing_tenant_config('canonical.example', rodauth, request: request)
        end

        expect(Onetime::SsoProvider::Saml).to have_received(:platform_host?).with('canonical.example')
      end

      # /signin on site.host is an operator host, so ConfigSerializer
      # #build_sso_config advertises platform SAML there WITHOUT consulting
      # allow_platform_fallback_for_tenants? (the policy governs tenant hosts
      # only). The runtime path reaches this helper because omniauth_setup
      # reads the stale record before it asks HELPERS.canonical_domain?, so
      # the helper must not let the tenant policy refuse an operator host.
      it 'proceeds on the pinned platform host even when tenant fallback is denied' do
        allow(Onetime.auth_config).to receive(:allow_platform_fallback_for_tenants?).and_return(false)

        result = catch(:halt) do
          helpers.handle_missing_tenant_config('canonical.example', rodauth, request: request)
          :allowed
        end

        expect(result).to eq(:allowed)
        expect(rodauth).not_to have_received(:redirect)
        expect(options[:assertion_consumer_service_url]).to eq('https://canonical.example/auth/sso/saml/callback')
      end

      # The same operator-host exemption for a host-independent provider: a
      # secondary canonical-set host with a stale record advertises platform
      # OIDC (operator host, no policy consulted), and the request-bound ACS
      # gate does not apply, so the start proceeds under the denied policy.
      it 'proceeds with a host-independent provider on a secondary canonical-set host under the denied policy' do
        allow(Onetime.auth_config).to receive(:allow_platform_fallback_for_tenants?).and_return(false)
        allow(strategy).to receive_message_chain(:class, :name).and_return('OmniAuth::Strategies::OpenIDConnect')

        result = catch(:halt) do
          helpers.handle_missing_tenant_config('secrets.example', rodauth, request: request)
          :allowed
        end

        expect(result).to eq(:allowed)
        expect(rodauth).not_to have_received(:redirect)
      end

      it 'still refuses when the AUTH_ENABLED master switch is off' do
        allow(Onetime::CustomDomain::SigninConfig).to receive(:global_auth_enabled).and_return(false)

        catch(:halt) do
          helpers.handle_missing_tenant_config('canonical.example', rodauth, request: request)
        end

        expect(rodauth).to have_received(:redirect).with('/signin?auth_error=sso_not_configured')
      end
    end

    # Through the REAL Saml.platform_host? (site.host pinned to
    # canonical.example, as ConfigSerializer's spec pins it): a subdomain of
    # the anchor and a secondary canonical-set host are "any other host" to
    # the pinned ACS, exactly as they are to the display gate.
    context 'with the real platform_host? predicate' do
      before do
        allow(Onetime::SsoProvider::Saml).to receive(:platform_host?).and_call_original
        allow(Onetime::SsoProvider::Saml).to receive(:platform_base_url).and_return('https://canonical.example')
      end

      it 'admits site.host itself without a rebind' do
        allow(Auth::PublicHost).to receive(:resolve).and_return(nil)

        result = catch(:halt) do
          helpers.handle_missing_tenant_config('canonical.example', rodauth, request: request)
          :allowed
        end

        expect(result).to eq(:allowed)
        expect(options[:assertion_consumer_service_url]).to eq('https://canonical.example/auth/sso/saml/callback')
      end

      it 'refuses a secondary canonical-set host that carries a stale record' do
        # PublicHost refuses the whole canonical set, so it answers nil here.
        allow(Auth::PublicHost).to receive(:resolve).with(request.env).and_return(nil)

        catch(:halt) do
          helpers.handle_missing_tenant_config('secrets.example', rodauth, request: request)
        end

        expect(rodauth).to have_received(:redirect).with('/signin?auth_error=sso_not_configured')
        expect(options[:assertion_consumer_service_url]).to eq('https://canonical.example/auth/sso/saml/callback')
      end

      it 'refuses a verified record keyed on a subdomain without rebinding the ACS' do
        allow(strategy).to receive(:full_host).and_return('https://eu.canonical.example')
        allow(Auth::PublicHost).to receive(:resolve).with(request.env).and_return('eu.canonical.example')

        result = catch(:halt) do
          helpers.handle_missing_tenant_config('eu.canonical.example', rodauth, request: request)
          :allowed
        end

        expect(result).not_to eq(:allowed)
        expect(rodauth).to have_received(:redirect).with('/signin?auth_error=sso_not_configured')
        expect(options[:assertion_consumer_service_url]).to eq('https://canonical.example/auth/sso/saml/callback')
        expect(options[:sp_entity_id]).to eq('urn:example:platform-sp')
      end

      it 'refuses a subdomain of the anchor whose record is unverified' do
        allow(Auth::PublicHost).to receive(:resolve).with(request.env).and_return(nil)

        catch(:halt) do
          helpers.handle_missing_tenant_config('eu.canonical.example', rodauth, request: request)
        end

        expect(rodauth).to have_received(:redirect).with('/signin?auth_error=sso_not_configured')
        expect(options[:assertion_consumer_service_url]).to eq('https://canonical.example/auth/sso/saml/callback')
      end
    end

    it 'refuses verified custom-domain fallback without changing platform options' do
      allow(Auth::PublicHost).to receive(:resolve).with(request.env).and_return('tenant.example')

      result = catch(:halt) do
        helpers.handle_missing_tenant_config('tenant.example', rodauth, request: request)
        :allowed
      end

      expect(result).not_to eq(:allowed)
      expect(rodauth).to have_received(:redirect).with('/signin?auth_error=sso_not_configured')
      expect(options[:assertion_consumer_service_url]).to eq('https://canonical.example/auth/sso/saml/callback')
      expect(options[:sp_entity_id]).to eq('urn:example:platform-sp')
      expect(options[:idp_entity_id]).to eq('https://platform-idp.example/metadata')
      expect(options[:idp_cert]).to eq('PLATFORM CERT')
      expect(session).not_to include(:omniauth_tenant_domain_id, :omniauth_tenant_host)
    end

    # Callback setup with the tenant markers still pending: the response
    # answers a TENANT flow whose config went away between request and
    # callback (record disabled mid-flow). Continuing with platform defaults
    # would let the retained markers stamp the platform IdP's assertion as a
    # validated tenant callback (and join the tenant org). Refused instead.
    it 'refuses a callback that still carries pending tenant markers and drops them' do
      allow(strategy).to receive(:on_request_path?).and_return(false)
      allow(Auth::PublicHost).to receive(:resolve).with(request.env).and_return('tenant.example')

      catch(:halt) do
        helpers.handle_missing_tenant_config('tenant.example', rodauth, request: request)
      end

      expect(rodauth).to have_received(:redirect).with('/signin?auth_error=sso_not_configured')
      expect(session).not_to include(:omniauth_tenant_domain_id, :omniauth_tenant_host)
      expect(Auth::Logging).to have_received(:log_auth_event).with(
        :omniauth_tenant_no_config,
        level: :warn,
        host: 'tenant.example',
        pending_tenant_flow_dropped: true,
      )
    end

    # The live session stringifies the marker keys; the check must see them
    # in that form too, or a real callback would slip through as fallback.
    it 'sees stringified markers the way the live session hands them back' do
      session.clear
      session['omniauth_tenant_domain_id'] = 'stale-domain-id'
      session['omniauth_tenant_host']      = 'tenant.example'
      allow(strategy).to receive(:on_request_path?).and_return(false)
      allow(Auth::PublicHost).to receive(:resolve).with(request.env).and_return('tenant.example')

      catch(:halt) do
        helpers.handle_missing_tenant_config('tenant.example', rodauth, request: request)
      end

      expect(rodauth).to have_received(:redirect).with('/signin?auth_error=sso_not_configured')
    end

    # An abandoned tenant request leaves more than the two markers behind: the
    # strategy's own request/callback binding (the pending SAML AuthnRequest
    # id, the OAuth/OIDC state). Those are STRING keys, as the strategies
    # write them; the markers are symbols. Both forms are exercised on a plain
    # Hash so a key-form drift in the hook fails here rather than only on the
    # stringifying live session.
    #
    # UNIT COVERAGE ONLY, on purpose. No full_saml_platform spec replays the
    # abandoned tenant SAMLResponse end to end, and the obvious one would not
    # test this: a platform SAML fallback start that completes its request
    # phase overwrites the pending AuthnRequest id (RequestBoundSAML
    # #request_phase), so the abandoned response is refused as an
    # InResponseTo mismatch with or without this delete. The delete only
    # changes the outcome (to saml_no_pending_request) when the superseding
    # platform start is another strategy, such as platform OIDC, or a SAML
    # start refused before it writes a new id. The full_saml_platform lane
    # registers no platform OIDC provider, so an end-to-end spec needs that
    # lane widened first.
    context 'with an abandoned tenant request binding in the session' do
      let(:session) do
        {
          omniauth_tenant_domain_id: 'stale-domain-id',
          omniauth_tenant_host: 'tenant.example',
          'saml_authn_request_id' => '_stale-authn-request-id',
          'omniauth.state' => 'stale-oauth-state',
          account_id: 42,
        }
      end

      before do
        allow(Auth::PublicHost).to receive(:resolve).with(request.env).and_return('tenant.example')
      end

      # Fallback DENIED (the default policy): the refusal drops the pending
      # flow on both phases, the same as the fallback arm does. A binding that
      # outlived a refusal is what the tenant_context_missing belt catches;
      # not leaving one behind is the first line.
      context 'when platform fallback is denied' do
        before do
          allow(Onetime.auth_config).to receive(:allow_platform_fallback_for_tenants?).and_return(false)
        end

        it 'drops the whole pending context with the refusal on the request path' do
          catch(:halt) do
            helpers.handle_missing_tenant_config('tenant.example', rodauth, request: request)
          end

          expect(rodauth).to have_received(:redirect).with('/signin?auth_error=sso_not_configured')
          expect(session).to eq(account_id: 42)
        end

        it 'drops the whole pending context with the refusal on the callback path' do
          allow(strategy).to receive(:on_request_path?).and_return(false)

          catch(:halt) do
            helpers.handle_missing_tenant_config('tenant.example', rodauth, request: request)
          end

          expect(rodauth).to have_received(:redirect).with('/signin?auth_error=sso_not_configured')
          expect(session).to eq(account_id: 42)
        end
      end

      it 'drops the pending SAML request id and OAuth state with the refused request' do
        result = catch(:halt) do
          helpers.handle_missing_tenant_config('tenant.example', rodauth, request: request)
          :allowed
        end

        expect(result).not_to eq(:allowed)
        expect(rodauth).to have_received(:redirect).with('/signin?auth_error=sso_not_configured')
        expect(session).not_to include(
          :omniauth_tenant_domain_id,
          :omniauth_tenant_host,
          'saml_authn_request_id',
          'omniauth.state',
        )
        # Only the flow is superseded; unrelated session state is untouched.
        expect(session).to eq(account_id: 42)
      end

      # THE RULE, callback half (see clear_pending_tenant_context): a tenant
      # flow whose config is gone at the callback drops the whole pending
      # context — markers and binding — and is refused, never run on the
      # platform defaults.
      it 'drops the binding with the stale markers during callback setup and refuses' do
        allow(strategy).to receive(:on_request_path?).and_return(false)

        catch(:halt) do
          helpers.handle_missing_tenant_config('tenant.example', rodauth, request: request)
        end

        expect(rodauth).to have_received(:redirect).with('/signin?auth_error=sso_not_configured')
        expect(session).to eq(account_id: 42)
      end

      it 'preserves an OAuth fallback callback binding on the same custom host' do
        session.delete(:omniauth_tenant_domain_id)
        session.delete(:omniauth_tenant_host)
        allow(strategy).to receive_message_chain(:class, :name).and_return('OmniAuth::Strategies::OpenIDConnect')
        allow(strategy).to receive(:on_request_path?).and_return(false)

        result = catch(:halt) do
          helpers.handle_missing_tenant_config('tenant.example', rodauth, request: request)
          :allowed
        end

        expect(result).to eq(:allowed)
        expect(rodauth).not_to have_received(:redirect)
        expect(session['omniauth.state']).to eq('stale-oauth-state')
      end

      # Old platform-fallback sessions remain invalid even without tenant markers.
      it 'drops a legacy platform SAML fallback binding on a custom-host callback' do
        session.delete(:omniauth_tenant_domain_id)
        session.delete(:omniauth_tenant_host)
        allow(strategy).to receive(:on_request_path?).and_return(false)

        result = catch(:halt) do
          helpers.handle_missing_tenant_config('tenant.example', rodauth, request: request)
          :allowed
        end

        expect(result).not_to eq(:allowed)
        expect(rodauth).to have_received(:redirect).with('/signin?auth_error=sso_not_configured')
        expect(session).to eq(account_id: 42)
      end
    end

    it 'refuses an unknown host' do
      allow(Auth::PublicHost).to receive(:resolve).with(request.env).and_return(nil)

      catch(:halt) do
        helpers.handle_missing_tenant_config('unknown.example', rodauth, request: request)
      end

      expect(rodauth).to have_received(:redirect).with('/signin?auth_error=sso_not_configured')
      expect(options[:assertion_consumer_service_url]).to eq('https://canonical.example/auth/sso/saml/callback')
    end

    it 'does not override ACS when the explicit fallback policy denies access' do
      allow(Onetime.auth_config).to receive(:allow_platform_fallback_for_tenants?).and_return(false)
      allow(Auth::PublicHost).to receive(:resolve)

      catch(:halt) do
        helpers.handle_missing_tenant_config('tenant.example', rodauth, request: request)
      end

      expect(Auth::PublicHost).not_to have_received(:resolve)
      expect(options[:assertion_consumer_service_url]).to eq('https://canonical.example/auth/sso/saml/callback')
    end
  end

  # ==========================================================================
  # inject_tenant_credentials (integration of the above)
  # ==========================================================================

  describe '.inject_tenant_credentials' do
    let(:options_hash) { {} }

    let(:strategy) do
      double('OmniAuth::Strategies::OpenIDConnect').tap do |s|
        allow(s).to receive_message_chain(:class, :name).and_return('OmniAuth::Strategies::OpenIDConnect')
        allow(s).to receive(:options).and_return(options_hash)
        allow(s).to receive(:respond_to?).with(:options).and_return(true)
        allow(s).to receive(:instance_variable_defined?).with(:@config).and_return(false)
        allow(s).to receive(:instance_variable_defined?).with(:@client).and_return(false)
      end
    end

    let(:request) do
      double('Rack::Request').tap do |r|
        allow(r).to receive(:env).and_return({ 'omniauth.strategy' => strategy })
      end
    end

    let(:rodauth) do
      double('Rodauth').tap do |r|
        allow(r).to receive(:throw_error_status)
      end
    end

    let(:sso_config) do
      double(
        'Onetime::CustomDomain::SsoConfig',
        domain_id: 'dom_test_123',
        provider_type: 'oidc',
        to_omniauth_options: {
          strategy: :openid_connect,
          name: 'dom_test_123',
          issuer: 'https://auth.tenant.com',
          discovery: true,
          pkce: true,
          client_options: {
            identifier: 'tenant-client-id',
            secret: 'tenant-client-secret',
          },
        },
      )
    end

    it 'writes tenant credentials into strategy.options' do
      helpers.inject_tenant_credentials(sso_config, request, rodauth)

      expect(options_hash[:issuer]).to eq('https://auth.tenant.com')
      expect(options_hash[:discovery]).to be true
      expect(options_hash[:pkce]).to be true
      expect(options_hash[:client_options][:identifier]).to eq('tenant-client-id')
      expect(options_hash[:client_options][:secret]).to eq('tenant-client-secret')
    end

    it 'does not leak :strategy or :name keys into strategy.options' do
      helpers.inject_tenant_credentials(sso_config, request, rodauth)

      # :strategy and :name are consumed by inject_tenant_credentials,
      # not passed through to the strategy's runtime options
      expect(options_hash).not_to have_key(:strategy)
      expect(options_hash).not_to have_key(:name)
    end

    context 'when strategy type does not match configuration' do
      let(:mismatched_strategy) do
        double('OmniAuth::Strategies::GitHub').tap do |s|
          allow(s).to receive_message_chain(:class, :name).and_return('OmniAuth::Strategies::GitHub')
          allow(s).to receive(:options).and_return({})
        end
      end

      let(:request) do
        double('Rack::Request').tap do |r|
          allow(r).to receive(:env).and_return({ 'omniauth.strategy' => mismatched_strategy })
        end
      end

      it 'calls throw_error_status with 400 provider_mismatch' do
        helpers.inject_tenant_credentials(sso_config, request, rodauth)

        expect(rodauth).to have_received(:throw_error_status).with(
          400,
          'provider_mismatch',
          /SSO provider mismatch/,
        )
      end
    end

    context 'when no strategy is present in the request env' do
      let(:request) do
        double('Rack::Request').tap do |r|
          allow(r).to receive(:env).and_return({ 'omniauth.strategy' => nil })
        end
      end

      it 'returns early without calling throw_error_status' do
        helpers.inject_tenant_credentials(sso_config, request, rodauth)

        expect(rodauth).not_to have_received(:throw_error_status)
      end
    end

    it 'derives no SAML SP identifiers for a non-SAML strategy' do
      helpers.inject_tenant_credentials(sso_config, request, rodauth)

      expect(options_hash).not_to have_key(:sp_entity_id)
      expect(options_hash).not_to have_key(:assertion_consumer_service_url)
    end

    # ────────────────────────────────────────────────────────────────────
    # token_endpoint_auth_method (#4764)
    # ────────────────────────────────────────────────────────────────────
    #
    # merge_strategy_options overwrites only the keys the tenant hash
    # carries, so the real builder (not a double) must be the thing proving
    # that a tenant on the default resets a platform OIDC_CLIENT_AUTH_METHOD.
    context 'with an OIDC tenant config over a platform client_auth_method' do
      let(:options_hash) { { client_auth_method: :client_secret_post, client_options: { identifier: 'platform' } } }

      def oidc_record(token_endpoint_auth_method)
        config = Onetime::CustomDomain::SsoConfig.new(
          domain_id: 'dom_oidc_123',
          provider_type: 'oidc',
          issuer: 'https://idp.tenant.example',
          token_endpoint_auth_method: token_endpoint_auth_method,
        )
        # The encrypted credential pair is irrelevant here; nil reveals as nil.
        allow(config).to receive_messages(custom_domain: double(extid: 'cd_oidc_123'), client_id: nil, client_secret: nil)
        config
      end

      it 'resets a platform client_auth_method to nil when the tenant left the method unset' do
        helpers.inject_tenant_credentials(oidc_record(nil), request, rodauth)

        expect(options_hash).to have_key(:client_auth_method)
        expect(options_hash[:client_auth_method]).to be_nil
      end

      it 'resets it for a blank stored value too' do
        helpers.inject_tenant_credentials(oidc_record(''), request, rodauth)

        expect(options_hash[:client_auth_method]).to be_nil
      end

      it 'installs the tenant selection over the platform one' do
        helpers.inject_tenant_credentials(oidc_record('client_secret_basic'), request, rodauth)

        expect(options_hash[:client_auth_method]).to eq(:basic)
      end
    end

    # ────────────────────────────────────────────────────────────────────
    # SAML (#4450)
    # ────────────────────────────────────────────────────────────────────
    context 'with a SAML tenant config' do
      # What the platform registered: a real platform SAML config, including
      # values a tenant flow must NOT inherit.
      let(:options_hash) do
        {
          idp_entity_id: 'https://platform-idp.example/metadata',
          idp_cert: 'PLATFORM CERT',
          sp_entity_id: 'https://app.example.com/auth/sso/saml/metadata',
          uid_attribute: 'platformEmployeeId',
          security: { want_assertions_signed: false },
        }
      end

      let(:strategy) do
        double('OmniAuth::Strategies::RequestBoundSAML').tap do |s|
          allow(s).to receive_message_chain(:class, :name).and_return('OmniAuth::Strategies::RequestBoundSAML')
          allow(s).to receive_messages(
            options: options_hash,
            full_host: 'https://secrets.tenant.example',
            request_path: '/auth/sso/saml',
            callback_path: '/auth/sso/saml/callback',
          )
          allow(s).to receive(:respond_to?).with(:options).and_return(true)
        end
      end

      let(:sso_config) do
        config = Onetime::CustomDomain::SsoConfig.new(domain_id: 'dom_saml_123', provider_type: 'saml')
        allow(config).to receive_messages(
          custom_domain: double(extid: 'cd_saml_123'),
          saml_trio: {
            idp_sso_service_url: 'https://idp.tenant.example/saml/sso',
            idp_entity_id: 'https://idp.tenant.example/saml/metadata',
            idp_cert: DomainSsoTestFixtures.saml_cert_pem,
          },
        )
        config
      end

      it 'replaces every platform trust anchor with the tenant trio' do
        helpers.inject_tenant_credentials(sso_config, request, rodauth)

        expect(options_hash[:idp_entity_id]).to eq('https://idp.tenant.example/saml/metadata')
        expect(options_hash[:idp_sso_service_url]).to eq('https://idp.tenant.example/saml/sso')
        expect(options_hash[:idp_cert]).to eq(DomainSsoTestFixtures.saml_cert_pem)
      end

      it 'installs the full hardened security hash over the registered one' do
        helpers.inject_tenant_credentials(sso_config, request, rodauth)

        expect(options_hash[:security]).to eq(Onetime::SsoProvider::Saml::SECURITY)
      end

      it 'does not let the platform uid_attribute leak into the tenant flow' do
        helpers.inject_tenant_credentials(sso_config, request, rodauth)

        expect(options_hash[:uid_attribute]).to be_nil
      end

      # The platform sp_entity_id names the canonical host. The tenant's IdP
      # is configured against the tenant's domain.
      it 'derives the SP identifiers from full_host (the PUBLIC host), not the registered value' do
        helpers.inject_tenant_credentials(sso_config, request, rodauth)

        expect(options_hash[:sp_entity_id]).to eq('https://secrets.tenant.example/auth/sso/saml/metadata')
        expect(options_hash[:assertion_consumer_service_url])
          .to eq('https://secrets.tenant.example/auth/sso/saml/callback')
      end

      it 'follows an operator-renamed route' do
        allow(strategy).to receive_messages(request_path: '/auth/sso/okta', callback_path: '/auth/sso/okta/callback')

        helpers.inject_tenant_credentials(sso_config, request, rodauth)

        expect(options_hash[:sp_entity_id]).to eq('https://secrets.tenant.example/auth/sso/okta/metadata')
        expect(options_hash[:assertion_consumer_service_url])
          .to eq('https://secrets.tenant.example/auth/sso/okta/callback')
      end

      it 'never sets :issuer (ruby-saml reads it as OUR SP EntityID)' do
        helpers.inject_tenant_credentials(sso_config, request, rodauth)

        expect(options_hash).not_to have_key(:issuer)
      end

      # A record that cannot produce a usable trio is REFUSED. It must not
      # reach handle_missing_tenant_config, whose platform-fallback arm would
      # run this tenant's login through the platform IdP with the tenant
      # context still pending.
      context 'when the record cannot produce usable options' do
        # The markers, the strategy's own binding (string keys, as the
        # strategies write them), and one unrelated key that must survive.
        let(:session) do
          {
            omniauth_tenant_domain_id: 'dom_saml_123',
            omniauth_tenant_host: 'secrets.tenant.example',
            'saml_authn_request_id' => '_pending-request-id',
            'omniauth.state' => 'pending-state',
            account_id: 42,
          }
        end
        let(:rodauth) do
          double('Rodauth', session: session).tap do |r|
            allow(r).to receive(:redirect) { throw :halt }
            allow(r).to receive(:throw_error_status)
          end
        end

        before do
          allow(sso_config).to receive(:to_omniauth_options)
            .and_raise(Onetime::Problem, 'SAML SSO config for domain dom_saml_123 is unusable: IdP certificate expired on 2020-01-01')
          allow(helpers).to receive(:handle_missing_tenant_config)
        end

        # sso_config_unusable, not sso_not_configured: a record exists and is
        # advertised, so the visitor must be told it is broken, not absent.
        it 'redirects to sso_config_unusable and injects nothing' do
          before_options = options_hash.dup

          catch(:halt) { helpers.inject_tenant_credentials(sso_config, request, rodauth) }

          expect(rodauth).to have_received(:redirect).with('/signin?auth_error=sso_config_unusable')
          expect(options_hash).to eq(before_options)
        end

        it 'never consults the platform-fallback policy' do
          catch(:halt) { helpers.inject_tenant_credentials(sso_config, request, rodauth) }

          expect(helpers).not_to have_received(:handle_missing_tenant_config)
        end

        # The whole pending context, not just the markers: a surviving
        # AuthnRequest id could still be answered once the record is repaired,
        # and with the markers gone that answer would read as a platform
        # sign-in in before_omniauth_callback_route.
        it 'clears the pending tenant markers AND the per-strategy binding so no callback can complete' do
          catch(:halt) { helpers.inject_tenant_credentials(sso_config, request, rodauth) }

          expect(session).not_to include(
            :omniauth_tenant_domain_id,
            :omniauth_tenant_host,
            'saml_authn_request_id',
            'omniauth.state',
          )
          # Only the flow is dropped; unrelated session state is untouched.
          expect(session).to eq(account_id: 42)
        end

        it 'audits at :error with scalars only' do
          catch(:halt) { helpers.inject_tenant_credentials(sso_config, request, rodauth) }

          expect(Auth::Logging).to have_received(:log_auth_event).with(
            :omniauth_tenant_config_unusable,
            level: :error,
            domain_id: 'dom_saml_123',
            provider_type: 'saml',
            error: a_string_matching(/unusable: IdP certificate expired/),
          )
        end
      end
    end
  end

  # ==========================================================================
  # refuse_unverified_tenant_domain (#4579)
  # ==========================================================================

  describe '.refuse_unverified_tenant_domain' do
    let(:custom_domain) { instance_double(Onetime::CustomDomain, identifier: 'dom_unverified_123') }
    let(:sso_config) { instance_double(Onetime::CustomDomain::SsoConfig, provider_type: 'saml') }
    # A tenant flow started while the domain was verified: the markers, the
    # strategy's own binding (string keys, as the strategies write them), and
    # one unrelated key that must survive.
    let(:session) do
      {
        omniauth_tenant_domain_id: 'dom_unverified_123',
        omniauth_tenant_host: 'secrets.tenant.example',
        'saml_authn_request_id' => '_pending-request-id',
        'omniauth.state' => 'pending-state',
        account_id: 42,
      }
    end
    let(:rodauth) do
      double('Rodauth', session: session).tap do |r|
        allow(r).to receive(:redirect) { throw :halt }
      end
    end

    def refuse
      catch(:halt) do
        helpers.refuse_unverified_tenant_domain('secrets.tenant.example', custom_domain, sso_config, rodauth)
      end
    end

    before { allow(helpers).to receive(:handle_missing_tenant_config) }

    # Not sso_not_configured (a record exists) and not sso_config_unusable
    # (nothing is broken): the domain has not verified yet.
    it 'redirects to sso_domain_unverified' do
      refuse

      expect(rodauth).to have_received(:redirect).with('/signin?auth_error=sso_domain_unverified')
    end

    it 'never consults the platform-fallback policy' do
      refuse

      expect(helpers).not_to have_received(:handle_missing_tenant_config)
    end

    # A callback for a flow started before verification lapsed must not
    # complete now, nor later on the platform path once the markers are gone.
    it 'clears the pending tenant markers AND the per-strategy binding' do
      refuse

      expect(session).to eq(account_id: 42)
    end

    it 'audits a distinct event at :warn with scalars only' do
      refuse

      expect(Auth::Logging).to have_received(:log_auth_event).with(
        :omniauth_tenant_domain_unverified,
        level: :warn,
        host: 'secrets.tenant.example',
        domain_id: 'dom_unverified_123',
        provider_type: 'saml',
        pending_tenant_flow_dropped: true,
      )
      expect(Auth::Logging).not_to have_received(:log_auth_event).with(:omniauth_tenant_sso_not_enabled, anything)
    end

    it 'reports no dropped flow when none was pending' do
      session.clear

      refuse

      expect(Auth::Logging).to have_received(:log_auth_event).with(
        :omniauth_tenant_domain_unverified, hash_including(pending_tenant_flow_dropped: false)
      )
      expect(rodauth).to have_received(:redirect).with('/signin?auth_error=sso_domain_unverified')
    end

    # The hook's lookup found no record, but the ladder's own lookup found one
    # created in between and reached :domain_unverified. Still a refusal, not
    # a NoMethodError on the missing record.
    context 'when the hook loaded no record' do
      let(:sso_config) { nil }

      it 'still clears the pending context and redirects' do
        refuse

        expect(session).to eq(account_id: 42)
        expect(Auth::Logging).to have_received(:log_auth_event).with(
          :omniauth_tenant_domain_unverified, hash_including(provider_type: nil)
        )
        expect(rodauth).to have_received(:redirect).with('/signin?auth_error=sso_domain_unverified')
      end
    end
  end

  # ==========================================================================
  # refuse_unavailable_domain (#4668)
  # ==========================================================================

  describe '.refuse_unavailable_domain' do
    let(:lookup_error) { RuntimeError.new('private tenant lookup failure detail') }
    let(:lookup) { Onetime::CustomDomain::Lookup.read_failed('secrets.tenant.example', lookup_error) }
    let(:request) do
      double('Rack::Request', env: { Onetime::CustomDomain::Lookup::ENV_KEY => lookup }, path: '/auth/sso/entra')
    end
    # A tenant flow started while the record was readable: the markers, the
    # strategy's own binding, and one unrelated key that must survive.
    let(:session) do
      {
        omniauth_tenant_domain_id: 'dom_unreadable_123',
        omniauth_tenant_host: 'secrets.tenant.example',
        'saml_authn_request_id' => '_pending-request-id',
        'omniauth.state' => 'pending-state',
        account_id: 42,
      }
    end
    let(:rodauth) do
      double('Rodauth', session: session).tap do |r|
        allow(r).to receive(:redirect) { throw :halt }
      end
    end

    def refuse
      catch(:halt) { helpers.refuse_unavailable_domain('secrets.tenant.example', request, rodauth) }
    end

    # Not sso_failed (OmniAuth's catch-all for an exception in a phase) and
    # not sso_not_configured (no record was found): the record could not be
    # read.
    it 'redirects to domain_unavailable' do
      refuse

      expect(rodauth).to have_received(:redirect).with('/signin?auth_error=domain_unavailable')
    end

    # A callback for a flow started while the record was readable must not
    # complete now, nor later on the platform path once the markers are gone.
    it 'clears the pending tenant markers AND the per-strategy binding' do
      refuse

      expect(session).to eq(account_id: 42)
    end

    it 'audits a distinct event at :error with scalars only' do
      refuse

      expect(Auth::Logging).to have_received(:log_auth_event).with(
        :omniauth_domain_lookup_failed,
        level: :error,
        host: 'secrets.tenant.example',
        path: '/auth/sso/entra',
        error_class: 'RuntimeError',
        error: 'private tenant lookup failure detail',
        pending_tenant_flow_dropped: true,
      )
    end

    # The answer does not depend on what the read raised.
    context 'when the read raised Redis::BaseError' do
      let(:lookup_error) { Redis::BaseError.new('connection lost') }

      it 'redirects the same way and logs the class' do
        refuse

        expect(rodauth).to have_received(:redirect).with('/signin?auth_error=domain_unavailable')
        expect(Auth::Logging).to have_received(:log_auth_event).with(
          :omniauth_domain_lookup_failed, hash_including(error_class: 'Redis::BaseError', error: 'connection lost')
        )
      end
    end

    # A canonical host classifies without a read and publishes nothing.
    context 'when the request carries no lookup' do
      let(:request) { double('Rack::Request', env: {}, path: '/auth/sso/entra') }

      it 'returns without redirecting or touching the session' do
        expect(refuse).to be_nil
        expect(rodauth).not_to have_received(:redirect)
        expect(session).to include(omniauth_tenant_domain_id: 'dom_unreadable_123')
      end
    end

    context 'when the published lookup did not fail' do
      let(:lookup) { Onetime::CustomDomain::Lookup.absent('secrets.tenant.example') }

      it 'returns without redirecting' do
        expect(refuse).to be_nil
        expect(rodauth).not_to have_received(:redirect)
        expect(Auth::Logging).not_to have_received(:log_auth_event).with(:omniauth_domain_lookup_failed, anything)
      end
    end
  end

  # ==========================================================================
  # refuse_if_awaiting_verification (#4579, QA-09)
  # ==========================================================================

  describe '.refuse_if_awaiting_verification' do
    let(:custom_domain) { instance_double(Onetime::CustomDomain, identifier: 'dom_unverified_123') }
    let(:sso_config) { instance_double(Onetime::CustomDomain::SsoConfig, provider_type: 'oidc') }
    let(:rodauth) { double('Rodauth') }

    def refuse_if(reason)
      helpers.refuse_if_awaiting_verification('secrets.tenant.example', custom_domain, sso_config, reason, rodauth)
    end

    before do
      allow(Onetime::CustomDomain::SigninConfig).to receive(:tenant_sso_awaiting_verification?).and_return(false)
      allow(helpers).to receive(:refuse_unverified_tenant_domain)
    end

    # The hook's reason goes to the one predicate that owns the rule, so the
    # ladder is not run a second time on the refusal path.
    it "hands the hook's reason to SigninConfig instead of re-running the ladder" do
      allow(Onetime::CustomDomain::SigninConfig).to receive(:tenant_sso_awaiting_verification?)
        .with('dom_unverified_123', reason: :domain_unverified).and_return(true)

      refuse_if(:domain_unverified)

      expect(helpers).to have_received(:refuse_unverified_tenant_domain)
        .with('secrets.tenant.example', custom_domain, sso_config, rodauth)
    end

    it 'returns without refusing when the domain is not awaiting verification' do
      expect(refuse_if(:sso_not_permitted)).to be_nil

      expect(Onetime::CustomDomain::SigninConfig).to have_received(:tenant_sso_awaiting_verification?)
        .with('dom_unverified_123', reason: :sso_not_permitted)
      expect(helpers).not_to have_received(:refuse_unverified_tenant_domain)
    end
  end

  # ==========================================================================
  # reject_restricted_sso (#4579, SEC-07)
  # ==========================================================================

  describe '.reject_restricted_sso' do
    let(:request) do
      double('Rack::Request', path: '/auth/sso/entra/callback').tap do |r|
        allow(r).to receive(:halt) { |response| throw :halt, response }
      end
    end
    # A tenant flow started while the host still offered SSO: the markers,
    # the strategy's binding (string keys, as the strategies write them), and
    # one unrelated key that must survive.
    let(:session) do
      {
        omniauth_tenant_domain_id: 'dom_sso_only_123',
        omniauth_tenant_host: 'secrets.tenant.example',
        'omniauth.state' => 'pending-state',
        'omniauth.nonce' => 'pending-nonce',
        account_id: 42,
      }
    end
    let(:rodauth) { double('Rodauth', session: session) }

    def reject
      catch(:halt) do
        helpers.reject_restricted_sso('secrets.tenant.example', request, rodauth, :restrict_to_omniauth_rejected)
      end
    end

    it "halts with the router's 404" do
      expect(reject).to eq(Auth::RestrictTo.not_found_response)
    end

    it 'drops the pending tenant markers AND the per-strategy binding' do
      reject

      expect(session).to eq(account_id: 42)
    end

    it 'audits the calling hook with whether a flow was dropped' do
      reject

      expect(Auth::Logging).to have_received(:log_auth_event).with(
        :restrict_to_omniauth_rejected,
        level: :info,
        host: 'secrets.tenant.example',
        path: '/auth/sso/entra/callback',
        pending_tenant_flow_dropped: true,
      )
    end

    # No tenant flow pending: nothing to drop, and a binding without markers
    # (a platform flow) is not this refusal's to touch.
    it 'leaves a session without tenant markers untouched' do
      session.delete(:omniauth_tenant_domain_id)
      session.delete(:omniauth_tenant_host)

      expect(reject).to eq(Auth::RestrictTo.not_found_response)
      expect(session).to eq('omniauth.state' => 'pending-state', 'omniauth.nonce' => 'pending-nonce', account_id: 42)
      expect(Auth::Logging).to have_received(:log_auth_event).with(
        :restrict_to_omniauth_rejected, hash_including(pending_tenant_flow_dropped: false)
      )
    end
  end

  # ==========================================================================
  # drop_expired_tenant_context (#4610)
  # ==========================================================================

  describe '.drop_expired_tenant_context' do
    let(:now)     { 1_800_000_000 }
    let(:max_age) { described_class::PENDING_TENANT_CONTEXT_MAX_AGE }
    let(:session) do
      {
        omniauth_tenant_domain_id: 'domain-id',
        omniauth_tenant_host: 'secrets.tenant.example',
        omniauth_tenant_started_at: now - 30,
        'omniauth_tenant_outcome_generation' => 'captured-generation',
        'omniauth.state' => 'pending-state',
        'saml_authn_request_id' => '_pending-request',
        account_id: 42,
      }
    end

    def drop
      helpers.drop_expired_tenant_context(session, 'secrets.tenant.example', now: now)
    end

    it 'keeps a context inside the age bound' do
      before = session.dup

      expect(drop).to be false
      expect(session).to eq(before)
      expect(Auth::Logging).not_to have_received(:log_auth_event)
    end

    it 'keeps a context exactly at the age bound' do
      session[:omniauth_tenant_started_at] = now - max_age

      expect(drop).to be false
      expect(session).to include(:omniauth_tenant_domain_id, 'saml_authn_request_id')
    end

    it 'drops the markers and the binding once the context is older than the bound' do
      session[:omniauth_tenant_started_at] = now - max_age - 1

      expect(drop).to be true
      expect(session).to eq(account_id: 42)
      expect(Auth::Logging).to have_received(:log_auth_event).with(
        :omniauth_tenant_context_expired,
        level: :info,
        host: 'secrets.tenant.example',
        age_seconds: max_age + 1,
        pending_tenant_flow_dropped: true,
      )
    end

    it 'drops markers that carry no start time' do
      session.delete(:omniauth_tenant_started_at)

      expect(drop).to be true
      expect(session).to eq(account_id: 42)
      expect(Auth::Logging).to have_received(:log_auth_event).with(
        :omniauth_tenant_context_expired, hash_including(age_seconds: nil)
      )
    end

    it 'drops markers whose start time is not an integer' do
      session[:omniauth_tenant_started_at] = (now - 30).to_s

      expect(drop).to be true
      expect(session).to eq(account_id: 42)
    end

    # The callback can reach a server whose clock runs behind the one that
    # started the flow.
    it 'keeps a start time ahead of the clock by no more than the skew allowance' do
      session[:omniauth_tenant_started_at] = now + described_class::PENDING_TENANT_CONTEXT_CLOCK_SKEW

      expect(drop).to be false
      expect(session).to include(:omniauth_tenant_domain_id, 'saml_authn_request_id')
    end

    it 'drops markers whose start time lies further in the future than the skew allowance' do
      session[:omniauth_tenant_started_at] = now + described_class::PENDING_TENANT_CONTEXT_CLOCK_SKEW + 1

      expect(drop).to be true
      expect(session).to eq(account_id: 42)
    end

    it 'reads the string-keyed form the live session stores' do
      session = {
        'omniauth_tenant_domain_id' => 'domain-id',
        'omniauth_tenant_started_at' => now - 30,
      }

      expect(helpers.drop_expired_tenant_context(session, 'secrets.tenant.example', now: now)).to be false
    end

    # No tenant flow pending: a platform flow's binding is not touched.
    it 'leaves a session without tenant markers untouched' do
      session = { 'omniauth.state' => 'pending-state', account_id: 42 }

      expect(helpers.drop_expired_tenant_context(session, 'canonical.example', now: now)).to be false
      expect(session).to eq('omniauth.state' => 'pending-state', account_id: 42)
      expect(Auth::Logging).not_to have_received(:log_auth_event)
    end
  end

  # ==========================================================================
  # inject_saml_sp_identifiers (#4450)
  # ==========================================================================

  describe '.inject_saml_sp_identifiers' do
    it 'leaves a platform (non-injected) strategy of another class untouched' do
      options  = {}
      strategy = double('OmniAuth::Strategies::OpenIDConnect', options: options)
      allow(strategy).to receive_message_chain(:class, :name).and_return('OmniAuth::Strategies::OpenIDConnect')

      helpers.inject_saml_sp_identifiers(strategy)

      expect(options).to be_empty
    end
  end
end
