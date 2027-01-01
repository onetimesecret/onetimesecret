# apps/web/auth/config/features/oauth.rb
#
# frozen_string_literal: true

#
# OAuth2/OIDC Identity Provider feature for OneTimeSecret.
# Turns this OTS instance into an authorization server (IdP). External
# clients can use the standard authorization-code + PKCE flow against
# this instance's /authorize, /token, /jwks, /userinfo endpoints.
#
# This is the inverse of the OmniAuth feature (apps/web/auth/config/features/omniauth.rb).
# OmniAuth makes OTS a *consumer* of external IdPs (SP role).
# This feature makes OTS *act as* an IdP (OP role).
#
# Gem: rodauth-oauth 1.7.x (https://gitlab.com/os85/rodauth-oauth).
#
# Issue: https://github.com/onetimesecret/onetimesecret/issues/3104
#
# Tables (created by migrations 011/012):
#   - oauth_applications  — registered clients
#   - oauth_grants        — auth codes, access tokens, refresh tokens (single row)
#
# Routes (auto-mounted by the rodauth-oauth features below):
#   - POST /token         — :oauth_base via :oauth_authorization_code_grant
#   - GET/POST /authorize — :oauth_authorize_base
#   - GET /jwks           — :oauth_jwt_jwks (pulled in by :oidc)
#   - GET/POST /userinfo  — :oidc
#   - POST /revoke        — :oauth_token_revocation
#
# Discovery routes (NOT auto-mounted; mounted in router.rb in task 4):
#   - GET /.well-known/openid-configuration
#   - GET /.well-known/oauth-authorization-server
#
# OIDC ID tokens always need the RSA key, including for PASETO clients.
#

require 'rodauth/oauth'

