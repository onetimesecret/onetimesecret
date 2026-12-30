# apps/web/auth/config/hooks/omniauth_tenant.rb
#
# frozen_string_literal: true

require 'onetime/utils/client_ip'

#
# Runtime SSO credential injection for multi-tenant configurations.
#
# This hook resolves tenant-specific SSO credentials from the request's
# PUBLIC host (env['onetime.display_domain'] — see .public_host; NOT the raw
# Host header, which a Host-rewriting proxy replaces with the origin target)
# and injects them into the OmniAuth strategy before authentication begins.
# It enables organizations to configure their own IdP connections without
# requiring platform environment variables.
#
# Flow (domain-based resolution):
#   1. display_domain -> CustomDomain lookup
#   2. CustomDomain.identifier -> CustomDomain::SsoConfig
#   3. SSO config -> omniauth strategy.options injection
#
# Each domain has its own SSO configuration, enabling multi-IdP setups where
# different domains owned by the same organization use different identity providers.
#
# Security Model:
#   - Tenant context (domain_id) stored in session during request phase
#   - Callback validates tenant context matches (prevents redirect attacks)
#   - Missing tenant config may fall back to platform OAuth credentials under
#     `allow_platform_fallback_for_tenants`; platform SAML stays on its pinned host
#   - Tenant SSO waiting only on domain verification is refused on every
#     phase (sso_domain_unverified), with no platform fallback (#4579)
#   - Tenant SSO creates an account only for an address inside a custom
#     domain the organization has proven, by TXT ownership check or Colonel
#     override (CustomDomain#ownership_proven?); the tenant allowlist selects
#     among those domains (#4734)
#
# See: docs/authentication/omniauth-sso.md (full configuration guide)
# See: lib/onetime/models/custom_domain/sso_config.rb (per-domain SSO config)
# See: lib/onetime/models/custom_domain/signin_config.rb (SSO activation authority)
#

require 'onetime/models/custom_domain/signin_config'
require 'onetime/models/custom_domain/sso_signin_outcome'
require 'onetime/sso_provider/flow_session_keys'

require_relative '../../restrict_to'
require_relative '../../lib/public_host'

