# lib/onetime/middleware/registry.rb
#
# frozen_string_literal: true

#
# Central registry of security/middleware components.
#
# This is the single component table that middleware consumers draw from.
# It is consumed by Onetime::Middleware::Security (which mounts eight of the
# config-toggled protections), by Onetime::Application::MiddlewareStack
# (which mounts CookieTossing above the session middleware), and by the
# per-app middleware profiles
# (Onetime::Application::MiddlewareProfile), which replaced the ad-hoc
# environment-conditional `use` blocks (e.g. apps/web/auth/application.rb's
# former production-only stack).
#
# Each entry: display name => {
#   key:                Symbol   — operator config toggle under site.middleware
#   klass:              Class    — the Rack middleware class
#   options:            Hash     — (optional) keyword options for the middleware
#   warn_when_disabled: Boolean  — project guidance: log a warning when disabled
# }
#
# `key` is operator configuration (whether this deployment runs a component).
# `warn_when_disabled` is project-owner guidance (whether disabling it merits
# review). They intentionally remain separate so operator and owner choices can
# disagree visibly in the startup log.

require 'rack'
require 'rack/protection'
require 'rack/utf8_sanitizer'

require_relative '../application/path_forms'
require_relative 'cookie_tossing'
require_relative 'http_origin_options'
require_relative 'instrumented_authenticity_token'
require_relative 'permissions_policy'
require_relative 'xss_header'