module Auth::Config::Features
  module OAuth
    # Every OAuth route that the features enabled below register.
    ENDPOINTS = [:authorize, :token, :userinfo, :revoke, :jwks].freeze

    def self.configure(auth)
      # Rodauth selects a JWT backend when :oidc loads. SSO providers
      # sometimes load this first, but the issuer can run without SSO.
      require 'json/jwt'

      auth.enable :oauth_authorization_code_grant,
        :oauth_pkce,
        :oidc,
        :oauth_token_revocation

      # ─── Tables ─────────────────────────────────────────────────────────
      # Explicit even though these match the gem defaults. Keeps the wiring
      # to migrations 011/012 obvious to future readers.
      auth.oauth_applications_table :oauth_applications
      auth.oauth_grants_table :oauth_grants

      # ─── Mount prefix / issuer ─────────────────────────────────────────
      # The OP is mounted under Auth::Application.uri_prefix (e.g. /auth) via
      # Rack::URLMap, which sets SCRIPT_NAME=/auth and strips it from PATH_INFO.
      # Rodauth matches routes against `remaining_path`, so its `prefix` stays
      # empty. But then `base_url` and `*_path` do not include the mount point,
      # and the gem uses them for more than links:
      #   - the endpoint URLs and the `issuer` in both discovery documents;
      #   - the `request.path == *_path` comparisons that exempt /token and
      #     /userinfo from CSRF;
      #   - the same comparison that checks client_id and redirect_uri at
      #     /authorize before an error can redirect the browser. Without the
      #     mount point that check does not run and nothing reports it.
      # So we add the mount point to the helpers here, and the gem's own code
      # does the rest. See apps/web/auth/docs/rodauth-prefix-mismatch.md.
      #
      # Read uri_prefix in the method bodies, not here: application.rb loads
      # this config before it defines Auth::Application.
      auth.auth_class_eval do
        ENDPOINTS.each do |name|
          define_method(:"#{name}_path") do |opts = {}|
            path = super(opts)
            "#{Auth::Application.uri_prefix}#{path}" if path
          end

          define_method(:"#{name}_url") do |opts = {}|
            path = public_send(:"#{name}_path", opts)
            "#{base_url}#{path}" if path
          end
        end

        # The `iss` of the tokens. OAUTH_ISSUER pins it for static production
        # deployments.
        define_method(:authorization_server_url) do
          ENV.fetch('OAUTH_ISSUER') { "#{base_url}#{Auth::Application.uri_prefix}" }
        end

        # The gem takes the discovery `issuer` from base_url. It must equal the
        # `iss` of the tokens. openid_configuration_body builds on this method.
        define_method(:oauth_server_metadata_body) do |path = nil|
          issuer = authorization_server_url
          issuer = "#{issuer}/#{path}" if path
          super(path).merge(issuer: issuer)
        end
        private :oauth_server_metadata_body
      end

      auth.title_instance_variable :@page_title

      # ─── Lifetimes ──────────────────────────────────────────────────────
      # `oauth_grant_expires_in` is the AUTH CODE TTL, not the access token
      # TTL (easy naming trap — see exploration notes).
      auth.oauth_grant_expires_in 300                        # 5 min  (gem default; explicit for clarity)
      auth.oauth_access_token_expires_in 3600                # 60 min (gem default; explicit for clarity)
      auth.oauth_refresh_token_expires_in 60 * 60 * 24 * 30  # 30 days; tighter than gem's 1-year default

      # ─── Refresh token rotation ────────────────────────────────────────
      # Issue a new refresh token on each use; the old one is invalidated.
      # "rotation" matches the gem default; making it explicit so a future
      # reader sees the security posture without having to look it up.
      auth.oauth_refresh_token_protection_policy 'rotation'

      # ─── Scopes ────────────────────────────────────────────────────────
      # `offline_access` must be present here (the server-level allow-list) or
      # rodauth-oauth strips it from the request before the grant row is
      # written. With :oidc enabled, oidc.rb only issues a refresh_token when
      # `offline_access` survives into the granted scopes, so dropping it here
      # silently breaks refresh tokens for every client (the SP in omniauth.rb
      # requests it). The seeded SP's per-application `scopes` column must list
      # it too — see seed_dev_oauth_client.rb.
      auth.oauth_application_scopes %w[openid profile email offline_access]

      auth.auth_class_eval do
        # With no scope parameter Rodauth offers all the client's scopes.
        # Continuing access must be requested explicitly, even with prompt=consent.
        define_method(:authorize_scopes) do
          scopes || (super() - %w[offline_access])
        end

        # The consent form sends no scope parameter when no box is ticked, and
        # the gem fails on nil with a 500. Answer invalid_scope instead.
        #
        # The gem excludes offline_access from its client scope check. Verify
        # it against the registration on both the form GET and consent POST.
        define_method(:check_valid_scopes?) do |requested = scopes|
          return false unless requested && super(requested)
          return true unless requested.include?('offline_access')

          oauth_application[oauth_applications_scopes_column].split(oauth_scope_separator).include?('offline_access')
        end
        private :check_valid_scopes?
      end

      # ─── PKCE enforcement ──────────────────────────────────────────────
      # :oauth_pkce (enabled above) makes PKCE *available* but not *mandatory*:
      # without this, a client can complete the authorization-code flow with no
      # code_challenge at all. Migration 013's CHECK constraint only rejects a
      # stored code_challenge_method='plain' — it does NOT force PKCE to be
      # present. oauth_require_pkce closes that gap so the "PKCE-only" posture is
      # enforced server-side for every registered client, not just the seeded SP.
      # Every authorization-code flow in this codebase already uses S256 PKCE
      # (omniauth.rb sets `pkce: true`), so this rejects no working client.
      auth.oauth_require_pkce true

      # rodauth-oauth 1.6.6 added `oauth_pkce_allow_plain_method` and defaults
      # it to true for backwards compatibility. Left at the gem default,
      # /authorize accepts
      # code_challenge_method=plain and the grant insert then trips migration
      # 011's CHECK constraint, turning a bad client request into a 500 instead
      # of an `invalid_request` redirect. Setting it explicitly keeps the
      # S256-only posture at the request layer and drops "plain" from
      # code_challenge_methods_supported in discovery metadata.
      auth.oauth_pkce_allow_plain_method false

      # ─── URI schemes ───────────────────────────────────────────────────
      # Production defaults to https-only: an http:// redirect is interceptable,
      # letting an attacker steal the authorization code before PKCE verification,
      # so an operator who flips AUTH_OAUTH_ENABLED=true without reading the env
      # docs must not silently accept http:// redirect URIs. dev/test default to
      # `http https` so localhost callbacks keep working (the seeded SP client
      # registers http://localhost:3000/...). OAUTH_VALID_URI_SCHEMES (a
      # space-separated list) overrides the default in any environment — set it
      # to `http https` to allow http in a non-prod-tagged deployment.
      default_uri_schemes = Onetime.production? ? 'https' : 'http https'
      auth.oauth_valid_uri_schemes ENV.fetch('OAUTH_VALID_URI_SCHEMES', default_uri_schemes).split

      # ─── Token endpoint auth methods ───────────────────────────────────
      # No `client_secret_jwt` or `private_key_jwt` for v1.
      auth.oauth_token_endpoint_auth_methods_supported %w[client_secret_basic client_secret_post]

      # ─── Signed-out visitors to /authorize ─────────────────────────────
      # Rodauth sends them to its own login path, /login, which no page serves.
      # Send them to the SPA's sign-in page, which returns to a safe `redirect`
      # path once the person is signed in.
      #
      # A path that fails the check (too long, for example) is left out:
      # the person signs in, then starts again from the application.
      auth.require_login_redirect do
        next super() unless current_route == :authorize

        return_to = authorize_request_path
        if request.get? && OT::Utils.safe_internal_path?(return_to)
          "/signin?#{Rack::Utils.build_query('redirect' => return_to)}"
        else
          '/signin'
        end
      end

      # ─── Change the account from the consent page ──────────────────────
      # The consent page has a second form with only a `_csrf` token and
      # `use_different_account`. Its action is the authorization request as it
      # arrived. The POST ends the session and sends the browser back to that
      # request, which then sends the signed-out visitor to the sign-in page.
      #
      # It is a POST with a token because a link would let any site sign the
      # person out. The client's own `prompt` stays in the request: a link with
      # `prompt=login` would replace `prompt=consent`, and the gem then drops
      # offline_access.
      #
      # This runs before the gem reads `prompt`, because a POST with
      # `prompt=consent` and no scope answers consent_required.
      auth.auth_class_eval do
        # We rebuild the query so that every value is percent-encoded. The
        # check of the sign-in page's return path refuses a raw `://`, and a
        # client may send redirect_uri that way.
        define_method(:authorize_request_path) do
          "#{authorize_path}?#{Rack::Utils.build_nested_query(request.GET)}"
        end

        define_method(:require_authorizable_account) do
          return super() unless request.post? && request.POST.key?('use_different_account')

          if logged_in?
            # Rodauth's active_sessions hook reads the merged query and form
            # parameters. Switching accounts must end only this browser's session.
            request.params.delete(global_logout_param) if respond_to?(:global_logout_param)
            transaction do
              before_logout
              logout
              after_logout
            end
          end
          redirect authorize_request_path
        end
        private :require_authorizable_account
      end

      # ─── Response types ────────────────────────────────────────────────
      # Enabling :oidc transitively pulls in :oauth_implicit_grant. We want
      # "code" only — no implicit or hybrid flows in v1.
      #
      # The setter below changes what is advertised in discovery metadata.
      # Note: this advertises `response_types_supported: ["code"]` which is
      # narrower than OIDC Discovery 1.0 §3 requires for a Dynamic OP (which
      # must list `code id_token` and `token id_token`). This is intentional
      # — we are the only consumer of our own IdP. Strict third-party clients
      # may refuse this discovery doc; that's by design for v1.
      auth.oauth_response_types_supported %w[code]

      # The setter alone does NOT block implicit/hybrid at /authorize. Request
      # validation routes through `check_valid_response_type?`, whose default
      # chain hardcodes acceptance of "token" (oauth_implicit_grant.rb)
      # and "id_token", "code id_token", "code token", "id_token token",
      # "code id_token token", "none" (oidc.rb). To actually reject
      # those response types, we have to override the predicate itself.
      auth.auth_class_eval do
        define_method(:check_valid_response_type?) do
          oauth_response_types_supported.include?(param_or_nil('response_type'))
        end
      end

      # ─── Response mode ─────────────────────────────────────────────────
      # The gem default is form_post: a page that posts the code to the client
      # from an inline onload handler. The auth app's CSP (default-src 'self')
      # blocks that handler, and a client that asked for nothing expects the
      # `query` redirect, the default for response_type=code (OAuth 2.0 Multiple
      # Response Types 1.0, section 2.1). A client can still request form_post.
      auth.oauth_response_mode 'query'

      # ─── CSRF: /revoke exempt, /authorize required (OTS-specific) ───────
      # The mount-aware `*_path` helpers above let the gem's own per-feature
      # `check_csrf?` exemptions match `request.path`: /token (oauth_base) and
      # /userinfo (oidc) are exempt at the gem level, /authorize keeps CSRF
      # (browser-driven), and /jwks is GET-only.
      #
      # The one exemption the gem does NOT give us is a blanket /revoke: its
      # oauth_token_revocation `check_csrf?` enforces CSRF on form-encoded
      # /revoke (exempting only JSON), which is inverted from RFC 7009 —
      # /revoke is form-encoded and authenticated by client credentials, not
      # CSRF tokens. SP clients call it programmatically, so we exempt it
      # regardless of content type. This is independent of the mount prefix; do
      # NOT drop it.
      #
      # /authorize is the opposite case: the token check here is the only one.
      # The Rack layer exempts the path (lib/onetime/middleware/registry.rb),
      # because the consent form carries Rodauth's `_csrf` and not `shrimp`.
      # Rodauth's json feature skips the check for a JSON request, so we require
      # it for every content type. A bad token answers 403; route_csrf's default
      # is to raise, which the router reports as a 500.
      auth.auth_class_eval do
        define_method(:check_csrf?) do
          return false if request.path == revoke_path
          return true if request.path == authorize_path

          super()
        end
      end

      auth.check_csrf_opts do
        request.path == authorize_path ? { csrf_failure: :empty_403 } : {}
      end

      # ─── ID-token: omit auth_time when sessionless ────────────────────
      # FIX (#3233): rodauth-oauth's id_token_claims (oidc.rb) writes
      # `claims[:auth_time] = get_oidc_account_last_login_at(account_id).to_i`
      # unconditionally. The default `get_oidc_account_last_login_at`
      # (oidc.rb) queries `active_sessions` and returns nil when the
      # account has no active session — and `nil.to_i == 0`. The gem then
      # emits `auth_time: 0` in the ID token, which OIDC Core 1.0 §2 does
      # not permit: `auth_time` is "Time when the End-User authentication
      # occurred"; absent that signal, the claim should be omitted entirely.
      # Emitting 0 (epoch) misrepresents the authentication moment as
      # 1970-01-01T00:00:00Z.
      #
      # We call super and drop `:auth_time` when it serializes to 0,
      # leaving the rest of the gem's claims (sub, aud, iat, exp, iss,
      # nonce, acr, at_hash, c_hash) intact. A non-zero auth_time from
      # an active session passes through unchanged.
      auth.auth_class_eval do
        define_method(:id_token_claims) do |oauth_grant, signing_algorithm|
          claims = super(oauth_grant, signing_algorithm)
          claims.delete(:auth_time) if claims[:auth_time].to_i.zero?
          claims
        end
      end

      # ─── claims request parameter: never take a value from it ─────────
      # FIX (#4735): the OIDC `claims` request parameter (OIDC Core 1.0
      # section 5.5) comes from the browser at /authorize, and the gem
      # stores it on the grant as given (oidc_grant_params, oidc.rb).
      # Its proxy_get_param (oidc.rb) then used a requested `value` in
      # place of get_oidc_param, and dropped a claim whose real value was in
      # a requested `values` list. So the person who signs in could set
      # email_verified: true, remove it, or pick their own name and
      # preferred_username, in both the ID token and /userinfo. In section
      # 5.5.1 `value` and `values` only say which value the client would
      # like; the OP still reports the real one.
      #
      # We pass no per-claim request info to the gem, so every claim value
      # comes from get_oidc_param (hooks/oauth.rb). Asking for a claim by
      # name in the ID token or /userinfo still works.
      auth.auth_class_eval do
        define_method(:proxy_get_param) do |get_param_func, claims, claims_locales, _additional_claims_info|
          super(get_param_func, claims, claims_locales, {})
        end
        private :proxy_get_param
      end

      # ─── Grant types ───────────────────────────────────────────────────
      # No client_credentials, device_code, password, or assertion grants in v1.
      auth.oauth_grant_types_supported %w[authorization_code refresh_token]

      # ─── /userinfo JWT exp enforcement — two layers ────────────────────
      # rodauth-oauth's json-jwt branch (jwt_decode in oauth_jwt_base.rb) is the
      # active path because we require json/jwt before enabling :oidc.
      #
      # History (#3231): upstream's post-decode claim validation used to be
      # an AND-chain of failure conditions, so it only rejected a JWT when
      # EVERY claim check failed simultaneously — a token with a valid
      # iss/aud/iat/jti but a past `exp` slipped through the JWT-level gate.
      #
      # Since 1.6.6 these are PASS conditions joined with `&&` (each claim
      # absent/unchecked or valid; the token is rejected unless all hold), so
      # an expired JWT is rejected at /userinfo before the DB grant lookup.
      #
      # The second layer, the DB-row gate, remains: `valid_oauth_grant_ds`
      # (oauth_base.rb) filters
      # `oauth_grants.expires_in >= CURRENT_TIMESTAMP`, and /token bumps
      # that column to `now + oauth_access_token_expires_in` (3600s) on every
      # exchange. The DB row's expiry is the effective expiry for issued
      # access tokens, and an attacker cannot forge a row.
      #
      # We still do NOT override `jwt_decode` here — claim validation is the
      # gem's responsibility.
      #
      # Regression coverage that pins both layers, in
      # apps/web/auth/spec/integration/oauth/oauth_idp_lifecycle_spec.rb:
      #   - 'rejects /userinfo when the JWT exp claim is in the past
      #     (JWT-level gate)'
      #   - 'rejects /userinfo when the DB grant row is expired (DB-row
      #     gate)'

      # ─── JWT signing keys ──────────────────────────────────────────────
      #
      # RSA keypair for signing OIDC ID tokens and JWT access tokens.
      # The same PEM must be present on every boot — losing it invalidates
      # every live ID token and JWT access token issued under it.
      #
      # Storage strategy: env var carrying the PEM directly. Matches the
      # precedent of AUTH_SECRET (apps/web/auth/config/base.rb:12) and
      # ARGON2_SECRET (lib/onetime/auth_config.rb:63) — both are independent
      # cryptographic material that lives in the environment, not in the
      # YAML defaults (etc/defaults/auth.defaults.yaml comments them as
      # "Category 2: random, NOT derived from SECRET").
      #
      # Generation:
      #   $ bin/generate_oauth_keys     # prints PEM + .env snippet
      # or:
      #   $ openssl genrsa 2048
      #
      # The public key is derived from the private key — no separate env
      # var. JWKS exposes the public modulus + exponent.
      #
      # `gsub('\n', "\n")` reverses the escaping bin/generate_oauth_keys applies
      # (pem.gsub("\n", '\n')) so the key fits on one line in a .env file. A raw
      # multi-line PEM — e.g. a Docker/K8s secret — is unaffected: it contains no
      # literal backslash-n, so both the escaped single-line and the unescaped
      # multi-line forms load.
      private_pem = ENV.fetch('OAUTH_JWT_RSA_PRIVATE_KEY') do
        raise 'OAUTH_JWT_RSA_PRIVATE_KEY must be set when AUTH_OAUTH_ENABLED=true. ' \
              'Generate with: bin/generate_oauth_keys (or `openssl genrsa 2048`).'
      end.gsub('\n', "\n")
      private_key = begin
        OpenSSL::PKey::RSA.new(private_pem)
      rescue OpenSSL::PKey::RSAError => ex
        # A bare OpenSSL "Neither PUB key nor PRIV key" message at boot is
        # opaque to an operator. Name the env var and the fix instead.
        raise "OAUTH_JWT_RSA_PRIVATE_KEY is not a valid RSA private key (#{ex.message}). " \
              'Regenerate with: bin/generate_oauth_keys (or `openssl genrsa 2048`), ' \
              'and ensure the full PEM — including the BEGIN/END lines — is present.'
      end

      # OpenSSL::PKey::RSA.new also parses a PUBLIC-key PEM without error, so an
      # operator who pastes the public half boots clean and only fails later at
      # /token (signing needs the private exponent — RSA#sign raises without it).
      # Fail fast at boot with the same actionable error instead.
      unless private_key.private?
        raise 'OAUTH_JWT_RSA_PRIVATE_KEY contains an RSA public key, not a private key. ' \
              'Provide the full private-key PEM (the block beginning ' \
              '`-----BEGIN [RSA] PRIVATE KEY-----`); regenerate with: ' \
              'bin/generate_oauth_keys (or `openssl genrsa 2048`).'
      end
      auth.oauth_jwt_keys('RS256' => private_key)
      auth.oauth_jwt_public_keys('RS256' => private_key.public_key)
    end
  end
end