module Auth::Config::Hooks
  module OmniAuthTenant
    # Module reference for calling helper methods from within Rodauth blocks
    HELPERS = self

    # Map CustomDomain::SsoConfig provider_type symbols to OmniAuth strategy class names.
    # Used to validate that credentials are being injected into the correct strategy.
    STRATEGY_CLASS_MAP = {
      openid_connect: %w[OmniAuth::Strategies::OpenIDConnect],
      entra_id: %w[OmniAuth::Strategies::EntraId OmniAuth::Strategies::AzureActivedirectoryV2],
      google_oauth2: %w[OmniAuth::Strategies::GoogleOauth2],
      github: %w[OmniAuth::Strategies::GitHub],
      # #4450. The SUBCLASS only — never the gem's OmniAuth::Strategies::SAML.
      # Every SAML-specific gate (InResponseTo binding, issuer equality,
      # replay cache, the scrubbed `extra`) lives in RequestBoundSAML, so
      # injecting a tenant's trust anchors into a plain omniauth-saml strategy
      # would run a tenant login with none of them. Compared by class NAME so
      # this file never has to load omniauth-saml.
      request_bound_saml: %w[OmniAuth::Strategies::RequestBoundSAML],
    }.freeze

    # The strategy class whose tenant flow needs per-request SP identifiers
    # (see .inject_saml_sp_identifiers). A name, for the same reason as above.
    SAML_STRATEGY_CLASS = 'OmniAuth::Strategies::RequestBoundSAML'

    # How long the tenant markers a request phase parks stay usable, in
    # seconds (#4610). A pending tenant context older than this is dropped
    # by the next SSO request in the session (see .drop_expired_tenant_context).
    # Ten minutes leaves room for a sign-in at the IdP, including a second
    # factor.
    PENDING_TENANT_CONTEXT_MAX_AGE = 600

    # How far in the future a pending tenant context's start time may lie
    # and still count as fresh, in seconds (#4610). The server answering the
    # callback can run slightly behind the one that started the flow.
    PENDING_TENANT_CONTEXT_CLOCK_SKEW = 60

    def self.configure(auth)
      # Single consumer for the validated tenant domain id. Reads the session
      # copy (pre-login callers) and the instance copy (after_login, which runs
      # after Rodauth has cleared the session) and clears both, so whichever
      # hook consumes first leaves nothing for the next one: the JIT create
      # hook consumes it and after_login then skips (no duplicate join), and
      # nothing leaks into a later request.
      # rubocop:disable Lint/NestedMethodDefinition -- Rodauth's auth_class_eval pattern
      auth.auth_class_eval do
        def consume_validated_omniauth_domain_id
          from_session                  = session.delete(:validated_omniauth_domain_id)
          carried                       = @validated_omniauth_domain_id
          @validated_omniauth_domain_id = nil
          from_session || carried
        end

        # The CustomDomain identifier a tenant flow belongs to, or nil on a
        # platform flow. Reads the VALIDATED id first (the callback hook has
        # run) and the PENDING id otherwise (the IdP or the strategy failed
        # the callback before that hook consumed it). Never consumes either,
        # so the consumers above are unaffected. Read by the failure hook for
        # its log line and by record_tenant_sso_failure below.
        #
        # @return [String, nil]
        def tenant_sso_domain_id
          domain_id = session[:validated_omniauth_domain_id] || session['validated_omniauth_domain_id'] ||
                      @validated_omniauth_domain_id ||
                      session[:omniauth_tenant_domain_id] || session['omniauth_tenant_domain_id']
          domain_id.to_s.empty? ? nil : domain_id.to_s
        end

        # Record a tenant sign-in that stopped at `stage` with `code` against
        # the domain the flow belongs to (CustomDomain::SsoSigninOutcome, read
        # by the domain's SSO settings as `last_sign_in`). A platform flow,
        # which has no tenant domain id, records nothing. Best-effort by
        # construction: the model rescues its own writes.
        #
        # @param stage [String] one of SsoSigninOutcome::STAGES
        # @param code [String, Symbol, nil] sanitized by the model
        # @return [void]
        def record_tenant_sso_failure(stage, code)
          domain_id = tenant_sso_domain_id
          return if domain_id.nil?

          config        = request.env['onetime.tenant_sso_config']
          provider_type = config.provider_type if config&.domain_id == domain_id.to_s
          # A provider failure can land on another host or precede injection.
          # Use only the initiating incarnation, never fetch today's config.
          unless config&.domain_id == domain_id.to_s
            config = Onetime::CustomDomain::SsoConfig.new(
              domain_id: domain_id.to_s,
              outcome_generation: session['omniauth_tenant_outcome_generation'],
            )
          end
          Onetime::CustomDomain::SsoSigninOutcome.record_failure!(
            domain_id,
            config: config,
            stage: stage,
            code: code,
            provider_type: provider_type,
          )
          nil
        end
      end
      # rubocop:enable Lint/NestedMethodDefinition

      # ========================================================================
      # HOOK: OmniAuth Setup - Runtime Credential Injection
      # ========================================================================
      #
      # USER JOURNEY CONTEXT:
      # This hook fires BEFORE the OmniAuth request phase, allowing us to
      # inject tenant-specific credentials into the strategy. The strategy
      # has already been selected based on the URL path (e.g., /auth/sso/oidc).
      #
      # NOTE: OmniAuth strategies are registered at boot with platform defaults.
      # This hook overrides those defaults at runtime for tenant-specific flows.
      #
      auth.omniauth_setup do
        host = HELPERS.public_host(request)

        # DOMAIN RECORD UNREADABLE (#4668). Refused first, on every phase
        # this hook runs on. The restrict_to gate below reads the same
        # lookup through #record!, which re-raises what the read raised, and
        # OmniAuth::Strategy#call! rescues any StandardError from a phase
        # into fail!, so the visitor used to land on the generic sso_failed.
        # The callback phase takes the same path: a flow whose host became
        # unreadable mid-flow never reaches the identity.
        HELPERS.refuse_unavailable_domain(host, request, self)

        # RESTRICT_TO ENFORCEMENT
        # (ADR-034#restrict-to-is-an-access-control-not-a-display-preference
        # / #reject-as-not-found-not-forbidden, #4139).
        #
        # The OmniAuth request phase is NOT in Rodauth's route_hash — it is
        # served by middleware run from route_omniauth!, so the before_rodauth
        # gate in hooks/restrict_to.rb never fires here. Without this block,
        # SSO stays fully reachable on a host restricted to password/email_auth
        # and enforcement is silently partial.
        #
        # Both phases are gated: the callback is a credential-bearing entry
        # point in its own right, so gating only the request phase would leave
        # a replayable surface. 404 (not the tenant-mismatch 403 below) because
        # a restricted-away method must present no reachable surface at all.
        # A tenant flow pending in the session is dropped with the 404
        # (reject_restricted_sso).
        unless Auth::RestrictTo.allows?(request.env, 'sso')
          HELPERS.reject_restricted_sso(host, request, self, :restrict_to_omniauth_rejected)
        end

        # A pending tenant context past its age bound is dropped before
        # anything reads it, on every phase (#4610).
        HELPERS.drop_expired_tenant_context(session, host)

        # Skip tenant context storage during callback phase.
        # The setup hook fires for BOTH request and callback phases, but we only
        # want to store the initiating domain during the request phase. During
        # callback, the before_omniauth_callback_route hook validates that the
        # callback host matches the stored initiation host.
        #
        # Without this guard, an attacker could:
        # 1. Initiate auth on domain A (stores domain A's ID in session)
        # 2. Redirect callback to domain B
        # 3. Setup hook fires on domain B, overwrites session with domain B's ID
        # 4. Callback validation sees domain B → no mismatch detected
        strategy          = request.env['omniauth.strategy']
        is_callback_phase = strategy&.on_callback_path?

        # Neither phase: a strategy SUB-PATH. Only SAML has them — omniauth-saml
        # runs setup_phase (and therefore this hook) from other_phase for
        # /metadata, /slo and /spslo (saml.rb:88-109), so that the SP metadata
        # it serves is the resolved TENANT's. Such a request must get the
        # tenant's options but must NOT start a login: storing the tenant
        # context below from a bare GET /auth/sso/saml/metadata would plant
        # "a tenant flow is pending" in the session of anyone who can be made
        # to load that URL. RE-VERIFY on an omniauth-saml bump.
        #
        # The bare request path reaches other_phase the same way for a method
        # OmniAuth does not start a login for (a GET; allowed_request_methods
        # is POST only), so the method is checked as Strategy#call! does.
        is_request_phase = strategy.nil? || (
          strategy.on_request_path? &&
          ::OmniAuth.config.allowed_request_methods.include?(request.request_method.downcase.to_sym)
        )

        # OIDC strategies require an explicit redirect_uri in both the
        # authorize request and token exchange. Unlike OAuth2-based strategies,
        # omniauth_openid_connect reads client_options.redirect_uri verbatim
        # (no auto-construction from the request host). We set it here so the
        # value derives from the request's PUBLIC host — correct for both
        # install-level (canonical domain) and domain-level (custom domain),
        # including behind a Host-rewriting proxy, where the raw authority is
        # the origin target and this URI would otherwise name a host the
        # tenant's IdP has never seen. `full_host` resolves through the
        # override installed in features/omniauth.rb (#4224), which is also
        # what fixes `callback_url` for the OAuth2-family strategies that
        # build it themselves. Must be identical across both phases
        # (authorize + callback) — both run this hook, and both read the
        # same env value, so they agree.
        if strategy&.options&.dig(:discovery) == true
          redirect_uri                                     = strategy.full_host + strategy.callback_path
          strategy.options[:client_options]              ||= {}
          strategy.options[:client_options][:redirect_uri] = redirect_uri
        end

        Auth::Logging.log_auth_event(
          :omniauth_tenant_resolution_start,
          level: :debug,
          host: host,
          path: request.path,
          ip: Onetime::Utils::ClientIp.from_request(request),
          is_callback_phase: is_callback_phase,
        )

        # Attempt to resolve tenant from custom domain
        custom_domain = HELPERS.resolve_custom_domain(host, request.env)

        unless custom_domain
          # Check if this is the platform's canonical domain.
          # Canonical domain requests are platform-level, not tenant requests,
          # so tenant fallback policy should not apply.
          if HELPERS.canonical_domain?(host) &&
             (!HELPERS.request_bound_platform_acs_strategy?(strategy) ||
              Onetime::SsoProvider::Saml.platform_host?(host))
            Auth::Logging.log_auth_event(
              :omniauth_canonical_domain_request,
              level: :debug,
              host: host,
            )
            HELPERS.enforce_install_discovery_issuer!(strategy, self, is_callback_phase)
            next # Continue with platform defaults
          end

          # Non-canonical domain with no custom domain mapping - apply tenant policy
          HELPERS.handle_missing_tenant_config(host, self, request: request)
          HELPERS.enforce_install_discovery_issuer!(strategy, self, is_callback_phase)
          next # Continue with platform defaults (if allowed)
        end

        # Look up domain-specific SSO configuration (credentials store) and
        # gate it on SsoConfig.tenant_sso_unavailable_reason — the shared
        # availability authority (enabled credentials + SigninConfig's
        # sso_permitted_for? activation gate + the AUTH_ENABLED master
        # switch), returning the failing rung instead of a bare boolean. This
        # is the runtime half of the parity gate; the display halves (masthead
        # link via DomainSerializer#effective_signin_enabled?, /signin page via
        # config_serializer.rb#resolve_tenant_sso_config) consult the same
        # ladder through its boolean face, tenant_sso_available_for?. All gates
        # MUST produce the same active/inactive decision for any domain so the
        # SSO button is never shown when this route would reject (and never
        # hidden when it works). AUTH_ENABLED=false therefore lands in
        # handle_missing_tenant_config like any unconfigured tenant, where the
        # same master switch withholds platform fallback — the request rejects
        # regardless of fallback policy, matching the darkened display
        # surfaces for that state. (Defense-in-depth: the Auth::Router guard
        # already 404s the whole /auth surface before this hook can fire.)
        # Load once and hand the record to the ladder: the availability check
        # needs the same SsoConfig this hook already loaded for credential
        # injection, so passing it avoids a second identical Redis read per
        # request. Absence is NOT short-circuited here — the ladder reports it
        # as :no_sso_config, which is what gets logged, so operators can tell
        # "no credentials store" apart from "disabled", "SSO withheld by
        # SigninConfig", and "master switch off".
        sso_config         = Onetime::CustomDomain::SsoConfig.find_by_domain_id(custom_domain.identifier)
        unavailable_reason = Onetime::CustomDomain::SsoConfig.tenant_sso_unavailable_reason(
          custom_domain.identifier,
          sso_config: sso_config,
          custom_domain: custom_domain,
        )

        if unavailable_reason
          # Tenant SSO waiting only on domain verification (#4579): refused
          # outright, on every phase, with no platform fallback. Every
          # absolute URL this flow hands an IdP builds on strategy.full_host,
          # which Auth::PublicHost roots on a TXT-VERIFIED tenant host only
          # (finding G-01), so a flow started here could never complete — and
          # the display halves offer no SSO on this host for the same reason.
          # Halts when it applies; returns for every other rung.
          HELPERS.refuse_if_awaiting_verification(host, custom_domain, sso_config, unavailable_reason, self)

          Auth::Logging.log_auth_event(
            :omniauth_tenant_sso_not_enabled,
            level: :info,
            host: host,
            domain_id: custom_domain.identifier,
            reason: unavailable_reason,
          )

          # Check if we should fall back to platform credentials
          HELPERS.handle_missing_tenant_config(host, self, request: request)
          HELPERS.enforce_install_discovery_issuer!(strategy, self, is_callback_phase)
          next # Continue with platform defaults (if allowed)
        end

        # Cache the loaded record for the rest of this rack request: on the
        # callback phase, before_omniauth_callback_route's allowlist
        # enforcement needs the same SsoConfig and would otherwise pay a
        # second identical Redis read per callback.
        request.env['onetime.tenant_sso_config'] = sso_config

        Auth::Logging.log_auth_event(
          :omniauth_tenant_credentials_injecting,
          level: :info,
          host: host,
          domain_id: custom_domain.identifier,
          provider_type: sso_config.provider_type,
        )

        # Inject tenant-specific credentials into strategy
        HELPERS.inject_tenant_credentials(sso_config, request, self)

        # Store context only after credential validation: a rejected provider
        # must not renew the age of a different flow's pending binding.
        # Callback and strategy sub-paths must not overwrite the stored context.
        #
        # The new start time never covers an earlier binding. The earlier
        # flow's binding is dropped first, so a start refused after this
        # point (the connect re-authentication redirect, a refusal in the
        # strategy's own request phase) leaves no earlier request id or state
        # for the new start time to keep usable.
        if is_request_phase && !is_callback_phase
          HELPERS.clear_pending_tenant_context(session)
          session[:omniauth_tenant_domain_id]           = custom_domain.identifier
          session[:omniauth_tenant_host]                = host
          session[:omniauth_tenant_started_at]          = Time.now.to_i
          session['omniauth_tenant_outcome_generation'] = sso_config.signin_outcome_generation
        end
      end

      # ========================================================================
      # HOOK: Before OmniAuth Callback - Logging + Tenant Context Validation
      # ========================================================================
      #
      # USER JOURNEY CONTEXT:
      # This hook fires at the very start of callback processing.
      # We validate that the callback is arriving at the same tenant that
      # initiated the auth request. This prevents cross-tenant redirect attacks.
      #
      # OWNERSHIP: Rodauth hooks do NOT chain — each auth.before_omniauth_callback_route
      # call REPLACES the previous definition. This is the SOLE definition of the
      # hook (omniauth.rb used to define one too; registered first in config.rb,
      # it was silently clobbered by this one — the #3275 pattern). This block
      # therefore does both jobs: log callback start, then validate the tenant.
      #
      auth.before_omniauth_callback_route do
        # RESTRICT_TO ENFORCEMENT
        # (ADR-034#restrict-to-is-an-access-control-not-a-display-preference
        # / #reject-as-not-found-not-forbidden, #4139). Belt to
        # omniauth_setup's braces: this hook fires on the callback route even
        # when a strategy short-circuits setup, and it is the last point before
        # the identity is consumed.
        unless Auth::RestrictTo.allows?(request.env, 'sso')
          HELPERS.reject_restricted_sso(
            HELPERS.public_host(request), request, self, :restrict_to_omniauth_callback_rejected
          )
        end

        Auth::Logging.log_auth_event(
          :omniauth_callback_start,
          level: :info,
          provider: omniauth_provider,
          uid: Auth::Config::Features::OmniAuth.loggable_uid(omniauth_uid),
          email: OT::Utils.obscure_email(omniauth_email.to_s),
          ip: Onetime::Utils::ClientIp.from_request(request),
        )

        expected_domain_id  = session.delete(:omniauth_tenant_domain_id)
        expected_host       = session.delete(:omniauth_tenant_host)
        expected_generation = session.delete('omniauth_tenant_outcome_generation')
        session.delete(:omniauth_tenant_started_at)

        # Tenant options were injected by HOST on this very callback
        # (omniauth_setup caches the record it injected from), yet no tenant
        # flow is pending in the session. A platform-path outcome is never
        # legitimate here: the strategy just ran with a tenant's trust
        # anchors, so treating the result as a platform sign-in would skip
        # the tenant-mismatch check, the email-domain allowlist and the
        # tenant identity scope. The only ways to arrive are a refused or
        # superseded request whose per-strategy binding leaked past the
        # marker cleanup, or a session that lost its markers — both must
        # fail closed. Belt to the refusal paths' clear_pending_tenant_context.
        #
        # No carve-out for anonymous sessions or for Connect. A tenant Connect
        # callback whose session the router already destroyed lands here too
        # and is refused with the same 403 (omniauth_connect_link_spec.rb,
        # "tenant connect callback pipeline"); in production OmniAuth's state
        # check refuses it first, and only mock mode reaches this branch.
        # Exempting the anonymous case would reopen the platform path in the
        # one state this belt exists to close.
        injected_config = request.env['onetime.tenant_sso_config']
        if expected_domain_id.nil? && injected_config
          Auth::Logging.log_auth_event(
            :omniauth_tenant_context_missing,
            level: :warn,
            host: HELPERS.public_host(request),
            domain_id: injected_config.domain_id,
            ip: Onetime::Utils::ClientIp.from_request(request),
            session_id_hash: Digest::SHA256.hexdigest(session.id.to_s)[0, 16],
          )
          Onetime::CustomDomain::SsoSigninOutcome.record_failure!(
            injected_config.domain_id,
            config: injected_config,
            stage: 'callback',
            code: 'tenant_context_missing',
            provider_type: injected_config.provider_type,
          )

          response.status          = 403
          response['Content-Type'] = 'application/json'
          response.write(
            JSON.generate(
              error: 'tenant_context_missing',
              message: 'Authentication context missing',
            ),
          )
          request.halt
        end

        # Refuse platform SAML off its pinned host even if a strategy bypassed
        # setup. This runs before linked-identity lookup, not only JIT creation.
        if !injected_config &&
           Onetime::SsoProvider::Registry.request_bound_platform_acs_route?(omniauth_provider) &&
           !Onetime::SsoProvider::Saml.platform_host?(HELPERS.public_host(request))
          HELPERS.clear_pending_tenant_context(session)
          redirect '/signin?auth_error=sso_not_configured'
        end

        # No tenant context means platform-level auth.
        next unless expected_domain_id

        # Resolve current request's tenant context
        current_domain = HELPERS.resolve_custom_domain(HELPERS.public_host(request), request.env)

        # Validate tenant context matches - domain_id must match exactly.
        #
        # The domain record was read when the request came in and the SSO
        # config after it, so a transfer in between gives this callback one
        # organization's config under another's identity scope. The stored
        # record decides: a domain that changed organization since it was read
        # is a mismatch too.
        domain_mismatch = current_domain&.identifier != expected_domain_id ||
                          !current_domain.ownership_unchanged?

        if domain_mismatch
          Auth::Logging.log_auth_event(
            :omniauth_tenant_mismatch,
            level: :warn,
            expected_domain_id: expected_domain_id,
            expected_host: expected_host,
            actual_host: HELPERS.public_host(request),
            actual_domain_id: current_domain&.identifier,
            ip: Onetime::Utils::ClientIp.from_request(request),
            session_id_hash: Digest::SHA256.hexdigest(session.id.to_s)[0, 16],
          )
          # Against the domain that STARTED the flow: that is the tenant whose
          # sign-in did not complete, whatever host the callback landed on.
          Onetime::CustomDomain::SsoSigninOutcome.record_failure!(
            expected_domain_id,
            stage: 'callback',
            code: 'tenant_mismatch',
            config: Onetime::CustomDomain::SsoConfig.new(
              domain_id: expected_domain_id, outcome_generation: expected_generation,
            ),
          )

          # Return 403 directly rather than throw_error_status, which throws
          # :rodauth_error that may not be caught in OmniAuth callback context.
          response.status          = 403
          response['Content-Type'] = 'application/json'
          response.write(
            JSON.generate(
              error: 'tenant_mismatch',
              message: 'Authentication context mismatch',
            ),
          )
          request.halt
        end

        # The strategy ran with the record that omniauth_setup loaded, and it
        # has talked to the provider since. Read the record again: a sign-in
        # does not outlast the configuration it started with. The current
        # record replaces the copy for everything that follows.
        request.env['onetime.tenant_sso_config'] = HELPERS.enforce_current_tenant_config!(
          current_domain, self, used: injected_config
        )

        # ────────────────────────────────────────────────────────────────
        # TENANT SSO EMAIL-DOMAIN ALLOWLIST
        # ────────────────────────────────────────────────────────────────
        #
        # Enforce CustomDomain::SsoConfig#allowed_domains — the access control
        # the SSO config UI, the API and the provider metadata all present to
        # operators as the way to restrict a generic OIDC IdP to their own
        # email domains ('oidc' declares requires_domain_filter: true,
        # sso_config.rb). It had no runtime call site at all: the only domain
        # gate that ran was before_omniauth_create_account (hooks/omniauth.rb),
        # which consults a DIFFERENT object (CustomDomain::SignupConfig / the
        # global allowed_signup_domains) and runs on the CREATE path only.
        #
        # THIS hook is the enforcement point precisely because it is not the
        # create path: before_omniauth_callback_route is the first statement of
        # rodauth-omniauth's _handle_omniauth_callback, so it runs on EVERY
        # callback — JIT creation and every subsequent sign-in alike — before
        # the gem branches on whether an (provider, issuer, uid) identity row
        # already exists. account_from_omniauth and before_omniauth_create_account
        # are both skipped once that row exists, which is why a create-only gate
        # let a user keep signing in indefinitely after their domain was removed
        # from the allowlist. The auth hash is already available here — the
        # logging above reads omniauth_provider/omniauth_uid/omniauth_email.
        #
        # Placed AFTER the tenant-mismatch check so the allowlist consulted is
        # the one belonging to the domain that actually initiated this flow, and
        # BEFORE the validated stamp below so a rejected callback never leaves
        # :validated_omniauth_domain_id behind for the org-join hooks.
        #
        # Fails closed on every branch it can: a config that has gone missing, an
        # unreadable allowlist, and a missing/malformed asserted email are all
        # denials rather than pass-throughs. An EMPTY allowlist still means
        # allow-all — that is the documented, spec-asserted state and the correct
        # one for Entra ID, where the IdP controls access via app assignment.
        HELPERS.enforce_tenant_email_domain!(
          expected_domain_id,
          omniauth_email,
          self,
          sso_config: request.env['onetime.tenant_sso_config'],
        )

        # Re-store validated domain_id under a separate key so downstream hooks
        # (after_omniauth_create_account, after_login) can join the tenant org.
        # The original :omniauth_tenant_domain_id is intentionally consumed by
        # session.delete above — separating "pending" from "validated" state.
        #
        # The session copy serves the PRE-login readers (the trust-linking
        # guard, the Connect gate, after_omniauth_create_account).
        # Rodauth's login_session -> update_session -> clear_session destroys the
        # Rack session before after_login fires, so a key that lives only in the
        # session never reaches the existing-account join in hooks/login.rb.
        # The instance variable is the copy that survives that reset; both are
        # read and cleared together by consume_validated_omniauth_domain_id.
        #
        # @omniauth_identity_scope_domain_id is a THIRD copy that nothing
        # consumes (#4450): the identity-key scope for a tenant SAML callback
        # and the tenant/platform gate of the identity lookup. Both read it
        # through omniauth_identity_scope_domain_id (features/omniauth.rb), and
        # rodauth-omniauth looks the identity up again and builds the
        # insert/update hashes AFTER after_omniauth_create_account has consumed
        # the two above.
        session[:validated_omniauth_domain_id] = expected_domain_id
        @validated_omniauth_domain_id          = expected_domain_id
        @omniauth_identity_scope_domain_id     = expected_domain_id
        @omniauth_identity_scope_generation    = current_domain.ownership_generation.to_i

        Auth::Logging.log_auth_event(
          :omniauth_tenant_callback_validated,
          level: :debug,
          domain_id: expected_domain_id,
          host: HELPERS.public_host(request),
        )
      end
    end

    # ==========================================================================
    # Helper Methods
    # ==========================================================================
    #
    # These are module methods called via HELPERS constant from Rodauth blocks.
    # They cannot access Rodauth instance methods directly - pass needed objects.
    #

    # The PUBLIC host for this request — the hostname the browser used.
    #
    # Tenant SSO is keyed on CustomDomain#display_domain, so the lookup must
    # use the host the visitor typed, not the authority the origin happens to
    # see. Behind Approximated (and any Host-rewriting proxy) those differ:
    # the browser asks for nz.example.com, the edge forwards it as
    # `X-Forwarded-Host` and rewrites `Host:` to the origin target, so
    # `request.host` reads as the platform host and every custom-domain
    # lookup misses — the tenant SSO POST 302s to
    # `/signin?auth_error=sso_not_configured` while the same request's
    # DomainStrategy classification says `custom`.
    #
    # `env['onetime.display_domain']` is that resolution: Rack::DetectHost
    # picks the forwarded host ONLY from trusted infrastructure and
    # DomainStrategy validates it (falling back to the canonical host), so it
    # is also the safer key — Rack 3.2's `request.host` prefers
    # `X-Forwarded-Host`/`Forwarded` from ANY client, ungated by proxy trust.
    #
    # Same source the rest of the custom-domain surface already reads:
    # HttpOriginOptions (#4170), Auth::SigninGate, Auth::RestrictTo and
    # TenantSsoResolution — so the runtime gate here and the display gates
    # that decide whether to render the SSO button cannot disagree about
    # which tenant a request belongs to.
    #
    # THREE TIERS, most trustworthy first. `display_domain` is only an answer
    # about THIS request when DomainStrategy actually classified the host:
    # the middleware pins it to the canonical host both when the domains
    # feature is off (it never looks at the request at all) and when a
    # detected host fails validation, so a canonical-set value carries no
    # information — reading it as the public host makes every custom-domain
    # lookup miss and, worse, makes before_omniauth_callback_route skip
    # tenant validation entirely for operators running `domains.enabled:
    # false` behind Host forwarding.
    #
    # DetectHost's result is the next rung: the same host DomainStrategy
    # would have classified, already normalized and validated, and honored
    # from forwarded headers ONLY behind trusted infrastructure. That last
    # part is why it is the fallback rather than `request.host`, which in
    # Rack 3.2 prefers `X-Forwarded-Host`/`Forwarded` from ANY client (#4223).
    # `request.host` remains only for the case the doc-comment fallback was
    # always for: no middleware in the stack at all.
    #
    # @param request [Rack::Request] current request
    # @return [String] public host, or request.host when neither middleware
    #   ran (bare-Rack specs, tryouts)
    def self.public_host(request)
      display_domain = request.env['onetime.display_domain'].to_s
      return display_domain unless display_domain.empty? || canonical_domain?(display_domain)

      detected_host = request.env[Rack::DetectHost.result_field_name].to_s
      return detected_host unless detected_host.empty?

      request.host
    end

    # Resolve custom domain from hostname.
    # Returns nil if no custom domain mapping exists.
    #
    # With a Rack env the record comes from the request's shared lookup
    # (#4220) when +host+ is the request's display domain, so this hook sees
    # the domain DomainStrategy resolved. A failed read answers nil here, as
    # it did through CustomDomain.load_by_display_domain. Without an env the
    # host is looked up directly.
    #
    # @param host [String] Request hostname
    # @param env [Hash, nil] Rack env of the current request
    # @return [Onetime::CustomDomain, nil]
    def self.resolve_custom_domain(host, env = nil)
      return nil if host.to_s.empty?
      return Onetime::CustomDomain::Lookup.for_host(env, host).record if env

      Onetime::CustomDomain.load_by_display_domain(host)
    rescue Redis::BaseError => ex
      Auth::Logging.log_auth_event(
        :omniauth_tenant_resolution_error,
        level: :error,
        host: host,
        error: ex.message,
      )
      nil
    end

    # Check if host is one of the platform's canonical hosts.
    #
    # Platform-level requests (on any canonical host — site.host or
    # features.domains.default) should not be subject to tenant fallback
    # policy - they are not tenant requests at all. Uses the middleware's
    # set-backed predicate so auth and request classification can never
    # disagree about which hosts are canonical (split deployments).
    #
    # @param host [String] Request hostname (from #public_host, excludes port)
    # @return [Boolean] true if host is in the canonical host set
    def self.canonical_domain?(host)
      return false if host.to_s.empty?

      Onetime::Middleware::DomainStrategy.canonical_host?(host)
    end

    # Halt the callback when the SSO configuration that the strategy ran with
    # is no longer the domain's (SsoConfig.sign_in_refusal_reason).
    #
    # A configuration that is gone, disabled or withheld gets the answer that
    # a new sign-in on the domain gets. One with other credentials gets
    # sso_failed, because a new sign-in works.
    #
    # @param custom_domain [Onetime::CustomDomain] the flow's validated domain
    # @param rodauth [Rodauth] Rodauth instance (for session + redirect)
    # @param used [Onetime::CustomDomain::SsoConfig, nil] the record that
    #   omniauth_setup injected on this request
    # @return [Onetime::CustomDomain::SsoConfig] the record as stored now
    def self.enforce_current_tenant_config!(custom_domain, rodauth, used:)
      domain_id = custom_domain.identifier
      stored    = Onetime::CustomDomain::SsoConfig.find_by_domain_id(domain_id)
      reason    = Onetime::CustomDomain::SsoConfig.sign_in_refusal_reason(domain_id, used: used, stored: stored)
      return stored if reason.nil?

      host = public_host(rodauth.request)
      refuse_if_awaiting_verification(host, custom_domain, stored, reason, rodauth)

      clear_pending_tenant_context(rodauth.session)

      Auth::Logging.log_auth_event(
        :omniauth_tenant_config_not_current,
        level: :warn,
        host: host,
        domain_id: domain_id,
        reason: reason,
      )

      error = reason == :sso_config_changed ? 'sso_failed' : 'sso_not_configured'
      # With the copy that was used: the outcome belongs to that
      # configuration, and nothing is recorded once it was replaced.
      Onetime::CustomDomain::SsoSigninOutcome.record_failure!(
        domain_id, stage: 'callback', code: error, config: used, provider_type: used&.provider_type
      )
      rodauth.send(:redirect, "/signin?auth_error=#{error}")
    end

    # Enforce a tenant's SSO email-domain allowlist, halting the callback when
    # the IdP-asserted address is not permitted.
    #
    # Runs on both the account-creation and the sign-in path (see the call site
    # in before_omniauth_callback_route for why that hook is the enforcement
    # point). Returns normally only when the address is allowed.
    #
    # FAIL-CLOSED LADDER. Reached only for a callback whose tenant context has
    # already been validated, so every rung below describes a tenant flow we
    # cannot authorize, not an ordinary platform sign-in:
    #
    #   no SsoConfig      - the record backing this flow is gone (deleted or
    #                       unreadable mid-flow). We have no policy to apply and
    #                       cannot conclude "unrestricted", so deny.
    #   corrupt allowlist - a value is present but unparseable. Denying keeps a
    #                       damaged allowlist from silently becoming allow-all;
    #                       see SsoConfig#allowed_domains_corrupt?.
    #   unusable email    - absent, or not matching the accounts.valid_email
    #                       shape. This rung is load-bearing, not hygiene:
    #                       valid_email_domain? takes the segment after the
    #                       LAST '@', so for an allowlist of ['example.com'] the
    #                       asserted address attacker@evil.com@example.com
    #                       resolves to example.com and the allowlist ALONE
    #                       returns true. The structural check rejects it first
    #                       (nothing after the first '@' may contain another
    #                       '@'). Note the mirror image, user@example.com@evil.com,
    #                       proves nothing here — it resolves to evil.com and the
    #                       allowlist rejects it unaided. Any regression test for
    #                       this rung must use the FORMER ordering.
    #   domain not listed - the ordinary rejection. Listed and asserted
    #                       domains are compared by A-label as well as byte
    #                       for byte (SsoConfig#matching_allowed_domain), so
    #                       "bücher.de" and "xn--bcher-kva.de" match each
    #                       other. A sign-in permitted only because the forms
    #                       differed logs :omniauth_tenant_domain_idn_match.
    #
    # An empty allowlist is NOT a rung — valid_email_domain? returns true and
    # the callback proceeds. That is the documented allow-all state. Where the
    # verified-email-domain rule is on (the install setting or the domain's
    # own, SsoConfig#verified_email_domain_requirement), allow-all does not
    # mean any address: account creation is further gated by
    # enforce_tenant_verified_email_domain! (before_omniauth_create_account),
    # which admits only addresses inside a domain the organization has
    # proven it owns (#4734), and the allowlist selects among those. With the
    # rule off (the default) allow-all admits any address the IdP asserts.
    #
    # Missing and malformed claims use missing_email and invalid_email;
    # policy/configuration denials use domain_not_allowed without disclosing
    # the configured domains. The audit event is distinct
    # (:omniauth_tenant_domain_rejected) so operators can still tell a tenant
    # allowlist denial apart from the signup-domain denial in hooks/omniauth.rb.
    # The asserted address is attacker-controlled, so it is obscured in logs.
    #
    # @param domain_id [String] validated CustomDomain identifier for this flow
    # @param email [String, nil] IdP-asserted email address
    # @param rodauth [Rodauth] Rodauth instance (for redirect)
    # @param sso_config [Onetime::CustomDomain::SsoConfig, nil] record already
    #   loaded by omniauth_setup on this request (rack-env cache); trusted only
    #   when its domain_id matches, otherwise re-fetched
    # @return [void]
    def self.enforce_tenant_email_domain!(domain_id, email, rodauth, sso_config: nil)
      # omniauth_setup loads this record on the same request; accepting it
      # avoids a second Redis read per callback. Trust it only when it belongs
      # to the validated domain — anything else (nil, setup short-circuited by
      # the strategy, mismatched record) falls back to a fresh fetch so the
      # ladder below stays fail-closed.
      sso_config   = nil unless sso_config&.domain_id == domain_id
      sso_config ||= Onetime::CustomDomain::SsoConfig.find_by_domain_id(domain_id)

      # Normalized exactly as the sibling signup-domain gate normalizes it
      # (before_omniauth_create_account, hooks/omniauth.rb), so the two gates
      # cannot disagree about what address they are judging. Without the strip
      # an IdP that pads the claim would fail the structural check below and be
      # denied for the wrong reason.
      candidate = email.to_s.strip.downcase
      listed    = nil

      reason = if sso_config.nil?
                 :no_sso_config
               elsif sso_config.allowed_domains_corrupt?
                 :allowlist_unreadable
               elsif sso_config.allowed_domains.empty?
                 nil # No allowlist configured — every authenticated identity is permitted.
               elsif candidate.match?(/\A[[:space:]]*\z/)
                 :missing_email
               elsif !email.is_a?(String) ||
                     !Onetime::SignupValidation.structurally_valid_email?(candidate) ||
                     !OT::Utils.fold_stable_email?(candidate)
                 :invalid_email
               elsif (listed = sso_config.matching_allowed_domain(candidate)).nil?
                 :domain_not_allowed
               elsif domain_owner_unverified?(rodauth)
                 # The allowlist matched, but the IdP itself says the tenant does
                 # not own the email's domain (Entra `xms_edov: false`, #4735).
                 # An allowlist entry is the org's statement about which domains
                 # its IdP vouches for; a domain the IdP disowns is not vouched
                 # for, whatever the list says.
                 :domain_unverified
               end

      unless reason
        log_tenant_domain_idn_match(domain_id, email, candidate, listed) if listed
        return
      end

      Auth::Logging.log_auth_event(
        :omniauth_tenant_domain_rejected,
        level: :warn,
        domain_id: domain_id,
        email: OT::Utils.obscure_email(email.to_s),
        reason: reason,
      )

      error = [:missing_email, :invalid_email].include?(reason) ? reason : :domain_not_allowed
      Onetime::CustomDomain::SsoSigninOutcome.record_failure!(
        domain_id, stage: 'callback', code: error, config: sso_config, provider_type: sso_config&.provider_type
      )
      rodauth.send(:redirect, "/signin?auth_error=#{error}")
    end

    # Did the IdP explicitly assert that the email's domain owner is NOT
    # verified? Only Entra ID emits such a claim (`xms_edov`, in the decoded
    # id_token that omniauth-entra-id exposes as extra.raw_info); every other
    # provider yields nil here. Absence is not a refusal — the claim is opt-in
    # per app registration — and an unreadable auth hash is not one either:
    # this rung narrows an allowlist match, it does not replace the ladder's
    # fail-closed rungs above it.
    #
    # @param rodauth [Rodauth] the callback's Rodauth instance
    # @return [Boolean]
    def self.domain_owner_unverified?(rodauth)
      return false unless rodauth.respond_to?(:omniauth_extra, true)

      extra    = rodauth.send(:omniauth_extra)
      raw_info = Auth::Config::Hooks::OmniAuth.fetch_claim(extra, 'raw_info')
      Auth::Config::Hooks::OmniAuth.explicit_false?(
        Auth::Config::Hooks::OmniAuth.fetch_claim(raw_info, 'xms_edov'),
      )
    rescue StandardError
      false
    end

    # Log a tenant allowlist match that only the IDN comparison made: the
    # entry and the asserted domain are the same name in different forms
    # (Unicode vs A-label, or composed vs decomposed). These sign-ins were
    # denied before #4736, so the line lets an operator see them, and see
    # which form their IdP sends. Silent for a byte-for-byte match.
    #
    # @param domain_id [String] validated CustomDomain identifier for this flow
    # @param email [String] IdP-asserted email address
    # @param candidate [String] the address as the allowlist judged it
    # @param listed [String] the allowlist entry it matched, as stored
    # @return [void]
    def self.log_tenant_domain_idn_match(domain_id, email, candidate, listed)
      asserted_domain = candidate.split('@').last
      return if listed == asserted_domain

      Auth::Logging.log_auth_event(
        :omniauth_tenant_domain_idn_match,
        level: :info,
        domain_id: domain_id,
        email: OT::Utils.obscure_email(email.to_s),
        reason: :idn_form_differed,
        allowed_domain: listed,
        asserted_domain: asserted_domain,
      )
    end

    # Refuse to create an account for a tenant SSO address outside every
    # domain the tenant organization has proven it owns, where that rule is
    # on (RISK-2026-10-10-01, #4734).
    #
    # The rule is opt-in. It applies when the install requires it (auth:
    # full.sso.require_verified_email_domain) or the domain's own SSO
    # settings do (SsoConfig#verified_email_domain_requirement); both default
    # to off. With the rule off the address is not judged: creation goes on
    # to the install-wide signup-domain gate, and an address outside the
    # proven set is recorded at info level (outcome: :allowed), which is the
    # record of what RISK-2026-10-10-01 describes on that domain.
    #
    # Called from before_omniauth_create_account (hooks/omniauth.rb) on the
    # tenant surface, after the structural email checks and before the
    # install-wide signup-domain gate, so it runs exactly when an account is
    # about to be minted. The allowlist above it (enforce_tenant_email_domain!)
    # is the tenant's own choice and judges a claim the tenant's IdP asserts,
    # so both sides of that comparison belong to one party; an empty list
    # even reads as allow-all. This rung, where it is on, is the platform's:
    # the address must fall inside a custom domain whose ownership rests on
    # evidence, a passing TXT check or a Colonel override
    # (CustomDomain#ownership_proven?; under passthrough only an override
    # counts). The allowlist then selects among proven domains, and allow-all
    # means "any proven domain".
    #
    # Only account creation is gated. An identity row already bound to an
    # account keeps signing in (log_unverified_tenant_email_domain records
    # it), and authenticated linking binds an identity to the session's own
    # account, which the asserted address plays no part in choosing.
    #
    # Fails closed when the domain's SSO record cannot be loaded (its setting
    # is then unknown), and, with the rule on, when the custom domain or its
    # organization cannot be loaded mid-flow: there is no proven set to
    # consult. The visitor sees the same domain_not_allowed as an allowlist
    # refusal (the ladder's rule: configuration denials do not disclose the
    # configured domains); the audit event names the real reason and which
    # setting required the rule.
    #
    # @param domain_id [String, nil] validated CustomDomain identifier for this
    #   flow; nil on the platform surface, where this rung does not apply
    # @param email [String] IdP-asserted email address, already normalized
    #   (stripped, downcased) and structurally valid
    # @param rodauth [Rodauth] Rodauth instance (for redirect)
    # @param provider [String, nil] omniauth provider, for the audit event
    # @param sso_config [Onetime::CustomDomain::SsoConfig, nil] record already
    #   loaded by omniauth_setup on this request (rack-env cache); trusted only
    #   when its domain_id matches, otherwise re-fetched
    # @return [void] returns normally only when the address may be minted
    def self.enforce_tenant_verified_email_domain!(domain_id, email, rodauth, provider: nil, sso_config: nil)
      return if domain_id.to_s.empty?

      requirement = verified_email_domain_requirement(domain_id, sso_config: sso_config)
      if requirement.nil?
        log_unenforced_tenant_email_domain(domain_id, email, provider: provider)
        return
      end

      asserted_domain = email.to_s.split('@').last.to_s
      custom_domain   = Onetime::CustomDomain.find_by_identifier(domain_id)
      organization    = custom_domain&.primary_organization

      reason = if requirement == :unreadable
                 :no_sso_config
               elsif custom_domain.nil?
                 :no_custom_domain
               elsif organization.nil?
                 :no_organization
               elsif !tenant_owns_email_domain?(custom_domain, organization, asserted_domain)
                 :email_domain_unverified
               end
      return unless reason

      Auth::Logging.log_auth_event(
        :omniauth_tenant_email_domain_unverified,
        level: :warn,
        outcome: :refused,
        domain_id: domain_id,
        org_id: organization&.objid,
        email: OT::Utils.obscure_email(email.to_s),
        asserted_domain: asserted_domain,
        provider: provider,
        reason: reason,
        required_by: requirement,
      )

      # A JIT create refusal, recorded for the domain's settings page
      # (CustomDomain::SsoSigninOutcome) with the code the visitor sees, as
      # the other refusals in before_omniauth_create_account do.
      if rodauth.respond_to?(:record_tenant_sso_failure)
        rodauth.record_tenant_sso_failure('account', 'domain_not_allowed')
      end

      rodauth.send(:redirect, '/signin?auth_error=domain_not_allowed')
    end

    # Which setting requires a verified email domain for new accounts on
    # this tenant flow (#4734): the install's, else the domain's own.
    #
    # The domain's setting lives on its SSO record. A flow that reached the
    # callback had one (enforce_tenant_email_domain! refuses without it), so
    # a record missing here means the setting cannot be read, and the answer
    # is :unreadable for the caller to fail closed on, never "off".
    #
    # @param domain_id [String] validated CustomDomain identifier for this flow
    # @param sso_config [Onetime::CustomDomain::SsoConfig, nil] record already
    #   loaded on this request; trusted only when its domain_id matches
    # @return [Symbol, nil] :install, :domain, :unreadable, or nil when the
    #   rule is off
    def self.verified_email_domain_requirement(domain_id, sso_config: nil)
      return :install if Onetime.auth_config.sso_require_verified_email_domain?

      sso_config   = nil unless sso_config&.domain_id == domain_id
      sso_config ||= Onetime::CustomDomain::SsoConfig.find_by_domain_id(domain_id)
      return :unreadable if sso_config.nil?

      sso_config.verified_email_domain_requirement
    end

    # Record an account about to be created, with the rule off, for an
    # address outside every domain the organization has proven (#4734). The
    # creation is not refused; the line is the operator's list of accounts
    # the rule would have refused on this domain. Nothing depends on the
    # answer, so a datastore error is logged and never fails the sign-in.
    #
    # @param domain_id [String] validated CustomDomain identifier for this flow
    # @param email [String] IdP-asserted email address, already normalized
    # @param provider [String, nil] omniauth provider, for the audit event
    # @return [void]
    def self.log_unenforced_tenant_email_domain(domain_id, email, provider: nil)
      Onetime::ErrorHandler.safe_execute('log_unenforced_tenant_email_domain', domain_id: domain_id) do
        asserted_domain = email.to_s.split('@').last.to_s
        custom_domain   = Onetime::CustomDomain.find_by_identifier(domain_id)
        organization    = custom_domain&.primary_organization
        next if custom_domain && organization && tenant_owns_email_domain?(custom_domain, organization, asserted_domain)

        Auth::Logging.log_auth_event(
          :omniauth_tenant_email_domain_unverified,
          level: :info,
          outcome: :allowed,
          domain_id: domain_id,
          org_id: organization&.objid,
          email: OT::Utils.obscure_email(email.to_s),
          asserted_domain: asserted_domain,
          provider: provider,
          reason: :email_domain_unverified,
        )
      end
      nil
    end

    # Record a tenant SSO sign-in by an identity already bound to an account
    # whose address lies outside every domain the organization has proven
    # (#4734), where the rule is on. The sign-in is not refused: the binding
    # predates the rule being turned on, or the proof lapsed since. The line
    # gives the operator the list of accounts to review. Silent with the rule
    # off, where no account is under review. Best effort: a datastore error
    # here is logged by the caller's safe_execute and never blocks the
    # sign-in.
    #
    # @param domain_id [String] validated CustomDomain identifier for this flow
    # @param email [String] the account's address
    # @param provider [String, nil] omniauth provider, for the audit event
    # @param sso_config [Onetime::CustomDomain::SsoConfig, nil] record already
    #   loaded on this request; trusted only when its domain_id matches
    # @return [void]
    def self.log_unverified_tenant_email_domain(domain_id, email, provider: nil, sso_config: nil)
      requirement = verified_email_domain_requirement(domain_id, sso_config: sso_config)
      return if requirement.nil?

      asserted_domain = email.to_s.strip.downcase.split('@').last.to_s
      custom_domain   = Onetime::CustomDomain.find_by_identifier(domain_id)
      organization    = custom_domain&.primary_organization
      return if custom_domain && organization && tenant_owns_email_domain?(custom_domain, organization, asserted_domain)

      Auth::Logging.log_auth_event(
        :omniauth_tenant_email_domain_unverified,
        level: :warn,
        outcome: :signed_in,
        domain_id: domain_id,
        org_id: organization&.objid,
        email: OT::Utils.obscure_email(email.to_s),
        asserted_domain: asserted_domain,
        provider: provider,
        reason: :email_domain_unverified,
        required_by: requirement,
      )
    end

    # Whether `email_domain` lies inside a domain the tenant organization has
    # proven (Organization#owns_email_domain_through?: the flow's own domain
    # is always consulted, while its ownership is proven).
    #
    # @param custom_domain [Onetime::CustomDomain] the flow's domain
    # @param organization [Onetime::Organization] its owner
    # @param email_domain [String]
    # @return [Boolean]
    def self.tenant_owns_email_domain?(custom_domain, organization, email_domain)
      organization.owns_email_domain_through?(custom_domain, email_domain)
    end

    # Where a platform-path request lands when the install-wide OIDC issuer
    # does not match its discovery document (#4513).
    INSTALL_ISSUER_MISMATCH_REDIRECT = '/signin?auth_error=sso_issuer_mismatch'

    # Fail fast when the INSTALL-WIDE OIDC issuer (OIDC_ISSUER) differs from
    # the `issuer` its discovery document declares (#4513).
    #
    # Called on every platform path of omniauth_setup (canonical domain and
    # platform fallback), after tenant resolution has decided no tenant
    # credentials apply, and BEFORE the OmniAuth request phase runs discovery
    # and redirects to the IdP. The gem would refuse the mismatch there too
    # (OpenIDConnect::Discovery raises DiscoveryFailed -> generic sso_failed);
    # checking first lets the user see a specific error, the operator see
    # both issuers in one log line, and AuthConfig#sso_providers stop
    # advertising the provider while the verdict is cached.
    #
    # Scope, all of which must hold (#install_discovery_issuer_to_check):
    #   - request phase only — the callback of a flow that got this far has
    #     already passed the gem's own discovery check;
    #   - a discovery strategy whose route declares a :discovery_issuer_var
    #     (the registry's OIDC definition) with that env var set;
    #   - the strategy still carries that exact issuer, i.e. the boot-time
    #     install-wide options: placeholder registrations and tenant-injected
    #     options carry a different issuer and are never checked here (tenant
    #     issuers are validated by Test Connection and the gem).
    #
    # Verdicts come from SsoProvider::IssuerValidation (per-process cache:
    # match 1h, mismatch 2min). An :unknown verdict (timeout, network, non-JSON,
    # no string issuer) is not a mismatch: the request proceeds and the gem
    # succeeds or fails as before. The client secret is never logged.
    #
    # @param strategy [OmniAuth::Strategy, nil]
    # @param rodauth [Rodauth::Auth] redirect target
    # @param is_callback_phase [Boolean]
    def self.enforce_install_discovery_issuer!(strategy, rodauth, is_callback_phase)
      return if is_callback_phase

      verdict = install_discovery_issuer_verdict(strategy)
      return unless verdict&.rejected?

      Auth::Logging.log_auth_event(
        :omniauth_install_issuer_mismatch,
        level: :error,
        provider: strategy.name.to_s,
        configured_issuer: verdict.configured,
        discovered_issuer: verdict.discovered,
        reason: verdict.detail,
        hint: 'OIDC_ISSUER must equal the discovery document issuer exactly, including any trailing slash',
      )

      rodauth.send(:redirect, INSTALL_ISSUER_MISMATCH_REDIRECT)
    end

    # The IssuerValidation verdict for this strategy's install-wide issuer,
    # or nil when the strategy is out of scope. An unexpected error FAILS OPEN
    # to the gem's own discovery check (which still refuses a mismatch):
    # this is a diagnosis layer, and an exception escaping omniauth_setup
    # would turn every platform sign-in into a generic sso_failed.
    #
    # @param strategy [OmniAuth::Strategy, nil]
    # @return [Onetime::SsoProvider::IssuerValidation::Verdict, nil]
    def self.install_discovery_issuer_verdict(strategy)
      configured = install_discovery_issuer_to_check(strategy)
      return nil unless configured

      Onetime::SsoProvider::IssuerValidation.verify(configured)
    rescue StandardError => ex
      Auth::Logging.log_auth_event(
        :omniauth_install_issuer_check_error,
        level: :warn,
        error_class: ex.class.name,
        error_message: ex.message,
      )
      nil
    end

    # The install-wide issuer to check for this strategy, or nil when the
    # strategy is out of scope (see .enforce_install_discovery_issuer!).
    #
    # @param strategy [OmniAuth::Strategy, nil]
    # @return [String, nil]
    def self.install_discovery_issuer_to_check(strategy)
      return nil unless strategy.respond_to?(:options) && strategy.options[:discovery] == true

      configured = Onetime.auth_config.install_discovery_issuer_for_route(strategy.name)
      return nil unless configured
      return nil if configured == Onetime::SsoProvider::Oidc::DEFINITION.dig(:placeholder_options, :issuer)
      return nil unless strategy.options[:issuer] == configured

      configured
    end

    # Handle requests where no tenant SSO config is available.
    # Either allows fallback to platform credentials or rejects.
    #
    # Even when fallback is allowed, any NON-REQUEST phase (the callback,
    # and the SAML /metadata and /slo sub-paths) that still carries pending
    # tenant markers is refused: it belongs to a tenant flow whose config
    # went away mid-flow, not to a platform-fallback flow (see the rule on
    # clear_pending_tenant_context). Keyed on "not the request path" on
    # purpose: a pending tenant flow has nothing to gain from platform
    # metadata either, and one rule for every non-request phase is simpler
    # than enumerating sub-paths.
    #
    # Configured via auth_config.allow_platform_fallback_for_tenants?, but
    # fallback also requires the AUTH_ENABLED master switch: platform
    # credentials must not process sign-ins the app would ignore anyway
    # (SigninConfig.global_auth_enabled false → every session reads as
    # unauthenticated), so a global kill always takes the reject path.
    #
    # The fallback policy governs TENANT hosts only. A canonical-set host
    # (see canonical_domain?) reaches this helper when a CustomDomain record
    # is keyed on it (site.host or a link host moved onto a host a tenant had
    # already registered): omniauth_setup reads the record before it asks
    # whether the host is canonical, so the stale record routes an operator
    # host down the tenant path. The platform providers are that host's OWN,
    # and the display gate (ConfigSerializer#build_sso_config) advertises
    # them on an operator host without consulting the policy, so the policy
    # must not refuse them here either. The master switch still applies.
    #
    # Platform SAML is restricted to its pinned platform host on EVERY phase.
    # Domain ownership verification does not authorize a tenant to receive
    # platform assertions. Neither the ACS nor the platform EntityID is rebound.
    #
    # @param host [String] Request hostname for logging
    # @param rodauth [Rodauth] Rodauth instance (for redirect)
    # @param request [Rack::Request, nil] current request; nil preserves the
    #   generic policy helper contract for non-SAML callers
    # @raise [Rodauth::Error] if fallback not allowed
    def self.handle_missing_tenant_config(host, rodauth, request: nil)
      operator_host    = canonical_domain?(host)
      fallback_allowed = Onetime::CustomDomain::SigninConfig.global_auth_enabled &&
                         (operator_host || Onetime.auth_config.allow_platform_fallback_for_tenants?)

      if fallback_allowed
        strategy = request&.env&.fetch('omniauth.strategy', nil)
        if !request_bound_platform_acs_strategy?(strategy) ||
           Onetime::SsoProvider::Saml.platform_host?(host)
          if strategy&.on_request_path?
            # A new platform start supersedes whatever tenant flow was pending.
            clear_pending_tenant_context(rodauth.session)
          elsif strategy && pending_tenant_flow?(rodauth.session)
            # Non-request phase (callback, /metadata, /slo) with tenant markers
            # still pending: this response belongs to a TENANT flow whose
            # config is gone (record disabled
            # or deleted between request and callback). Running it with the
            # platform defaults would let the retained markers stamp it as a
            # validated tenant callback and join the tenant organization on
            # the strength of the platform IdP's assertion. Drop the whole
            # flow and refuse; without markers the callback is the legitimate
            # platform-fallback flow this helper started, and its own
            # binding is left alone.
            clear_pending_tenant_context(rodauth.session)

            Auth::Logging.log_auth_event(
              :omniauth_tenant_no_config,
              level: :warn,
              host: host,
              pending_tenant_flow_dropped: true,
            )

            rodauth.send(:redirect, '/signin?auth_error=sso_not_configured')
          end

          Auth::Logging.log_auth_event(
            operator_host ? :omniauth_canonical_domain_stale_record : :omniauth_tenant_fallback_to_platform,
            level: :debug,
            host: host,
          )
          return # Continue with platform defaults
        end
      end

      # Refused. The same rule as the fallback arm: whatever tenant flow was
      # pending is dropped with the refusal, on every phase. Nothing of a
      # request being started has been written yet (setup_phase precedes
      # request_phase), and a pending binding has no legitimate use after a
      # refusal — the response the browser was carrying is gone with the
      # redirect, and a binding left behind is exactly what the
      # tenant_context_missing belt exists to catch. Only the strategy
      # callers pass a request; the policy-only contract (request: nil) has
      # no session to drop.
      pending_tenant_flow_dropped = !request.nil? && pending_tenant_flow?(rodauth.session)
      clear_pending_tenant_context(rodauth.session) unless request.nil?

      Auth::Logging.log_auth_event(
        :omniauth_tenant_no_config,
        level: :warn,
        host: host,
        pending_tenant_flow_dropped: pending_tenant_flow_dropped,
      )

      rodauth.send(:redirect, '/signin?auth_error=sso_not_configured')
    end

    # Are tenant markers pending in this session (a tenant request phase ran
    # and no callback has consumed them yet)? Both key forms: the markers are
    # written as symbols, the live Rack session stringifies them, and a plain
    # Hash standing in for the session (unit specs) does not.
    #
    # @param session [#[]] the Rack session (or a Hash standing in for it)
    # @return [Boolean]
    def self.pending_tenant_flow?(session)
      !(session[:omniauth_tenant_domain_id] || session['omniauth_tenant_domain_id']).nil?
    end

    # Drop the whole pending tenant context: the tenant markers AND the
    # per-strategy binding the request phase parked (the pending SAML
    # AuthnRequest id, the OAuth/OIDC state / nonce / PKCE verifier / params).
    # They go together, always.
    #
    # THE RULE. A tenant flow whose config is refused or gone at ANY phase
    # drops the whole pending context; a platform-fallback flow's own binding
    # is never touched by a refusal. (A new tenant start drops whatever
    # binding is pending, platform-fallback included; see below.) Every
    # refusal path applies it:
    #
    #   - handle_missing_tenant_config, request path: a new platform start
    #     supersedes any abandoned tenant request in the same session.
    #   - handle_missing_tenant_config, any non-request phase WITH pending
    #     markers (callback, /metadata, /slo):
    #     the response belongs to a tenant flow whose config disappeared
    #     mid-flow; it is dropped and refused. Without markers the callback
    #     is the platform-fallback flow this helper itself started, and its
    #     binding is retained so it can complete.
    #   - handle_missing_tenant_config, fallback DENIED, every phase: the
    #     refusal drops whatever was pending, so no binding outlives it.
    #   - refuse_unusable_tenant_config, every phase: a record that cannot
    #     produce options refuses the flow outright.
    #   - refuse_unverified_tenant_domain, every phase: tenant SSO waiting
    #     only on domain verification refuses the flow outright (#4579).
    #   - reject_restricted_sso, every phase WITH pending markers: restrict_to
    #     takes SSO away on the host (the 404 that runs before the ladder).
    #
    # One refusal cannot apply it: a SAML response POSTed to the ACS URL is
    # stripped of cookies by SamlCallbackTransport, so the 404 Stage answers
    # for a route that is no longer active never sees the initiating session
    # (#4610). A context left behind that way, or by a flow the visitor
    # abandoned, ages out instead: drop_expired_tenant_context removes it
    # once it is older than PENDING_TENANT_CONTEXT_MAX_AGE. A new tenant
    # start (omniauth_setup, request path) also drops it before parking
    # fresh markers, so the new start time never covers an earlier binding.
    #
    # The markers alone are not enough. before_omniauth_callback_route reads
    # a missing :omniauth_tenant_domain_id as "platform-level auth" and skips
    # the tenant-mismatch check, enforce_tenant_email_domain!, and the
    # :validated_omniauth_domain_id stamp. If the binding survived, the
    # abandoned IdP tab could still complete later (InResponseTo naming the
    # old request id, once the tenant config is available again) and be
    # processed on the platform path: allowlist never consulted, identity
    # keyed by the bare EntityID. With the binding gone that response is
    # refused at the strategy (saml_no_pending_request / state mismatch),
    # which is the fail-closed outcome the pre-fallback code had — and the
    # tenant_context_missing refusal in before_omniauth_callback_route is
    # the belt should a binding ever outlive its markers regardless.
    #
    # Ordering: this runs in omniauth_setup, i.e. OmniAuth::Strategy#setup_phase,
    # which request_call invokes BEFORE it writes omniauth.params and before
    # request_phase writes the new state / request id — so nothing of the
    # request being started is touched. The markers themselves are rewritten
    # by the next tenant request phase, or stay absent for a platform one.
    #
    # Key forms match each writer: the tenant markers are written as symbols
    # here; the binding keys are the strategies' string literals (see
    # Onetime::SsoProvider::FlowSessionKeys). The live session stringifies
    # both, but the delete uses the writer's form regardless.
    def self.clear_pending_tenant_context(session)
      session.delete(:omniauth_tenant_domain_id)
      session.delete(:omniauth_tenant_host)
      session.delete(:omniauth_tenant_started_at)
      session.delete('omniauth_tenant_outcome_generation')
      Onetime::SsoProvider::FlowSessionKeys::ALL.each { |key| session.delete(key) }
    end

    # Drop a pending tenant context that is older than
    # PENDING_TENANT_CONTEXT_MAX_AGE (#4610).
    #
    # The request phase stores the time it parked the tenant markers
    # (:omniauth_tenant_started_at). omniauth_setup calls this first on every
    # phase, so a callback arriving for an expired context finds neither the
    # markers nor the per-strategy binding: the SAML strategy has no pending
    # request id and the OAuth/OIDC strategies have no state, and the
    # callback ends on the strategy's own failure path. A new request phase
    # is unaffected; it writes fresh markers after this runs.
    #
    # Markers without a readable start time count as expired. That covers a
    # session written before the start time was stored: a sign-in in
    # progress across that deploy has to be started again.
    #
    # A start time up to PENDING_TENANT_CONTEXT_CLOCK_SKEW in the future is
    # kept, so clock skew between servers does not drop a fresh sign-in.
    # One further ahead counts as expired.
    #
    # A session with no tenant markers is left as it is, so a platform
    # flow's binding is never touched here.
    #
    # @param session [#[], #delete] the Rack session (or a Hash standing in)
    # @param host [String] request public host (for logging)
    # @param now [Integer] current time, epoch seconds
    # @return [Boolean] true when a context was dropped
    def self.drop_expired_tenant_context(session, host, now: Time.now.to_i)
      return false unless pending_tenant_flow?(session)

      started_at = session[:omniauth_tenant_started_at] || session['omniauth_tenant_started_at']
      age        = started_at.is_a?(Integer) ? now - started_at : nil
      return false if age&.between?(-PENDING_TENANT_CONTEXT_CLOCK_SKEW, PENDING_TENANT_CONTEXT_MAX_AGE)

      clear_pending_tenant_context(session)

      Auth::Logging.log_auth_event(
        :omniauth_tenant_context_expired,
        level: :info,
        host: host,
        age_seconds: age,
        pending_tenant_flow_dropped: true,
      )
      true
    end

    # Answer an SSO route that restrict_to takes away on this host with the
    # router's 404 (ADR-034#reject-as-not-found-not-forbidden), and drop the
    # tenant flow pending in the session with it.
    #
    # Called by both omniauth hooks: omniauth_setup on every phase, and
    # before_omniauth_callback_route as its belt. The drop is the rule on
    # clear_pending_tenant_context, applied here because this 404 runs
    # BEFORE the tenant ladder and its own refusals. The case that reaches
    # it (#4579): an SSO-only custom domain (no SigninConfig of its own, so
    # its one method is the 'sso' host pin) whose verification lapses
    # between the request phase and the IdP's return. The pin stays while
    # the domain waits, the host resolves :unavailable, and the callback is
    # answered here instead of by refuse_unverified_tenant_domain. Without
    # the drop, the markers and the OIDC state / SAML request id outlived the
    # refusal and a replayed IdP response could complete the refused flow
    # once the domain verified again.
    #
    # Only when tenant markers are pending. Sessions are host-only cookies,
    # so pending markers belong to a flow started on THIS host, where every
    # SSO strategy is refused right now: nothing that could still complete
    # is touched. A session without markers has no tenant flow to drop and
    # is left exactly as it was.
    #
    # @param host [String] request public host (for logging)
    # @param request [Rack::Request] the current request (path + halt)
    # @param rodauth [Rodauth] Rodauth instance (for the session)
    # @param event [Symbol] audit event naming the hook that refused
    # @return [void] never returns normally — the halt ends the request
    def self.reject_restricted_sso(host, request, rodauth, event)
      pending_tenant_flow_dropped = pending_tenant_flow?(rodauth.session)
      clear_pending_tenant_context(rodauth.session) if pending_tenant_flow_dropped

      Auth::Logging.log_auth_event(
        event,
        level: :info,
        host: host,
        path: request.path,
        pending_tenant_flow_dropped: pending_tenant_flow_dropped,
      )

      request.halt(Auth::RestrictTo.not_found_response)
    end

    # True for a registered SAML provider whose platform ACS is host-pinned.
    def self.request_bound_platform_acs_strategy?(strategy)
      return false unless strategy&.class&.name == SAML_STRATEGY_CLASS

      Onetime::SsoProvider::Registry.request_bound_platform_acs_route?(strategy.options[:name])
    end

    # Inject tenant credentials into the OmniAuth strategy.
    #
    # Accesses the strategy from request.env['omniauth.strategy'] and
    # merges in the tenant's OAuth configuration.
    #
    # @param sso_config [Onetime::CustomDomain::SsoConfig] The SSO config
    # @param request [Rack::Request] The current request
    # @param rodauth [Rodauth] Rodauth instance (for throw_error_status)
    # @raise [Rodauth::Error] if strategy type doesn't match configuration
    def self.inject_tenant_credentials(sso_config, request, rodauth)
      strategy = request.env['omniauth.strategy']
      return unless strategy

      # A record that cannot produce usable options is REFUSED — never handed
      # to handle_missing_tenant_config, whose platform-fallback arm would run
      # this tenant's login through the PLATFORM's IdP: a broken record must
      # be reported as broken (sso_config_unusable), never silently downgraded
      # to a platform sign-in on the tenant's host. The Entra arm raises for a
      # tenant_id that is not a UUID. The SAML arm raises for an unreadable
      # (AAD-bound) or unusable trio — blank field, non-https URL,
      # unparseable or EXPIRED certificate (#4450). A SAML
      # strategy with a half-known trust anchor must not run at all; ruby-saml
      # answers a blank EntityID by SKIPPING issuer validation.
      options = begin
        sso_config.to_omniauth_options
      rescue Onetime::Problem => ex
        refuse_unusable_tenant_config(sso_config, ex, rodauth)
      end

      # Extract the strategy-specific options (excluding :strategy and :name keys
      # which are used for provider registration, not runtime configuration)
      expected_strategy = options.delete(:strategy)
      _strategy_name    = options.delete(:name)

      # Validate strategy type matches configuration to prevent credential injection
      # into wrong strategy (e.g., Google credentials into OIDC strategy)
      unless strategy_matches?(strategy, expected_strategy)
        Auth::Logging.log_auth_event(
          :omniauth_strategy_mismatch,
          level: :warn,
          expected_strategy: expected_strategy,
          actual_strategy: strategy.class.name,
          domain_id: sso_config.domain_id,
          provider_type: sso_config.provider_type,
        )
        rodauth.send(
          :throw_error_status,
          400,
          'provider_mismatch',
          "SSO provider mismatch: tenant configured #{sso_config.provider_type}, but request is for #{strategy.class.name}",
        )
      end

      Auth::Logging.log_auth_event(
        :omniauth_strategy_options_merging,
        level: :debug,
        strategy_class: strategy.class.name,
        options_keys: options.keys.join(','),
      )

      # Merge tenant options into strategy
      # This modifies the strategy's options hash in place
      merge_strategy_options(strategy, options)

      # SAML: our SP identifiers for THIS public host (#4450)
      inject_saml_sp_identifiers(strategy)

      # For OIDC strategies, clear memoized discovery data
      # The strategy may have cached the discovery document and client
      # from boot-time configuration; we need fresh instances.
      clear_oidc_memoization(strategy)
    end

    # Refuse a tenant flow whose SsoConfig cannot produce strategy options.
    #
    # Drops the WHOLE pending context first — the tenant markers AND the
    # per-strategy binding (clear_pending_tenant_context) — so the refusal
    # leaves nothing in the session for a later callback to complete. The
    # markers alone are not enough: a pending SAML AuthnRequest id that
    # survived a refused request could still be answered once the record is
    # repaired, and with the markers gone before_omniauth_callback_route
    # would read that answer as a platform-level sign-in. Fail closed: a
    # response bound to a request that was refused is refused too, on every
    # phase this runs on (request, callback, /metadata). Then redirects
    # to /signin with auth_error=sso_config_unusable — NOT the
    # sso_not_configured landing the missing-config path uses. A record
    # exists and is advertised (the availability ladder never checks
    # certificate expiry, on purpose: an expiry rung would feed the
    # restrict_to pin and could re-open password sign-in on an SSO-only
    # host), so "not configured" would send the visitor to the wrong fix.
    # The audit event is distinct and at :error: this is a broken record an
    # operator must fix, not a policy outcome. Scalars only; the Problem
    # message is built from fixed strings in the model (field names, a
    # certificate expiry date, an exception class name) and never carries
    # field content.
    #
    # @param sso_config [Onetime::CustomDomain::SsoConfig]
    # @param error [Onetime::Problem]
    # @param rodauth [Rodauth] Rodauth instance (for session + redirect)
    # @return [void] never returns normally — redirect halts the request
    def self.refuse_unusable_tenant_config(sso_config, error, rodauth)
      Auth::Logging.log_auth_event(
        :omniauth_tenant_config_unusable,
        level: :error,
        domain_id: sso_config.domain_id,
        provider_type: sso_config.provider_type,
        error: error.message,
      )

      clear_pending_tenant_context(rodauth.session)
      Onetime::CustomDomain::SsoSigninOutcome.record_failure!(
        sso_config.domain_id,
        stage: 'setup',
        code: 'sso_config_unusable',
        config: sso_config,
        provider_type: sso_config.provider_type,
      )

      rodauth.send(:redirect, '/signin?auth_error=sso_config_unusable')
    end

    # Refuse the flow when the ladder's failing rung means tenant SSO waits
    # only on ownership verification (#4579); return for every other rung.
    #
    # omniauth_setup has already run the ladder for its own logging, so its
    # reason is handed to SigninConfig.tenant_sso_awaiting_verification? —
    # which owns the rule — instead of running the ladder again. Only the
    # :domain_unverified rung costs a read (the SigninConfig).
    #
    # @param host [String] request public host
    # @param custom_domain [Onetime::CustomDomain]
    # @param sso_config [Onetime::CustomDomain::SsoConfig, nil] the loaded record
    # @param unavailable_reason [Symbol] SsoConfig.tenant_sso_unavailable_reason
    #   for custom_domain, computed in this request
    # @param rodauth [Rodauth] Rodauth instance (for session + redirect)
    # @return [nil] when the domain is not awaiting verification; otherwise
    #   the redirect halts the request
    def self.refuse_if_awaiting_verification(host, custom_domain, sso_config, unavailable_reason, rodauth)
      return unless Onetime::CustomDomain::SigninConfig.tenant_sso_awaiting_verification?(
        custom_domain.identifier, reason: unavailable_reason
      )

      refuse_unverified_tenant_domain(host, custom_domain, sso_config, rodauth)
    end

    # Refuse SSO on a custom domain whose tenant SSO waits only on ownership
    # verification (SigninConfig.tenant_sso_awaiting_verification?, #4579).
    #
    # Called from omniauth_setup (through refuse_if_awaiting_verification)
    # before any credential injection, and on every phase it runs on
    # (request, callback, SAML /metadata and the other sub-paths), for every
    # strategy on the host — the platform providers too. It never consults
    # handle_missing_tenant_config: the domain owner
    # set up and permitted their own IdP for this host, so a platform
    # fallback would sign visitors in through the operator's IdP instead, and
    # the refusal must name the real cause. The display halves offer no SSO
    # on the host either
    # (SsoConfig.sso_available_for_tenant_host?,
    # ConfigSerializer#build_sso_config), so a visitor only lands here from a
    # stale tab, a crafted URL, or a flow started before verification
    # lapsed.
    #
    # Same shape as refuse_unusable_tenant_config: drop the WHOLE pending
    # context first, so a tenant flow started while the domain was verified
    # cannot complete through a callback that arrives after verification
    # lapsed, nor later on the platform path once the markers are gone. Then
    # redirect to /signin with auth_error=sso_domain_unverified, which tells
    # the visitor SSO on this domain is not active yet — not the
    # sso_not_configured landing (a record exists) and not
    # sso_config_unusable (nothing is broken).
    #
    # :warn, not :error: an unverified domain is a pending setup step for the
    # domain owner, not a broken record — but every hit is a refused sign-in,
    # so it is above the :info the other ladder rungs log at. Scalars only.
    #
    # @param host [String] request public host
    # @param custom_domain [Onetime::CustomDomain]
    # @param sso_config [Onetime::CustomDomain::SsoConfig, nil] the hook's
    #   loaded record; nil when the ladder's own lookup found a record created
    #   after the hook's (the ladder re-reads when handed nil). The refusal
    #   does not depend on it; it only names the provider type in the log.
    # @param rodauth [Rodauth] Rodauth instance (for session + redirect)
    # @return [void] never returns normally — redirect halts the request
    def self.refuse_unverified_tenant_domain(host, custom_domain, sso_config, rodauth)
      pending_tenant_flow_dropped = pending_tenant_flow?(rodauth.session)

      Auth::Logging.log_auth_event(
        :omniauth_tenant_domain_unverified,
        level: :warn,
        host: host,
        domain_id: custom_domain.identifier,
        provider_type: sso_config&.provider_type,
        pending_tenant_flow_dropped: pending_tenant_flow_dropped,
      )

      clear_pending_tenant_context(rodauth.session)

      rodauth.send(:redirect, '/signin?auth_error=sso_domain_unverified')
    end

    # Refuse SSO on a host whose CustomDomain record could not be read
    # (#4668), on every phase omniauth_setup runs on.
    #
    # Consults only the lookup DomainStrategy published for the request
    # (Onetime::CustomDomain::Lookup, state read_failed) and never reads
    # itself: Lookup.for_host would read, and publish, for a canonical host,
    # and acting on that read would refuse the operator's own providers
    # during a datastore blip the rest of this hook survives
    # (resolve_custom_domain answers nil, canonical_domain? keeps the
    # platform defaults). A published read_failed lookup is always for a
    # non-canonical host, which is the host public_host returns.
    #
    # Same shape as refuse_unverified_tenant_domain: the whole pending
    # tenant context is dropped first, so a flow started while the record
    # was readable cannot complete through a callback that arrives while it
    # is not, nor later on the platform path once the markers are gone.
    # Then a redirect to /signin with auth_error=domain_unavailable, the
    # same copy Onetime::DomainUnavailable gives the Rodauth routes. The
    # exception class is logged, never answered: the redirect is the same
    # whatever the read raised. Scalars only.
    #
    # @param host [String] request public host
    # @param request [Rack::Request] current request
    # @param rodauth [Rodauth] Rodauth instance (for session + redirect)
    # @return [nil] when the request's domain read did not fail; otherwise
    #   the redirect halts the request
    def self.refuse_unavailable_domain(host, request, rodauth)
      lookup = request.env[Onetime::CustomDomain::Lookup::ENV_KEY]
      return unless lookup.is_a?(Onetime::CustomDomain::Lookup) && lookup.read_failed?

      pending_tenant_flow_dropped = pending_tenant_flow?(rodauth.session)

      Auth::Logging.log_auth_event(
        :omniauth_domain_lookup_failed,
        level: :error,
        host: host,
        path: request.path,
        error_class: lookup.error.class.name,
        error: lookup.error.message,
        pending_tenant_flow_dropped: pending_tenant_flow_dropped,
      )

      clear_pending_tenant_context(rodauth.session)

      rodauth.send(:redirect, '/signin?auth_error=domain_unavailable')
    end

    # Derive the SAML SP identifiers for a TENANT flow from the request's
    # public host (#4450).
    #
    #   assertion_consumer_service_url = full_host + callback_path
    #   sp_entity_id                   = full_host + request_path + '/metadata'
    #
    # The platform definition's sp_entity_id is a boot-time constant naming
    # the canonical host. A tenant's IdP is configured against the TENANT's
    # domain, so both values must name the host the visitor is actually on —
    # and must be identical on the request phase (written into the
    # AuthnRequest), the callback phase (ruby-saml validates the response's
    # Audience against sp_entity_id and its Destination/Recipient against the
    # ACS URL), and the /metadata sub-path (what the tenant's IdP admin
    # imports). This hook runs on all three and derives them the same way
    # each time. sp_entity_id is the URL the metadata is served from — the
    # convention IdP admins expect, and the same shape as the platform
    # default (Onetime::SsoProvider::Saml.platform_sp_entity_id).
    #
    # `strategy.full_host` is the PUBLIC host (the override installed in
    # features/omniauth.rb, #4224) — never request.host, which behind a
    # Host-rewriting proxy is the origin target, a host the tenant's IdP has
    # never heard of. The API serializer shows the admin the same two values
    # (DomainsAPI::Logic::SsoConfig::Serializers#saml_sp_identifiers); keep
    # the path shapes in step.
    #
    # Runs ONLY after tenant options were injected: a platform SAML flow
    # keeps the platform's registered sp_entity_id, pinned to site.host at
    # boot (Onetime::SsoProvider::Saml.platform_options), and its ACS stays
    # boot-pinned on the canonical host. Platform SAML on any other host is
    # refused by handle_missing_tenant_config, even for verified custom domains.
    #
    # @param strategy [OmniAuth::Strategy] The active strategy
    # @return [void]
    def self.inject_saml_sp_identifiers(strategy)
      # By NAME on purpose (see SAML_STRATEGY_CLASS): instance_of? would need
      # the constant, and with it omniauth-saml, loaded in every process.
      return unless strategy.class.name == SAML_STRATEGY_CLASS # rubocop:disable Style/ClassEqualityComparison

      base                                              = strategy.full_host
      strategy.options[:assertion_consumer_service_url] = base + strategy.callback_path
      strategy.options[:sp_entity_id]                   = "#{base}#{strategy.request_path}/metadata"
    end

    # Check if the active OmniAuth strategy matches the expected type.
    #
    # @param strategy [OmniAuth::Strategy] The active strategy instance
    # @param expected_type [Symbol] Expected strategy type from CustomDomain::SsoConfig
    # @return [Boolean] true if strategy class matches expected type
    def self.strategy_matches?(strategy, expected_type)
      return false unless strategy && expected_type

      expected_classes = STRATEGY_CLASS_MAP[expected_type]
      return false unless expected_classes

      expected_classes.include?(strategy.class.name)
    end

    # Merge options into the strategy, handling nested client_options.
    #
    # Only :client_options is merged key-by-key (the OIDC redirect_uri set
    # earlier in omniauth_setup must survive). Every other value — including
    # SAML's nested :security hash (#4450) — REPLACES what the strategy was
    # registered with, and for :security that is the required behaviour, not
    # an accident: the tenant arm always supplies the FULL hardened hash from
    # the shared builder, so replacement can only ever install the complete
    # set, whereas a key-by-key merge would let a future registered key the
    # tenant hash lacks survive into a tenant flow. Pinned in
    # omniauth_tenant_helpers_spec.
    #
    # @param strategy [OmniAuth::Strategy] The active strategy
    # @param options [Hash] Options to merge
    def self.merge_strategy_options(strategy, options)
      options.each do |key, value|
        if key == :client_options && value.is_a?(Hash)
          # Deep merge client_options for OIDC
          strategy.options[:client_options] ||= {}
          value.each do |client_key, client_value|
            strategy.options[:client_options][client_key] = client_value
          end
        else
          strategy.options[key] = value
        end
      end
    end

    # Clear memoized OIDC discovery data on the strategy.
    #
    # OmniAuth::Strategies::OpenIDConnect memoizes @config (discovery doc)
    # and @client (OpenIDConnect::Client instance). When we inject new
    # credentials at runtime, these cached objects have stale data.
    #
    # @param strategy [OmniAuth::Strategy] The active strategy
    def self.clear_oidc_memoization(strategy)
      # Only clear for OIDC-based strategies
      return unless strategy.respond_to?(:options) &&
                    strategy.options[:discovery] == true

      # Clear memoized instance variables if they exist
      # This forces the strategy to re-fetch discovery and re-create client
      strategy.instance_variable_set(:@config, nil) if strategy.instance_variable_defined?(:@config)
      strategy.instance_variable_set(:@client, nil) if strategy.instance_variable_defined?(:@client)

      Auth::Logging.log_auth_event(
        :omniauth_oidc_memoization_cleared,
        level: :debug,
        strategy_class: strategy.class.name,
      )
    end
  end
end
