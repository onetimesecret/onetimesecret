# apps/web/auth/restrict_to.rb
#
# frozen_string_literal: true

#
# Runtime enforcement of `restrict_to` (ADR-034#restrict-to-is-an-access-control-not-a-display-preference
# + #reject-as-not-found-not-forbidden, issue #4139).
#
# WHAT THIS CLOSES
#   PR #4130 shipped the DISPLAY half: a restricted host renders exactly one
#   sign-in method. The server still ACCEPTED a crafted POST to every other
#   method's endpoint. ADR-034#restrict-to-is-an-access-control-not-a-display-preference
#   makes `restrict_to` an access control: when
#   resolution yields a single method for a request host, the server MUST
#   reject submission of every other method on that host.
#
# REJECT SHAPE — 404, not 403 (ADR-034#reject-as-not-found-not-forbidden)
#   A restricted-away method presents NO reachable surface, matching Rodauth's
#   behavior for a feature that was never loaded. A 403 gate would leave the
#   handler mounted and reachable — "configuration presenting as availability",
#   the exact shape ADR-034#restrict-to-is-an-access-control-not-a-display-preference
#   exists to kill. The body is the router's shared
#   Auth::ErrorTranslator::NOT_FOUND_BODY so a gated route is byte-identical to
#   an undefined one.
#
#   SsoOnlyGating's 403 + error_key is DELIBERATELY NOT reconciled with this
#   (ADR-034#reject-as-not-found-not-forbidden, scope note): it governs
#   account-scoped credential MANAGEMENT for
#   an already-identified user, where an actionable error beats a mystery.
#
#   ONE EXCEPTION: 503 when the policy itself
#   could not be READ (Onetime::SigninPolicyUnavailable, raised from
#   resolution_for). A 404 here would be the gate claiming a restriction it
#   never managed to look up — mystery not-founds on the sign-in routes of an
#   install that may restrict nothing, indistinguishable from a routing
#   regression. The 404 of ADR-034#reject-as-not-found-not-forbidden hides
#   policy-gated methods; an unreadable policy has
#   nothing to hide, and "the backend read failed, retry" is both the truth and
#   the alertable signal.
#
# MECHANISM — before_rodauth (ADR-038#gate-at-before-rodauth): Rodauth routes
#   never pass through Otto and cannot be un-mounted per request or host, so
#   the gate is request-time and *emulates* non-existence from the one
#   chokepoint where `@current_route` is known and nothing has executed yet.
#
# WHERE THIS LIVES, AND WHY NOT UNDER config/hooks/. This is the POLICY, and it
# has three callers in two different worlds: the Rodauth hook
# (config/hooks/restrict_to.rb), the OmniAuth hooks
# (config/hooks/omniauth_tenant.rb), and two plain Roda routes
# (routes/link_sso.rb, routes/sso_link_confirm.rb). Everything under config/ can
# only be required once Auth::Config exists (it is namespaced into it), which
# the route files and their unit specs do not require and must not be made to.
# So the policy lives here, beside error_translator.rb, as a plain module with
# no boot chain, and config/hooks/restrict_to.rb is the thin Rodauth wiring.
#
# THIS IS NOT THE WHOLE GATE. Three surfaces, and a gap in any one leaves
# enforcement open while looking closed:
#   1. Rodauth routes — config/hooks/restrict_to.rb, which calls .enforce_route!
#      from before_rodauth.
#   2. SSO (OmniAuth request phase) — NOT in route_hash at all; served by
#      middleware, so before_rodauth never fires. Gated in
#      config/hooks/omniauth_tenant.rb (omniauth_setup +
#      before_omniauth_callback_route) and in the app-owned SSO linking routes
#      (routes/link_sso.rb, routes/sso_link_confirm.rb) via .allows?.
#   1a. SIBLING GATE, same chokepoint: `restrict_to` answers WHICH methods may
#      be offered, never WHETHER sign-in is offered at all. The per-domain
#      `signin_enabled` opt-in (ADR-024, custom domains default OFF) is the
#      availability half and lives in apps/web/auth/signin_enabled.rb; it is
#      invoked from the same before_rodauth block (hooks do not chain, so it
#      cannot register its own). Do NOT fold it in here: this resolver's
#      invariant is that an absent restriction gates nothing, and teaching it
#      to manufacture one from an absence takes SSO-only tenants dark — #4139.
#   3. Simple mode — POST /auth/login is served by Core, not Rodauth
#      (apps/web/core/routes.txt). Gated in
#      Core::Controllers::Base#restrict_to_allows?.
#
# See: docs/adr/adr-034-restrict-to-enforcement.md — normative:
#      #restrict-to-is-an-access-control-not-a-display-preference,
#      #degradation-is-fail-closed, #reject-as-not-found-not-forbidden — and
#      lib/onetime/models/custom_domain/signin_config.rb (the resolver of
#      ADR-034#resolution-is-model-owned; resolution is owned there and
#      re-derived nowhere).
#

