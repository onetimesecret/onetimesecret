# apps/web/core/views/serializers/config_serializer.rb
#
# frozen_string_literal: true

require 'onetime/models/custom_domain/signin_config'
require 'onetime/models/custom_domain/sso_config'
require 'onetime/models/custom_domain'
require 'onetime/secret_sharing_policy'
require 'onetime/secret_lifetime_policy'
require 'onetime/tenant_sso_resolution'

module Core
  module Views
    # Serializes application configuration for the frontend
    #
    # Responsible for transforming server-side configuration settings into
    # a consistent format that can be safely exposed to the frontend.
    #
    # SSO Provider Resolution:
    # The serializer returns domain-aware SSO providers based on request context:
    #   1. If request is from a custom domain with CustomDomain::SsoConfig -> tenant's provider
    #   2. If tenant has no config or is disabled -> platform fallback (if allowed)
    #   3. If fallback disallowed -> empty providers array
    #
    # Resolution Flow:
    #   view_vars['display_domain'] -> CustomDomain.from_display_domain -> CustomDomain::SsoConfig
    #
    module ConfigSerializer
      # Sentinel returned by resolve_domain_id when a datastore read fails.
      # Callers must check for this and render the narrowest surface rather
      # than treating it as "no tenant config" (#4157). Owned by
      # Onetime::TenantSsoResolution, which performs the read.
      DOMAIN_READ_FAILED = Onetime::TenantSsoResolution::DOMAIN_READ_FAILED

      # Serializes configuration data from view variables
      #
      # Transforms server configuration including site settings, feature flags,
      # and environment variables into frontend-safe configuration.
      #
      # @param view_vars [Hash] The view variables containing site configuration
      # @return [Hash] Serialized configuration data
      def self.serialize(view_vars)
        output = output_template

        # NOTE: The keys available in view_vars are defined in initialize_view_vars
        site        = view_vars['site'] || {}
        features    = view_vars['features'] || {}
        development = view_vars['development']
        diagnostics = view_vars['diagnostics']

        output['ui']             = site.dig('interface', 'ui')
        # First-class legal/policy URLs (site.legal, #4278). Consumed by the
        # signup consent links and the branded reveal footer; nil fields mean
        # "not configured" and render no link at all.
        output['legal']          = site['legal'] || {}
        output['api']            = {
          'enabled' => site.dig('interface', 'api', 'enabled') != false,
          'guest_routes' => site.dig('interface', 'api', 'guest_routes') || {},
        }
        authentication = site.fetch('authentication', nil)

        output['authentication'] = if authentication.is_a?(Hash)
                                     authentication.merge(
                                       'set_password_on_verify' =>
                                         Onetime.auth_config.verify_account_loaded? &&
                                         !(Onetime.auth_config.webauthn_enabled? &&
                                           Onetime.auth_config.webauthn_verify_account_enabled?),
                                       'verify_with_passkey' =>
                                         Onetime.auth_config.webauthn_enabled? &&
                                         Onetime.auth_config.webauthn_verify_account_enabled?,
                                     )
                                   end
        output['homepage_mode']  = view_vars['homepage_mode']
        output['secret_options'] = build_secret_options(site, view_vars)
        output['site_host']      = site['host']
        output['support_host']   = site.dig('support', 'host')
        regions                  = features.fetch('regions', {})
        domains                  = features.fetch('domains', {})

        # Only send the regions config when the feature is enabled.
        # Transform jurisdictions to send identifier + i18n key only (no domain data).
        output['regions_enabled'] = regions.fetch('enabled', false)
        output['regions']         = transform_regions(regions) if output['regions_enabled']

        # Only send the allowlisted domains fields when the feature is enabled.
        # The raw config subtree also carries the Approximated credentials
        # (approximated.api_key et al.) and the internal ACME listener — the
        # DNS proxy targets a domain owner needs are served by the
        # authenticated domains API via DomainValidation::Features.safe_dump.
        output['domains_enabled'] = domains.fetch('enabled', false)
        output['domains']         = transform_domains(domains) if output['domains_enabled']

        # Link to the pricing page can be seen regardless of authentication status
        output['billing_enabled'] = OT.billing_config.enabled?
        output['checkout_host']   = OT.billing_config.checkout_host.to_s

        output['frontend_development'] = development['enabled'] || false
        output['frontend_host']        = development['frontend_host'] || ''

        # Branding config for frontend stores. brand_primary_color is nil
        # when BRAND_PRIMARY_COLOR is unset — the frontend fallback chain
        # resolves the default (#3381).
        output['brand_primary_color']         = view_vars['brand_primary_color']
        output['brand_product_name']          = view_vars['brand_product_name']
        output['brand_product_domain']        = view_vars['brand_product_domain']
        output['brand_support_email']         = view_vars['brand_support_email']
        output['brand_corner_style']          = view_vars['brand_corner_style']
        output['brand_font_family']           = view_vars['brand_font_family']
        output['brand_button_text_light']     = view_vars['brand_button_text_light']
        output['brand_logo_url']              = view_vars['brand_logo_url']
        output['brand_logo_dark_url']         = view_vars['brand_logo_dark_url']
        output['brand_logo_alt']              = view_vars['brand_logo_alt']
        output['brand_favicon_url']           = view_vars['brand_favicon_url']
        output['support_email']               = view_vars['support_email']
        output['docs_host']                   = view_vars['docs_host']

        # Pass development config to frontend
        output['development'] = {
          'enabled' => development['enabled'] || false,
        }

        sentry                = diagnostics.fetch('sentry', {})
        output['d9s_enabled'] = Onetime.d9s_enabled
        Onetime.with_diagnostics do
          # Config.after_load merges diagnostics.sentry.defaults into each
          # peer and drops the defaults section, so frontend carries them.
          frontend = sentry.fetch('frontend', {})

          output['diagnostics'] = {
            'sentry' => {
              'dsn' => frontend.fetch('dsn', ''),
              'trackComponents' => frontend.fetch('trackComponents', true),
              'sampleRate' => sentry_sample_rate(frontend['sampleRate']),
              'maxBreadcrumbs' => sentry_max_breadcrumbs(frontend['maxBreadcrumbs']),
              'logErrors' => frontend['logErrors'].nil? || frontend['logErrors'],
              'environment' => OT.env,
              'release' => OT::VERSION.get_build_info,
            },
          }
        end

        # Feature flags for authentication methods
        # Only available in full mode (Rodauth)
        output['features'] = build_feature_flags(view_vars)

        output
      end

      class << self
        # The Sentry sample rate for the frontend, which the bootstrap contract
        # takes as a number in 0..1. A blank SENTRY_SAMPLE_RATE renders as nil
        # and a typo as a String; either would reach the SDK as 0 and drop
        # every event, and a value outside 0..1 fails the contract. Both get
        # the SDK default, 1.0.
        #
        # @param value [Object] diagnostics.sentry.frontend.sampleRate
        # @return [Float]
        def sentry_sample_rate(value)
          rate = Float(value, exception: false)
          rate&.between?(0, 1) ? rate : 1.0
        end

        # @param value [Object] diagnostics.sentry.frontend.maxBreadcrumbs
        # @return [Integer] the value, or the SDK default 5 when it is blank,
        #   not a whole number or negative
        def sentry_max_breadcrumbs(value)
          count = Integer(value, exception: false)
          count && count >= 0 ? count : 5
        end

        # Publish the guest ceiling the server enforces for this request host.
        #
        # The legacy key name is authentication-centric, but the value is
        # intentionally request-boundary-aware:
        #
        # - canonical host: TTL_MAX_ANONYMOUS (7 days by default)
        # - custom host: owning organization's plan lifetime (normally 14/30d)
        #
        # A branded custom-domain guest is unauthenticated but not unaccountable
        # platform traffic; the tenant owns that storage boundary. Keep this on
        # SecretLifetimePolicy with API enforcement so the dropdown and server
        # cannot disagree again.
        #
        # @param site [Hash] site config section
        # @param view_vars [Hash] request-aware view variables
        # @return [Hash, nil] secret_options for the bootstrap payload
        def build_secret_options(site, view_vars)
          secret_options = site['secret_options']
          return secret_options unless secret_options.is_a?(Hash)

          ttl_options = Array(secret_options['ttl_options']).grep(Numeric)
          config_max  = ttl_options.max || 2_592_000
          ceiling     = Onetime::SecretLifetimePolicy.guest_ceiling(
            config_max: config_max,
            domain_strategy: view_vars['domain_strategy'],
            display_domain: view_vars['display_domain'],
          )

          options = secret_options.merge('ttl_max_anonymous' => ceiling)
          domain  = view_vars['custom_domain']
          if view_vars['domain_strategy'].to_s == 'custom' && domain
            options['host_sharing_policy'] = host_sharing_policy(domain, view_vars, ceiling)
          end
          cap_for_demo(options)
        end

        # In demo mode a share is removed at the purge interval, whatever
        # lifetime was asked for (Onetime::DemoMode#cap_lifetime, applied by
        # Receipt.spawn_pair). Publish nothing longer, so the create form
        # neither offers nor preselects a period the share will not get: the
        # default, the guest ceiling and a tenant domain's limit are capped,
        # and longer options are replaced by the interval itself.
        #
        # The form cannot express less than SecretSharingPolicy::MIN_TTL, and
        # a ceiling under it makes the form refuse to submit, so a shorter
        # interval is published as that minimum. The stored lifetime is still
        # the interval.
        #
        # @param options [Hash] secret_options built for this request
        # @return [Hash] the same hash, capped when demo mode is on
        def cap_for_demo(options)
          demo = Onetime.demo_mode
          return options unless demo.enabled?

          limit = [demo.purge_interval, Onetime::SecretSharingPolicy::MIN_TTL].max
          cap   = ->(seconds) { seconds.is_a?(Numeric) ? [seconds, limit].min : seconds }

          options['default_ttl']       = cap.call(options['default_ttl']) if options.key?('default_ttl')
          options['ttl_max_anonymous'] = cap.call(options['ttl_max_anonymous'])
          if options['ttl_options'].is_a?(Array)
            offered = options['ttl_options'].reject { |seconds| seconds.is_a?(Numeric) && seconds > limit }
            offered << limit if offered.size < options['ttl_options'].size && !offered.include?(limit)
            options['ttl_options'] = offered
          end
          host = options['host_sharing_policy']
          host['max_ttl'] = cap.call(host['max_ttl']) if host
          options
        end

        def host_sharing_policy(domain, view_vars, guest_ceiling)
          org    = Onetime::Organization.load(domain.org_id)
          policy = Onetime::SecretSharingPolicy.new(organizations: [org].compact, domains: [domain])
          fields = { 'max_ttl' => host_policy_ttl(policy, guest_ceiling), 'passphrase_required' => policy.passphrase_required? }
          if view_vars['authenticated'] && org&.member?(view_vars['cust'])
            fields['organization_extid']         = org.extid
            fields['domain_passphrase_required'] = domain.brand_settings.passphrase_required?
            fields['recipient_email_mode']       = policy.recipient_email_mode
            fields['recipient_email_domains']    = policy.recipient_email_domains
          end
          fields
        end

        # A retired plan can prevent new creation. Existing links still need
        # the page shell, including the domain's explicit sharing controls.
        def host_policy_ttl(policy, guest_ceiling)
          policy.max_ttl
        rescue StandardError => ex
          raise unless defined?(::Billing::PlanCacheMissError) && ex.is_a?(::Billing::PlanCacheMissError)

          [guest_ceiling, policy.configured_max_ttl].compact.min
        end

        # Provides the base template for configuration serializer output
        #
        # @return [Hash] Template with all possible configuration output fields
        def output_template
          {
            'api' => nil,
            'authentication' => nil,
            'brand_primary_color' => nil,
            'brand_product_name' => nil,
            'brand_product_domain' => nil,
            'brand_support_email' => nil,
            'brand_corner_style' => nil,
            'brand_font_family' => nil,
            'brand_button_text_light' => nil,
            'brand_logo_url' => nil,
            'brand_logo_dark_url' => nil,
            'brand_logo_alt' => nil,
            'brand_favicon_url' => nil,
            'd9s_enabled' => nil,
            'development' => nil,
            'diagnostics' => nil,
            'docs_host' => nil,
            'domains' => nil,
            'domains_enabled' => nil,
            'features' => nil,
            'frontend_development' => nil,
            'frontend_host' => nil,
            'homepage_mode' => nil,
            'legal' => nil,
            'billing_enabled' => nil,
            'checkout_host' => nil,
            'regions' => nil,
            'regions_enabled' => nil,
            'secret_options' => nil,
            'site_host' => nil,
            'support_email' => nil,
            'support_host' => nil,
            'ui' => nil,
          }
        end

        # Build feature flags for authentication methods
        #
        # Feature flags indicate which authentication methods are available
        # based on the current authentication mode (simple vs full).
        # Uses AuthConfig methods which already check full_enabled? internally.
        #
        # @param view_vars [Hash] View variables with request context
        # @return [Hash] Feature flags for frontend consumption
        def build_feature_flags(view_vars)
          features               = view_vars['features'] || {}
          restrict_to_resolution = restrict_to_resolution(view_vars)

          {
            'signin' => resolve_signin(view_vars),
            'lockout' => Onetime.auth_config.lockout_enabled?,
            'password_requirements' => Onetime.auth_config.password_requirements_enabled?,
            'active_sessions' => Onetime.auth_config.active_sessions_enabled?,
            'remember_me' => Onetime.auth_config.remember_me_enabled?,
            'mfa' => Onetime.auth_config.mfa_enabled?,
            'email_auth' => resolve_email_auth(view_vars),
            'webauthn' => Onetime.auth_config.webauthn_enabled?,
            'sso' => build_sso_config(view_vars),
            # Keep the scalar for existing consumers, and carry the resolver's
            # full wire form so :unavailable is not widened to standard mode.
            'restrict_to' => restrict_to_resolution.unavailable? ? nil : restrict_to_resolution.restrict_to,
            'effective_restrict_to' => restrict_to_resolution.to_wire.transform_keys(&:to_s),
            'organizations' => {
              'enabled' => features.dig('organizations', 'enabled') || false,
              'sso_enabled' => features.dig('organizations', 'sso_enabled') || false,
              # The install-wide SAML switch (SAML_ENABLED, #4604), so the
              # per-domain SSO form offers provider_type saml only when the
              # API would accept it. Install-wide, not per-org: it sits here
              # because this block is what gates that form. Fails closed: an
              # unrecognized token (boot already refused it by name) reads
              # as off rather than dropping the page.
              'saml_enabled' => saml_enabled?,
              'custom_mail_enabled' => features.dig('organizations', 'custom_mail_enabled') || false,
              # Whether domain owners can configure per-domain incoming is
              # governed solely by ORGS_INCOMING_SECRETS_ENABLED. The
              # install-wide features.incoming.enabled flag gates the CANONICAL
              # domain's incoming only; ANDing it here would hide the per-domain
              # config UI on a flag-off install, so an entitled custom domain
              # could never reach IncomingConfig.ready?. Same canonical/custom
              # split as RecipientResolver / HomepageConfig#incoming_available?.
              'incoming_secrets_enabled' => features.dig('organizations', 'incoming_secrets_enabled') || false,
              # Whether domain owners can edit homepage network rules. Off
              # stops edits only; stored rules stay enforced either way.
              'homepage_network_rules_ui_enabled' => features.dig('organizations', 'homepage_network_rules_ui_enabled') || false,
              # Whether the per-domain sign-up form offers allow_base_domain;
              # pairs with the base_domain_signup entitlement. Strict like
              # SignupConfig.base_domain_signup_enabled?, so the form and the
              # server agree on a non-boolean value.
              'base_domain_signup_enabled' => features.dig('organizations', 'base_domain_signup_enabled') == true,
              # Default-true contract: only an explicit false disables — a
              # missing key (older config file) must still read as enabled.
              # Compare on the string form so a hand-edited config that yields
              # 'false' (quoted/ERB-stringified) still disables the flag.
              'audit_logs_enabled' => features.dig('organizations', 'audit_logs_enabled').to_s != 'false',
            },
            'secret_activity' => {
              # Same default-true contract as audit_logs_enabled above: only
              # an explicit false pauses collection; compare on the string
              # form for quoted/ERB-stringified 'false'. This is the
              # data-existence axis — audit_logs_enabled is UI exposure.
              'collect_enabled' => features.dig('secret_activity', 'collect').to_s != 'false',
              'max_events' => resolve_secret_activity_max_events(features),
              # Country column on the org Secret Activity trail. DEFAULT-OFF
              # (opt-in) — the inverse polarity of the flags above — gated
              # pending counsel review of org-tier geo exposure (#3989; ADR-021
              # Decision 4). Only an explicit true enables it.
              'geo_country_enabled' => features.dig('secret_activity', 'geo_country_enabled').to_s == 'true',
            },
            # Markdown secrets (display_type). DEFAULT-OFF (opt-in): only an
            # explicit true shows the create forms' Markdown control. The same
            # rule as Secret.display_type_enabled?, which the conceal API and
            # safe_dump enforce; this is only the display gate.
            'markdown' => features.dig('markdown', 'enabled').to_s == 'true',
          }
        end

        # The retention cap actually enforced on the org trail: mirrors the
        # boot-time coercion (ConfigureSecretActivity) and clamp
        # (SecretActivity.configure!) so the UI never advertises a cap the
        # backend ignored.
        def resolve_secret_activity_max_events(features)
          feature = Onetime::Organization::Features::SecretActivity
          max     = Integer(features.dig('secret_activity', 'max_events'))
          [max, feature::MIN_MAX_EVENTS].max
        rescue ArgumentError, TypeError
          Onetime::Organization::Features::SecretActivity::DEFAULT_MAX_EVENTS
        end

        # Wire value of features.restrict_to for the current request context.
        #
        # DISPLAY CONSUMER ONLY (ADR-034#resolution-is-model-owned): resolution itself belongs to
        # SigninConfig.resolve_restrict_to — precedence between global and
        # domain, and the fail-closed degradation of a domain restriction whose
        # method cannot be honored, are decided there and re-derived nowhere.
        # This method's whole job is to gather the two inputs and flatten the
        # result onto the bootstrap payload.
        #
        # features.restrict_to remains the backwards-compatible string-or-null
        # projection. build_feature_flags also emits effective_restrict_to so
        # display consumers retain the resolver's explicit :unavailable state.
        #
        # @param view_vars [Hash] View variables with request context
        # @return [String, nil] the single permitted method, or nil for standard mode
        def resolve_restrict_to(view_vars)
          resolution = restrict_to_resolution(view_vars)
          return nil if resolution.unavailable?

          resolution.restrict_to
        end

        # Resolver output for the current request context.
        #
        # @param view_vars [Hash] View variables with request context
        # @return [Onetime::CustomDomain::SigninConfig::RestrictToResolution]
        def restrict_to_resolution(view_vars)
          domain_id = resolve_domain_id(view_vars)

          # Tri-state handling (#4157): failed read → unavailable (no auth methods).
          if domain_id == DOMAIN_READ_FAILED
            return Onetime::CustomDomain::SigninConfig::RestrictToResolution.new(
              restrict_to: nil,
              state: :unavailable,
              source: :domain_read_failed,
            )
          end

          signin_config = Onetime::CustomDomain::SigninConfig.find_by_domain_id(domain_id) if domain_id
          inherited     = effective_global_restrict_to(view_vars, signin_config, domain_id)

          Onetime::CustomDomain::SigninConfig.resolve_restrict_to(
            inherited.value,
            signin_config,
            # Post-boot availability of the global restriction (ADR-034#degradation-is-fail-closed),
            # asked through the SHARED gatherer so the page cannot answer it
            # differently from the route gate. It briefly did: with only
            # global_restriction_available? here, this page reported
            # `restricted/password` on a custom host with no enabled
            # SigninConfig under a global password restriction, while the gate
            # narrowed through the custom-host capabilities (password defaults
            # OFF there), resolved :unavailable, and 404'd the very routes this
            # page's form posts to (#4139).
            #
            # #4165: pass pin_established so the availability check trusts the
            # SSO pin's own proof instead of re-consulting AuthConfig.
            available: Onetime::CustomDomain::SigninConfig.restriction_available_for_request?(
              inherited.value,
              signin_config,
              domain_id: domain_id,
              custom_host: tenant_domain?(view_vars),
              already_established: inherited.pin_established,
            ),
          )
        end

        # The restriction this REQUEST HOST inherits when no enabled per-domain
        # config speaks — the `global` input to the resolver.
        #
        # The pin POLICY is SigninConfig.inherited_restrict_to (see it for why
        # an SSO-only custom host inherits 'sso' and why the pin may only apply
        # when no enabled domain config speaks). It is shared with the runtime
        # gate (Auth::RestrictTo.global_restrict_to) and the settings API
        # (DomainsAPI signin_config details), so the page cannot inherit a
        # different restriction from the routes it posts to
        # (ADR-034#resolution-is-model-owned). All that is left here is the
        # display side's own request facts: the tenant-host classification and
        # the #4157 read-failure tri-state.
        #
        # @param view_vars [Hash] View variables with request context
        # @param signin_config [Onetime::CustomDomain::SigninConfig, nil]
        # @param domain_id [String, nil, :domain_read_failed] already-resolved CustomDomain objid
        # @return [Onetime::CustomDomain::SigninConfig::InheritedRestriction]
        def effective_global_restrict_to(view_vars, signin_config = nil, domain_id = nil)
          # Tri-state handling (#4157): if domain_id is DOMAIN_READ_FAILED, the
          # caller should have already short-circuited. If we reach here anyway,
          # don't attempt the SSO pin — fall through to global.
          custom_host = tenant_domain?(view_vars) && domain_id != DOMAIN_READ_FAILED

          if custom_host && !signin_config&.enabled?
            domain_id ||= resolve_domain_id(view_vars)
            # Defensive: if the fallback read also failed, skip the SSO pin.
            custom_host = domain_id != DOMAIN_READ_FAILED
          end

          Onetime::CustomDomain::SigninConfig.inherited_restrict_to(
            signin_config,
            domain_id: custom_host ? domain_id : nil,
            custom_host: custom_host,
          )
        end

        # Resolve sign-in availability for the current request context.
        #
        # AND semantics (mirrors resolve_email_auth): a domain may DISABLE
        # sign-in entirely but can never enable it when sign-in is off
        # globally (AUTH_ENABLED + AUTH_SIGNIN). The domain override only
        # ever narrows the global capability.
        #
        # This is the DISPLAY gate: features.signin in the bootstrap lets
        # the public /signin page render a friendly "not available" notice
        # instead of the auth form. The runtime POST gate lives in
        # Core::Controllers::Base#signin_enabled? and resolves through the
        # same custom-domain-aware logic, so the rendered page and the POST
        # handler cannot disagree. Resolution semantics: ADR-024.
        #
        # Custom domains default OFF (opt-in): a custom domain that has not
        # enabled a SigninConfig shows the "not available" notice instead of
        # the password/email form — matching the runtime route gate and the
        # branded masthead. The one exception is SSO: SSO is an independent,
        # explicitly-configured sign-in path (SsoConfig), so when tenant/
        # platform SSO is active we keep the page available so its provider
        # buttons still render even without a SigninConfig. An *enabled*
        # SigninConfig falls through to the shared resolver, preserving the
        # per-domain explicit-disable semantics (#3415), including hiding SSO
        # when the owner set signin_enabled=false. Canonical / subdomain
        # requests follow the global default (ADR-024 invariant #2).
        #
        # @param view_vars [Hash] View variables with request context
        # @return [Boolean] true if sign-in is available
        def resolve_signin(view_vars)
          auth_settings = (view_vars['site'] || {})['authentication'] || {}
          global        = auth_settings['enabled'] && auth_settings['signin']

          domain_id = resolve_domain_id(view_vars)

          # Tri-state handling (#4157): a failed read is not "no tenant config."
          # Render the narrowest surface (no sign-in) rather than falling back
          # to operator defaults during a datastore blip.
          return false if domain_id == DOMAIN_READ_FAILED

          signin_config = Onetime::CustomDomain::SigninConfig.find_by_domain_id(domain_id) if domain_id

          # Anything but a positively-classified operator host, with no opted-in
          # per-domain sign-in: password/email default OFF; keep the page only
          # when SSO is available.
          #
          # The predicate is operator_domain?, NOT tenant_domain? — this is the
          # display half of the pair, and it must branch on whatever
          # Base#signin_enabled? branches on.
          # ADR-024#display-runtime-parity
          if !operator_domain?(view_vars) && !signin_config&.enabled?
            return sso_available?(view_vars)
          end

          Onetime::CustomDomain::SigninConfig.resolve_signin_enabled(global, signin_config)
        end

        # Whether any SSO sign-in method is available for the current request,
        # reusing build_sso_config so tenant SsoConfig, the sso_permitted_for?
        # activation gate, and platform fallback are all honored. Used by
        # resolve_signin to keep a custom domain's /signin page reachable for
        # SSO even when password/email sign-in is default-OFF.
        #
        # @param view_vars [Hash] View variables with request context
        # @return [Boolean] true if SSO providers are available
        def sso_available?(view_vars)
          sso = build_sso_config(view_vars)
          sso.is_a?(Hash) && sso['enabled'] == true
        end

        # Resolve email_auth availability for the current request context.
        #
        # AND semantics (differs from resolve_restrict_to's replace semantics):
        # a domain may DISABLE email_auth but cannot ENABLE it when the global
        # Rodauth route was never mounted. So the domain override only ever
        # narrows the global capability, never widens it.
        #
        # @param view_vars [Hash] View variables with request context
        # @return [Boolean] true if email_auth is available
        def resolve_email_auth(view_vars)
          global    = Onetime.auth_config.email_auth_enabled?
          domain_id = resolve_domain_id(view_vars)

          # Tri-state handling (#4157): failed read → narrow to off.
          return false if domain_id == DOMAIN_READ_FAILED

          signin_config = Onetime::CustomDomain::SigninConfig.find_by_domain_id(domain_id) if domain_id

          Onetime::CustomDomain::SigninConfig.resolve_email_auth_enabled(global, signin_config)
        end

        # Build SSO configuration for frontend
        #
        # Returns domain-aware SSO provider configuration. For custom domains
        # with CustomDomain::SsoConfig, returns the tenant's provider. Otherwise returns
        # platform SSO configuration (from env vars).
        #
        # Resolution priority:
        #   0. AUTH_ENABLED master switch off => disabled, unconditionally
        #   1. CustomDomain::SsoConfig for tenant (if custom domain with domain SSO config)
        #   2. Tenant SSO awaiting domain verification => disabled (#4579)
        #   3. Platform SSO providers (from env vars, if fallback allowed)
        #   4. Disabled (empty providers)
        #
        # @param view_vars [Hash] View variables containing domain context
        # @return [Boolean, Hash] false if disabled, otherwise config hash
        def build_sso_config(view_vars)
          # AUTH_ENABLED master switch: with authentication off there is no
          # SSO surface at all — tenant or platform — so return the disabled
          # shape before resolving anything. The tenant ladder
          # (SsoConfig.tenant_sso_unavailable_reason, rung :auth_disabled)
          # and build_platform_sso_config each enforce this too, but the
          # branches below must not depend on those internal checks: the
          # master switch is this method's own contract, guarded here.
          unless Onetime::CustomDomain::SigninConfig.global_auth_enabled
            return { 'enabled' => false, 'providers' => [] }
          end

          # Try tenant-specific SSO config first (resolve_tenant_sso_config's
          # answer). One resolution for both questions below: view_vars built
          # without a rack env carry none, and a second fresh one would read
          # the domain again.
          resolution    = tenant_sso_resolution(view_vars)
          tenant_config = resolution.sso_config

          if tenant_config
            return build_tenant_sso_response(tenant_config)
          end

          # Tenant SSO waiting only on domain verification (#4579): the
          # omniauth hook refuses every SSO route on this host with
          # sso_domain_unverified, platform providers included, so the
          # fallback below must not render them. Keyed on the domain record
          # the same way the hook is, whatever the host's classification.
          if resolution.awaiting_verification?
            return { 'enabled' => false, 'providers' => [] }
          end

          # No tenant config resolved. Honor the operator's fallback policy:
          # when platform fallback is withheld from tenants, a host that is not
          # positively one of the operator's OWN gets no providers.
          #
          # The predicate is operator_domain?, NOT tenant_domain? — "may this
          # host borrow the platform's SSO providers" is an auth decision, and
          # the platform omniauth routes are host-independent, so a widen here
          # hands out a working sign-in method rather than a rendering detail.
          # ADR-024#operator-defaults-require-positive-classification
          #
          # Tenant-vs-platform SELECTION above is untouched and still keys on
          # domain identity (resolve_tenant_sso_config, via domain_id): a
          # genuinely unknown host has no tenant config to select, and this
          # guard is what decides whether it may fall back.
          if !operator_domain?(view_vars) && !allow_platform_fallback?
            return { 'enabled' => false, 'providers' => [] }
          end

          # Fall back to platform SSO config (from env vars). It remains a
          # sign-in provider on an allowed custom host, but is not a Connect
          # provider: a Connect callback there is intentionally rejected as a
          # cross-surface intent after consuming the user's re-auth proof.
          #
          # Platform SAML is visible only on its pinned platform host, not
          # every operator host and never through custom-domain fallback.

          build_platform_sso_config(
            connectable: !tenant_domain?(view_vars),
            platform_host: platform_saml_host?(view_vars),
          )
        end

        # The install-wide SAML switch for the bootstrap payload (#4604).
        # Onetime::SsoProvider::Saml.enabled? raises on an unrecognized
        # token; the serializer renders every page, so it fails closed.
        #
        # @return [Boolean]
        def saml_enabled?
          Onetime::SsoProvider::Saml.enabled? == true
        rescue StandardError
          false
        end

        # Whether this request is positively an operator host AND that host is
        # the one the platform SAML ACS is pinned to at boot (site.host).
        # Narrower than operator_domain? on purpose — see build_sso_config —
        # while keeping its positive classification: a :default / :invalid
        # request whose display_domain was sanitized back to the canonical
        # host is not thereby ON the canonical host
        # (ADR-024#operator-defaults-require-positive-classification).
        # display_domain is the detected request host whenever domains are
        # enabled (DomainStrategy), which is the only deployment shape with
        # more than one operator host. Fails closed: a blank, unparseable or
        # unconfigured site.host answers false.
        #
        # @param view_vars [Hash] View variables
        # @return [Boolean]
        def platform_saml_host?(view_vars)
          operator_domain?(view_vars) &&
            Onetime::SsoProvider::Saml.platform_host?(view_vars['display_domain'])
        end

        # Resolve tenant SSO configuration from request context
        #
        # Looks up CustomDomain::SsoConfig (credentials) for the custom domain
        # and gates it on SigninConfig.sso_permitted_for? — the shared
        # activation authority. Tenant SSO config is returned only when the
        # credentials store is enabled AND the SigninConfig permits SSO. Both
        # conditions are expressed through SsoConfig.tenant_sso_available_for?
        # (which also enforces the AUTH_ENABLED master switch), the single
        # source of truth this display half of the parity gate shares with the
        # branded-masthead link gate
        # (Core::Views::DomainSerializer#effective_signin_enabled?) and with
        # the runtime half in apps/web/auth/config/hooks/omniauth_tenant.rb,
        # which consults the same predicate. SigninConfig.sso_enabled
        # governs the TENANT's SSO only; build_sso_config's platform-fallback
        # policy is unchanged.
        #
        # Single-read contract: the record is loaded exactly once and handed
        # to the availability check via its sso_config: pass-through, so the
        # verdict and the returned record are the same object. Checking first
        # and re-loading after would leave a window where an operator
        # disabling or deleting the SsoConfig between the two reads passes the
        # check but returns nil — and build_sso_config would then silently
        # fall through to platform fallback for a domain that had tenant SSO
        # a moment earlier. The ladder (and that contract) now lives in
        # Onetime::TenantSsoResolution, resolved ONCE per request and shared
        # with AuthenticationSerializer#tenant_sso_enforced? and with
        # Onetime::Middleware::TenantCspExtras, which widens CSP form-action
        # with this same record's IdP origin (#4173) — the button and the
        # policy that lets its POST leave can no longer disagree. Tri-state
        # (#4157) is handled inside: a failed read yields nil here, the
        # narrowest surface.
        #
        # @param view_vars [Hash] View variables
        # @return [Onetime::CustomDomain::SsoConfig, nil] Config if found and enabled
        def resolve_tenant_sso_config(view_vars)
          tenant_sso_resolution(view_vars).sso_config
        end

        # The request-scoped tenant SSO resolution carried by view_vars
        # (installed by Core::Views::InitializeViewVars from the rack env), or
        # a fresh unshared one when view_vars was built without an env — same
        # answers, sharing is all that is lost.
        #
        # @param view_vars [Hash] View variables
        # @return [Onetime::TenantSsoResolution]
        def tenant_sso_resolution(view_vars)
          Onetime::TenantSsoResolution.from_view_vars(view_vars)
        end

        # Resolve domain identifier from view variables
        #
        # Returns the CustomDomain identifier when the lookup succeeds,
        # nil when the display_domain is blank or the domain doesn't exist,
        # or DOMAIN_READ_FAILED when the datastore read fails.
        #
        # Callers MUST check for DOMAIN_READ_FAILED and render the narrowest
        # surface (omit sign-in affordances) rather than treating a failed
        # read as "no tenant config" (#4157).
        #
        # Resolved once per request and memoized (Onetime::TenantSsoResolution),
        # so the four callers below — restrict_to, signin, email_auth and the
        # tenant SSO selection — all key on the SAME domain identity instead
        # of racing four independent reads.
        #
        # @param view_vars [Hash] View variables
        # @return [String, nil, :domain_read_failed]
        def resolve_domain_id(view_vars)
          tenant_sso_resolution(view_vars).domain_id
        end
        # ASYMMETRIC WITH THE GATES ON PURPOSE (#4139). The runtime gates raise
        # Onetime::SigninPolicyUnavailable when this same read fails, because a
        # gate that cannot read the policy must not decide. This is the DISPLAY
        # half: we return DOMAIN_READ_FAILED so callers can render the narrowest
        # surface (no sign-in affordance) rather than falling back to operator
        # defaults. The gate still catches any form submission with a 503, but
        # now the display layer agrees: unknown tenant policy means no sign-in
        # form, not the operator's default (#4157).

        # Check if request is from a tenant/custom domain
        #
        # @param view_vars [Hash] View variables
        # @return [Boolean] true if on a custom domain
        def tenant_domain?(view_vars)
          strategy = view_vars['domain_strategy']
          strategy == :custom
        end

        # Whether this request is positively classified as one of the operator's
        # OWN hosts, and may therefore inherit operator auth defaults.
        # ADR-024#identity-predicates-are-not-auth-gates
        #
        # The complement of tenant_domain? is NOT this: :invalid and nil
        # are neither operator hosts nor tenant hosts, and must be treated as
        # tenant-safe for auth while staying non-tenant for branding/routing.
        #
        # SigninConfig.operator_host? owns the classification list so this page
        # and the runtime gates cannot disagree about it.
        #
        # @param view_vars [Hash] View variables
        # @return [Boolean] true on :canonical / :subdomain
        def operator_domain?(view_vars)
          Onetime::CustomDomain::SigninConfig.operator_host?(view_vars['domain_strategy'])
        end

        # Check if platform fallback is allowed for tenant domains
        #
        # When true, custom domains without CustomDomain::SsoConfig use platform SSO.
        # When false, such domains see no SSO buttons.
        #
        # @return [Boolean] true if fallback allowed (default: false)
        def allow_platform_fallback?
          Onetime.auth_config.allow_platform_fallback_for_tenants?
        end

        # Build SSO response for tenant configuration
        #
        # @param config [Onetime::CustomDomain::SsoConfig] Tenant SSO config
        # @return [Hash] SSO config hash for frontend
        def build_tenant_sso_response(config)
          provider = {
            'route_name' => config.platform_route_name,
            'display_name' => config.display_name.to_s,
          }

          {
            'enabled' => true,
            'enforce_sso_only' => config.enforce_sso_only?,
            'providers' => [provider],
            'connect_providers' => [provider],
          }
        end

        # Transform domains config for frontend consumption
        #
        # Allowlist, not blocklist: the features.domains subtree includes the
        # Approximated proxy credentials and the internal ACME endpoint
        # config, which must never reach the bootstrap payload. The frontend
        # consumes validation_strategy (src/utils/features.ts) and the
        # optional require_verified/default fields; everything else stays
        # server-side.
        #
        # validation_strategy goes out under its canonical name: the config
        # accepts aliases and any letter case ("caddy", "External"), and the
        # frontend matches canonical names only.
        #
        # @param domains [Hash] Raw domains config from features
        # @return [Hash] Frontend-safe domains fields
        def transform_domains(domains)
          {
            'enabled' => domains.fetch('enabled', false),
            'require_verified' => domains.fetch('require_verified', false),
            'default' => domains['default'],
            'validation_strategy' => Onetime::DomainValidation::Features
              .effective_strategy_name(domains['validation_strategy']),
          }
        end

        # Transform regions config for frontend consumption
        #
        # Passes through identifier, domain, icon, and i18n key.
        # Domain is public (users navigate to it directly).
        # Icons are optional; frontend falls back to src/sources/jurisdictions.ts.
        #
        # @param regions [Hash] Raw regions config from features
        # @return [Hash] Transformed regions with jurisdiction data
        def transform_regions(regions)
          jurisdictions = regions.fetch('jurisdictions', [])

          transformed_jurisdictions = jurisdictions.map do |j|
            identifier     = j['identifier'].to_s
            result         = {
              'identifier' => identifier,
              'domain' => j['domain'].to_s,
              'display_name_i18n_key' => j['display_name_i18n_key'] ||
                                         "web.regions.jurisdictions.#{identifier.downcase}.name",
            }
            result['icon'] = j['icon'] if j['icon'].is_a?(Hash)
            result
          end

          {
            'enabled' => regions.fetch('enabled', false),
            'current_jurisdiction' => regions['current_jurisdiction'],
            'jurisdictions' => transformed_jurisdictions,
          }
        end

        # Build platform SSO configuration from environment variables
        #
        # This is the original behavior - reading SSO providers from
        # AuthConfig which derives them from environment variables.
        #
        # Also gated on the AUTH_ENABLED master switch as defense in depth:
        # build_sso_config (the sole caller today) returns the disabled shape
        # before reaching here, but this builder must never advertise platform
        # providers on its own if it gains another caller — so it re-checks
        # rather than relying on the caller's guard.
        #
        # Platform SAML is offered only on its pinned platform host, never
        # on a custom domain, even if ownership is verified.
        #
        # @param connectable [Boolean] whether this host may initiate Connect
        # @param platform_host [Boolean] whether this is the boot-pinned SAML host

        # @return [Boolean, Hash] false if disabled, otherwise config hash whose
        #   'enabled' is true only when at least one provider survived the
        #   host gate
        def build_platform_sso_config(connectable: true, platform_host: true)
          unless Onetime::CustomDomain::SigninConfig.global_auth_enabled
            return { 'enabled' => false, 'providers' => [] }
          end

          return false unless Onetime.auth_config.sso_enabled?

          providers = Onetime.auth_config.sso_providers.filter_map do |provider|
            route_name = provider['route_name'].to_s
            next unless Onetime::SsoProvider::Registry.platform_route_available_on_host?(
              route_name,
              platform_host: platform_host,
            )

            {
              'route_name' => route_name,
              'display_name' => provider['display_name'].to_s,
            }
          end

          # enabled follows the FILTERED list, not sso_enabled?: a host whose
          # only configured provider was withheld above (SAML on a subdomain,
          # a secondary canonical-set host, or any custom domain)
          # has nothing to sign in with, and advertising enabled: true there
          # keeps /signin up as an SSO surface with no button on it.
          {
            'enabled' => providers.any?,
            'providers' => providers,
            'connect_providers' => connectable ? providers : [],
          }
        end
      end

      SerializerRegistry.register(self)
    end
  end
end