module Onetime
  module Middleware
    module Registry
      # The one Referrer-Policy value for every response and every document
      # of the applications. Two answers that are made above the applications
      # send no-referrer: the SAML callback transport and the bad-request page
      # of ValidateAPIParams. Neither starts a native form POST.
      #
      # Four emitters use it. Three read it, and the meta tag in
      # apps/web/core/templates/partials/head-base.rue repeats it literally
      # (spec/integration/simple/rhales_migration_spec.rb pins the two
      # together):
      #
      #   1. Otto (routed HTML, JSON, static files, its own 404/500):
      #      Onetime::Application::Base assigns it to each Otto router's
      #      security_config.referrer_policy (otto >= 2.12, delano/otto#281).
      #   2. Rack::Protection::ReferrerPolicy below, for every non-Otto response
      #      (the Roda auth app). It fills only a missing header, so Otto's
      #      value is never overwritten.
      #   3. The <meta name="referrer"> in head-base.rue, which is what sets the
      #      document's policy for the navigations the SPA starts.
      #   4. The same meta element in apps/web/auth/views/layout.erb, for the
      #      form POST of the OAuth consent page.
      #
      # Why strict-origin (ADR-049, #4542). Secret links carry secret
      # identifiers in the URL path, so the path and query must never reach a
      # Referer header (2026-08-02 audit, M-3.2); strict-origin sends
      # scheme://host[:port] only, and nothing at all on an https -> http
      # downgrade. no-referrer is not usable here: the Fetch standard
      # serializes the Origin header of a document-navigation POST as `null`
      # under no-referrer, so the native form POSTs that start SSO
      # (src/shared/utils/sso.ts submitSsoLogin) arrived with `Origin: null`
      # and Rack::Protection::HttpOrigin refused them. The trade is
      # origin-only disclosure: every destination, same-origin or
      # cross-origin, learns the scheme, host, and port of the referring page
      # (for a custom domain, the tenant hostname), never a path or query.
      # docs/adr/adr-049-referrer-policy-strict-origin.md carries the full
      # argument and the cited spec text.
      REFERRER_POLICY = 'strict-origin'

      COMPONENTS = {
        # UTF-8 Sanitization: Ensures request parameters use valid UTF-8 encoding.
        'UTF8Sanitizer' => {
          key: :utf8_sanitizer,
          klass: Rack::UTF8Sanitizer,
          options: { sanitize_null_bytes: true },
          warn_when_disabled: true,
        },

        # CSRF Protection (Token-based): Validates 'shrimp' authenticity tokens.
        #
        # This middleware validates CSRF tokens for all state-changing requests (POST, PUT, etc.)
        # using Rack::Protection::AuthenticityToken. The raw token is stored in session[:csrf],
        # but forms submit a MASKED version (different each request) to mitigate BREACH attacks.
        #
        # Bypass rules:
        # - SSO routes (/auth/sso/*): Use OAuth 'state' parameter for CSRF protection
        # - OAuth IdP routes, only while the IdP is enabled: client credentials or bearer
        #   tokens, and Rodauth's own form token on /auth/authorize
        # - API routes WITHOUT an authenticated session cookie: no ambient credential to
        #   forge, so no CSRF vector (Basic-Auth API-key clients, anonymous/programmatic
        #   callers, unauthenticated secret recipients, the /api/incoming/* inbound surface)
        # - Web/SPA + session-authenticated API routes: Must include X-CSRF-Token header
        #   (Axios interceptor) or 'shrimp' form param, whatever Authorization header
        #   the request also carries
        #
        # Note: API v1 has no session/cookie auth (Basic Auth or anonymous only), so v1
        # requests never carry an authenticated session and always bypass. API v2/v3
        # support session auth; a logged-in SPA user hitting those endpoints is required
        # to present a CSRF token (the allow_if lambda enforces this by checking for an
        # authenticated session cookie).
        #
        # Each exemption holds only when EVERY form of the path satisfies it
        # (Application::PathForms): this check runs before
        # Rack::Protection::PathTraversal and the router's normalization, so
        # judging the raw string would exempt /auth/sso/../login, which routes
        # as /auth/login.
        #
        # See also: apps/web/auth/config/hooks/omniauth.rb for Rodauth-side bypass
        'AuthenticityToken' => {
          key: :authenticity_token,
          # Subclass of Rack::Protection::AuthenticityToken that stamps
          # env['onetime.csrf.rejected'] on rejection so CsrfResponseHeader can
          # distinguish a real CSRF 403 from an unrelated 403. See
          # InstrumentedAuthenticityToken for why the subclass (not an :instrumenter).
          klass: Onetime::Middleware::InstrumentedAuthenticityToken,
          options: {
            authenticity_param: 'shrimp',
            allow_if: ->(env) {
              req   = Rack::Request.new(env)
              # A path whose forms cannot be computed gets no exemption: the
              # request must carry the token.
              forms = begin
                Onetime::Application::PathForms.forms_in(env, req.path)
              rescue StandardError => ex
                OT.le "[csrf] path normalization failed, requiring the token: #{ex.class}"
                nil
              end
              return false if forms.nil?

              every = ->(&test) { forms.all?(&test) }

              # SSO routes use OAuth state parameter for CSRF protection
              return true if every.call { |path| path.start_with?('/auth/sso/') }

              # /auth/email-login gets NO exemption. The emailed key proves access to
              # the mailbox, not that this browser meant to sign in. The link opens
              # the SPA page, which has the token like every other page.

              # API routes: bypass CSRF ONLY when there is no ambient session cookie to
              # forge against. A CSRF attack rides the victim's session cookie, so the
              # discriminator MUST be the authenticated session — not merely the presence
              # of an Authorization header.
              #   - No authenticated session cookie (Basic Auth API-key clients,
              #     anonymous/programmatic clients, v1 which has no session auth
              #     STRATEGY, unauthenticated secret recipients, and the entire
              #     /api/incoming/* inbound surface): nothing to forge => bypass.
              #     BasicAuthStrategy never marks the session authenticated, so an
              #     API-key client keeping a cookie jar still bypasses.
              #   - Session-cookie-authenticated API request (logged-in SPA user): fall
              #     through and require a valid X-CSRF-Token. The SPA sends it on every
              #     request (axios interceptor), so this does not break the app; it only
              #     rejects a forged cross-site request that presents no token.
              #     An Authorization header does not exempt it: every route chain that
              #     includes `sessionauth` lists it before `basicauth`, so the session
              #     answers and the header is never read; a session-only route ignores
              #     the header entirely. NOTE: the discriminator is the authenticated
              #     session, not the route's auth chain. `Onetime::Session::RackStore` sits in the
              #     universal stack (application/middleware_stack.rb), so EVERY /api/
              #     request carries `rack.session` even on surfaces (v1, basicauth-only
              #     routes) that never consult it to authenticate. A client that holds
              #     an authenticated web-session cookie AND presents `Authorization:
              #     Basic` is therefore required to send the token, even though the
              #     route authenticates on the key alone; it must send the token or use
              #     a cookie jar separate from its browser login. This is intended: a
              #     request carrying a forgeable ambient credential is treated as
              #     forgeable regardless of what else it carries.
              if every.call { |path| path.start_with?('/api/') }
                session = env['rack.session']
                return true unless session && session['authenticated'] == true
                # else: session-authenticated API request -> fall through, require token
              end

              # NOTE: Incoming secrets API is now at /api/incoming/* and covered by the /api/ check above.
              # The frontend page at /incoming uses GET requests which don't require CSRF protection.

              # Webhook endpoints use their own signature-based verification (e.g., Stripe-Signature header)
              # They're called server-to-server, not from browsers, so CSRF doesn't apply
              return true if every.call { |path| path == '/billing/webhook' }

              # OAuth/OIDC IdP endpoints that are reached programmatically by SP
              # clients (not by the resource owner's browser): /token, /userinfo,
              # /revoke, /jwks, /.well-known/*. PKCE + client_secret + exact-match
              # redirect_uri + bearer tokens carry the protocol-level guarantees
              # that CSRF normally provides on a session-cookie POST.
              #
              # /auth/authorize is here for a different reason. It IS browser-driven:
              # the resource owner POSTs the consent form, and a forged POST would
              # issue an authorization code to an attacker's client. The form that
              # rodauth-oauth renders carries Rodauth's own `_csrf` token, not
              # `shrimp`, so this layer would refuse every consent. The token check
              # is Rodauth's route_csrf instead, which config/features/oauth.rb
              # requires on this path for every content type. Do not exempt a second
              # spelling of the path: route_csrf is tied to this exact one.
              #
              # Gated on oauth_enabled?: these exemptions are only safe because the
              # IdP owns these exact paths. When AUTH_OAUTH_ENABLED is off the OAuth
              # routes are not mounted, so the only thing the bypass could do is hand
              # an unrelated future route at one of these paths a silent CSRF
              # exemption. Scoping to oauth_enabled? keeps the exemption tracking the
              # feature that justifies it (#3239 review). The check is cheap —
              # feature_enabled? short-circuits to false unless auth runs in full mode.
              if Onetime.auth_config&.oauth_enabled?
                idp_endpoint = ->(path) do
                  path == '/auth/authorize' ||
                    %w[/auth/token /auth/userinfo /auth/revoke /auth/jwks].include?(path.chomp('/')) ||
                    path.start_with?('/auth/.well-known/')
                end
                return true if every.call(&idp_endpoint)
              end

              false
            },
          },
          warn_when_disabled: true,
        },

        # CSRF Protection (Origin-based): Validates Origin and Referer headers.
        #
        # The allow_if accepts an Origin matching env['onetime.display_domain'],
        # the host DetectHost/DomainStrategy already resolved for this request —
        # without it, custom-domain requests behind a Host-rewriting proxy are
        # rejected with 403. Shared with the auth app's mount via
        # HttpOriginOptions so the two cannot drift.
        'HttpOrigin' => {
          key: :http_origin,
          klass: Rack::Protection::HttpOrigin,
          options: Onetime::Middleware::HttpOriginOptions.options,
          warn_when_disabled: true,
        },

        # NOTE: Rack::Protection::EscapedParams is intentionally EXCLUDED.
        # It escapes all parameters uniformly, which would corrupt sensitive data
        # like passwords and secrets. OTS uses Onetime::Security::InputSanitizers
        # for field-aware sanitization instead.

        # XSS Header: Sets X-XSS-Protection to mitigate reflected XSS in older browsers.
        # Uses the Onetime subclass rather than Rack::Protection::XSSHeader
        # because the latter can only emit `1; mode=...`, which is an XS-Leaks
        # vector in the legacy browsers that still ship the XSS auditor
        # (see xss_header.rb). nosniff is the load-bearing half.
        'XSSHeader' => {
          key: :xss_header,
          klass: Onetime::Middleware::XSSHeader,
          warn_when_disabled: true,
        },

        # Referrer Policy: Emits Referrer-Policy: REFERRER_POLICY on every
        # response that does not already carry one (2026-08-02 audit, M-3.2).
        # Otto responses arrive with the same value already set (see
        # REFERRER_POLICY above), so in practice this covers the Roda auth app.
        'ReferrerPolicy' => {
          key: :referrer_policy,
          klass: Rack::Protection::ReferrerPolicy,
          options: { referrer_policy: REFERRER_POLICY },
          warn_when_disabled: true,
        },

        # Permissions Policy: Emits Permissions-Policy disabling geolocation,
        # microphone and camera as a real response header (2026-08-02 audit,
        # M-3.3). Same policy as the head-base.rue meta tag.
        'PermissionsPolicy' => {
          key: :permissions_policy,
          klass: Onetime::Middleware::PermissionsPolicy,
          warn_when_disabled: true,
        },

        # Frame Options: Prevents clickjacking by restricting iframe embedding.
        'FrameOptions' => {
          key: :frame_options,
          klass: Rack::Protection::FrameOptions,
          warn_when_disabled: true,
        },

        # Path Traversal: Prevents directory traversal attacks in request paths.
        'PathTraversal' => {
          key: :path_traversal,
          klass: Rack::Protection::PathTraversal,
          warn_when_disabled: true,
        },

        # Cookie Tossing: refuses (403) a request that carries the session
        # cookie more than once, so a cookie planted by a sibling or parent
        # host cannot compete with the real one. Onetime::Middleware::
        # CookieTossing binds the gem's check to site.session.key and gives it
        # per-request state (see that file). On by default since v0.26.14.
        # Mounted by MiddlewareStack directly above Onetime::Session::RackStore, not by
        # Security.
        'CookieTossing' => {
          key: :cookie_tossing,
          klass: Onetime::Middleware::CookieTossing,
          warn_when_disabled: true,
        },

        # IP Spoofing: Detects and blocks IP spoofing attempts via header validation.
        'IPSpoofing' => {
          key: :ip_spoofing,
          klass: Rack::Protection::IPSpoofing,
          warn_when_disabled: true,
        },

        # HSTS: Forces HTTPS by setting the Strict-Transport-Security header.
        'StrictTransport' => {
          key: :strict_transport,
          klass: Rack::Protection::StrictTransport,
          warn_when_disabled: true,
        },

        # --------------------------------------------------------------------
        # Entries below are consumed by the :authenticated_web middleware
        # profile (lib/onetime/application/middleware_profile.rb), gated by
        # site.middleware.profiles.authenticated_web.<key> config with
        # defaults ON in every environment.
        # --------------------------------------------------------------------

        # Gzip response compression (not a protection; auth app profile stack).
        'Deflater' => {
          key: :deflater,
          klass: Rack::Deflater,
          warn_when_disabled: false,
        },

        # CSP: Sets a Content-Security-Policy header restricting resource origins.
        'ContentSecurityPolicy' => {
          key: :content_security_policy,
          klass: Rack::Protection::ContentSecurityPolicy,
          warn_when_disabled: false,
        },

        # Session Hijacking: Ties the session to stable client attributes.
        'SessionHijacking' => {
          key: :session_hijacking,
          klass: Rack::Protection::SessionHijacking,
          warn_when_disabled: false,
        },
      }.freeze

      # @return [Hash] the full ordered, frozen component table
      def self.components
        COMPONENTS
      end

      # @param name [String] component display name, e.g. 'HttpOrigin'
      # @return [Hash] the component entry
      # @raise [KeyError] if the name is not registered
      def self.fetch(name)
        COMPONENTS.fetch(name)
      end

      # @param key [Symbol, String] config toggle key, e.g. :frame_options
      # @return [Boolean] whether disabling this toggle warrants a warning
      def self.warn_when_disabled?(key)
        key = key.to_sym
        COMPONENTS.any? { |_name, cfg| cfg[:key] == key && cfg[:warn_when_disabled] }
      end
    end
  end
end