require 'json'

require 'onetime/models/custom_domain/signin_config'
require 'onetime/models/custom_domain/sso_config'
require_relative 'error_translator'
require_relative 'lib/logging'

module Auth
  module RestrictTo
    # Sign-in method a pre-auth Rodauth route belongs to, keyed by
    # `@current_route` (ADR-038#classify-by-symbol-not-url).
    #
    # Every route here goes dark when its method is restricted away. Secondary
    # endpoints are included on purpose
    # (ADR-034#reject-as-not-found-not-forbidden): a gate that covers POST /login
    # and misses the ceremony-start endpoint leaves the gap open while looking
    # closed, which is worse than no gate because it invites documenting
    # restrict_to as an access control it does not provide.
    PRE_AUTH_ROUTES = {
      # --- password ---------------------------------------------------------
      login: 'password',
      # These three are password routes by default, but become WebAuthn routes
      # when Rodauth's webauthn_verify_account feature is loaded. See
      # WEBAUTHN_VERIFY_ACCOUNT_ROUTES below.
      create_account: 'password',
      verify_account: 'password',
      verify_account_resend: 'password',
      reset_password_request: 'password',
      reset_password: 'password',

      # --- email_auth (magic links) ----------------------------------------
      email_auth_request: 'email_auth',
      email_auth: 'email_auth',

      # --- webauthn (passkeys) ---------------------------------------------
      webauthn_login: 'webauthn',
      webauthn_autofill_js: 'webauthn',
    }.freeze

    # Rodauth's webauthn_verify_account feature changes the signup ceremony
    # without changing its route names: verify_account_set_password? becomes
    # false, verification registers a WebAuthn credential in place of a
    # password, and its autologin is marked as `webauthn`. While email
    # verification is on, an ordinary sign-up stores no password with or
    # without the feature (create_account_set_password? is true for a valid
    # invitation only, config/features/account_management.rb); what the
    # feature changes is the credential the verification page sets.
    # Resending the verification email must follow the same classification
    # so that a WebAuthn-only signup can complete after an expired or lost
    # email.
    WEBAUTHN_VERIFY_ACCOUNT_ROUTES = [
      :create_account,
      :verify_account,
      :verify_account_resend,
    ].freeze

    # WebAuthn routes that are reachable only with a partially-authenticated
    # session (require_login + require_two_factor_not_authenticated), i.e. the
    # SECOND-FACTOR ceremony rather than a sign-in method offer.
    #
    # NOT gated, per ADR-034#reject-as-not-found-not-forbidden. The endpoint
    # enumeration originally listed these; it was wrong and the section's own
    # principle overrides it. `restrict_to`
    # governs which methods may be OFFERED as a sign-in choice on a host. A
    # second factor is not a choice — the account already authenticated with a
    # first factor the host permits, and the second factor is a property of the
    # ACCOUNT, which is the #4138 axis, not the request host.
    #
    # Gating them is a lockout: on a host restricted to 'sso' or 'password', an
    # account whose second factor is a passkey could never complete the
    # challenge. Note the internal inconsistency that made this obvious —
    # `otp_auth` (the TOTP second-factor ceremony) sits in UNGATED_ROUTES. The
    # same ceremony must not be gated for one authenticator and exempt for
    # another.
    SECOND_FACTOR_ROUTES = {
      webauthn_auth: 'webauthn',
      webauthn_auth_js: 'webauthn',
    }.freeze

    GATED_ROUTES = PRE_AUTH_ROUTES.freeze

    # Routes this gate deliberately does NOT touch
    # (ADR-038#classify-exhaustively-or-fail): an unclassified route silently
    # defaulting to "allowed" is how surface #1 rots.
    #
    # Four reasons appear here:
    #   - ACCOUNT-SCOPED (ADR-034#reject-as-not-found-not-forbidden "Scope"):
    #     reachable only when authenticated, so keying them to the REQUEST HOST
    #     is the wrong axis. They belong to SsoOnlyGating / ADR-035.
    #   - INSTALL-WIDE SECURITY POSTURE: MFA/lockout are explicitly not
    #     per-domain overridable (ADR-024 scope boundary).
    #   - NOT A SIGN-IN METHOD: logout must never 404.
    #   - IDENTITY-PROVIDER ENDPOINTS (config/features/oauth.rb, mounted only
    #     with AUTH_OAUTH_ENABLED): this install is the IdP signing a relying
    #     party's user in ELSEWHERE; none of the five is a sign-in method this
    #     host offers. `authorize` is account-scoped (rodauth-oauth's
    #     require_authorizable_account → require_account); token, revoke and
    #     userinfo authenticate by client credentials or bearer token, and jwks
    #     is public key material. Same reasoning as Auth::SigninGate.
    UNGATED_ROUTES = [
      *SECOND_FACTOR_ROUTES.keys, # second-factor ceremony, not a method offer (ADR-034#reject-as-not-found-not-forbidden)
      :logout,
      :remember,
      :close_account,
      :change_password,
      :change_login,
      :verify_login_change,
      :confirm_password,
      :unlock_account,
      :unlock_account_request,
      :otp_auth,
      :otp_setup,
      :otp_disable,
      :otp_unlock,
      :recovery_auth,
      :recovery_codes,
      :two_factor_auth,
      :two_factor_manage,
      :two_factor_disable,
      :webauthn_setup,
      :webauthn_setup_js,
      :webauthn_remove,
      # identity-provider endpoints (see above)
      :authorize,
      :token,
      :revoke,
      :userinfo,
      :jwks,
    ].freeze

    class << self
      # Gate the currently-matched Rodauth route.
      #
      # @param rodauth [Rodauth::Auth]
      def enforce_route!(rodauth)
        route       = rodauth.current_route
        method_name = GATED_ROUTES[route]
        return unless method_name

        if WEBAUTHN_VERIFY_ACCOUNT_ROUTES.include?(route) && rodauth.features.include?(:webauthn_verify_account)
          method_name = 'webauthn'
        end

        enforce_method!(rodauth, method_name, route)
      end

      # Gate an explicit sign-in method for the current request.
      #
      # @param rodauth [Rodauth::Auth]
      # @param method_name [String] one of SigninConfig::RESTRICT_TO_VALUES
      # @param route [Symbol] for logging only
      def enforce_method!(rodauth, method_name, route)
        # Internal requests (Rodauth's internal_request feature) synthesize a
        # bare env with no Host and no DomainStrategy classification, and are
        # server-initiated app operations rather than a visitor choosing a
        # sign-in method on a host — e.g. invite signup autologin. Gating them
        # would break app flows for a policy about REQUEST HOSTS that an
        # internal request does not have. handle_internal_request calls
        # before_rodauth directly, so this guard is load-bearing.
        return if rodauth.send(:internal_request?)

        resolution = resolution_for(rodauth.request.env)
        return if resolution.allows?(method_name)

        Auth::Logging.log_auth_event(
          :restrict_to_route_rejected,
          level: :info,
          route: route,
          auth_method: method_name,
          restrict_to: resolution.restrict_to,
          restrict_state: resolution.state,
          restrict_source: resolution.source,
          host: rodauth.request.env['onetime.display_domain'],
          path: rodauth.request.path,
        )

        rodauth.request.halt(not_found_response)
      end

      # Whether `method_name` may be used on the host this request arrived on.
      #
      # Public entry point for the surfaces that are NOT Rodauth routes: the
      # OmniAuth hooks (middleware-served request phase) and the app-owned SSO
      # linking routes.
      #
      # NARROWING FILTER ONLY — callers still AND this with the method's own
      # enablement check (see RestrictToResolution#allows?).
      #
      # RAISES RATHER THAN ANSWERING when the policy for this host could not be
      # read (Onetime::SigninPolicyUnavailable → 503; see resolution_for). A
      # boolean cannot carry "I do not know", and every caller of this method
      # is a gate whose false is a 404 — the one shape that must NOT stand in
      # for an unreadable policy. Callers do not rescue it: both edges
      # translate it (Auth::ErrorTranslator for the Roda auth router,
      # otto_hooks for Core and the invite API).
      #
      # @param env [Hash] Rack env
      # @param method_name [String, Symbol]
      # @raise [Onetime::SigninPolicyUnavailable] on an unreadable host policy
      # @return [Boolean]
      def allows?(env, method_name)
        resolution_for(env).allows?(method_name)
      end

      # Resolver output for the request host (ADR-034#resolution-is-model-owned).
      #
      # This method GATHERS INPUTS ONLY. Precedence between global and domain,
      # and the fail-closed degradation of a restriction whose method cannot be
      # honored, are decided by SigninConfig.resolve_restrict_to and re-derived
      # nowhere — mirroring ConfigSerializer#restrict_to_resolution, the display
      # consumer, so the rendered page and the route gate cannot disagree.
      #
      # @param env [Hash] Rack env
      # @raise [Onetime::SigninPolicyUnavailable] when a datastore read failed
      #   on a host that could have a per-domain policy, so its policy is unknown
      # @return [Onetime::CustomDomain::SigninConfig::RestrictToResolution]
      def resolution_for(env)
        domain_id     = domain_id_for(env)
        signin_config = Onetime::CustomDomain::SigninConfig.find_by_domain_id(domain_id) if domain_id
        inherited     = global_restrict_to(env, domain_id, signin_config)

        Onetime::CustomDomain::SigninConfig.resolve_restrict_to(
          inherited.value,
          signin_config,
          # #4165: pass pin_established so the availability check trusts the
          # SSO pin's own proof instead of re-consulting AuthConfig.
          available: restriction_available_for_host?(
            env,
            inherited.value,
            signin_config,
            domain_id,
            already_established: inherited.pin_established,
          ),
        )
      rescue Redis::BaseError => ex
        # THREE READS CAN RAISE HERE, all on the hot path of every request to a
        # custom host: the CustomDomain lookup, the SigninConfig lookup, and the
        # SSO probes behind the 'sso' host pin and the availability gathering.
        # So this path is reached by a transient blip, not only by a real
        # outage — which is exactly why it may not guess. The rule (fail closed
        # unless the host is positively one of the operator's own, whose policy
        # is in-memory and therefore still fully known) is
        # SigninConfig.resolve_lookup_failure, shared with the simple-mode gate
        # so both cannot drift; all that belongs here is the logging and reading
        # the request classification out of the Rack env.
        log_domain_lookup_failure(env, ex)
        Onetime::CustomDomain::SigninConfig.resolve_lookup_failure(
          domain_strategy: env['onetime.domain_strategy'],
        )
      end

      # Whether an inherited restriction is usable on this request host.
      #
      # Thin wrapper, on purpose: the availability POLICY is
      # SigninConfig.restriction_available_for_request? (ADR-034#resolution-is-model-owned — the
      # display serializer and the settings API ask the same method, so no
      # consumer can narrow an inherited restriction the others do not). All
      # that belongs to the web layer is reading the request classification out
      # of the Rack env, which is what this does.
      #
      # @param already_established [Boolean] see global_restriction_available? (#4165)
      def restriction_available_for_host?(env, global, signin_config, domain_id, already_established: false)
        Onetime::CustomDomain::SigninConfig.restriction_available_for_request?(
          global,
          signin_config,
          domain_id: domain_id,
          custom_host: env['onetime.domain_strategy'] == :custom,
          already_established: already_established,
        )
      end

      def log_domain_lookup_failure(env, exception)
        Auth::Logging.log_auth_event(
          :restrict_to_domain_lookup_failed,
          level: :error,
          host: env['onetime.display_domain'],
          error: exception.message,
        )
      end

      # The restriction the request HOST inherits when no enabled per-domain
      # config speaks — the `global` input to the resolver.
      #
      # Thin wrapper, same shape as restriction_available_for_host? above: the
      # pin POLICY (including the no-enabled-config precondition and the
      # SsoConfig.sso_available_for_tenant_host? predicate it fires on) is
      # SigninConfig.inherited_restrict_to, so the display serializer, this gate
      # and the settings API cannot inherit three different restrictions for one
      # host. All that belongs to the web layer is reading the request
      # classification out of the Rack env.
      def global_restrict_to(env, domain_id, signin_config)
        Onetime::CustomDomain::SigninConfig.inherited_restrict_to(
          signin_config,
          domain_id: domain_id,
          custom_host: env['onetime.domain_strategy'] == :custom,
        )
      end

      # CustomDomain identifier for the request host, or nil.
      #
      # Read from the request's shared lookup (#4220), which DomainStrategy
      # published or which is read here on first use. #record! re-raises a
      # failed read (#4157): answering nil instead would make resolution_for's
      # rescue unreachable for the FIRST of the three reads its comment names —
      # a blip would resolve as "host has no tenant config" and inherit the
      # operator's global restrict_to instead of failing closed.
      #
      # @raise [Redis::BaseError] handled by resolution_for
      def domain_id_for(env)
        display_domain = env['onetime.display_domain']
        return nil if display_domain.to_s.empty?

        Onetime::CustomDomain::Lookup.for(env).record!&.identifier
      end

      # The router's shared 404 — a gated route must be indistinguishable from
      # an undefined one (ADR-034#reject-as-not-found-not-forbidden). Built here
      # rather than reusing the router's
      # status_handler because request.halt bypasses Roda's status handlers.
      #
      # It bypasses the router's default headers too, so the one the router
      # adds to every answer it finishes (`plugin :default_headers`,
      # router.rb, #4461) is stated here, in the same order: without it an
      # undefined path's 404 carried cache-control and a gated route's did not,
      # telling the two apart. Content-length is added outside the app
      # (Rack::ContentLength) for both.
      def not_found_response
        [
          404,
          { 'content-type' => 'application/json', 'cache-control' => 'private, no-store' },
          [JSON.generate(Auth::ErrorTranslator::NOT_FOUND_BODY)],
        ]
      end
    end
  end
end
