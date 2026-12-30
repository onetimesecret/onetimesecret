# apps/web/auth/config/features/omniauth.rb
#
# frozen_string_literal: true

#
# SSO via external identity providers (OIDC, Entra ID, Google, GitHub, Apple,
# SAML).
#
# Registers OmniAuth strategies at boot. When platform env vars are present,
# strategies use real credentials. When org-level SSO is enabled
# (ORGS_SSO_ENABLED=true) but platform vars are absent, strategies register
# with placeholder credentials — the OmniAuthTenant hook injects real
# tenant-specific credentials at request time.
#
# See: docs/authentication/omniauth-sso.md (full configuration guide)
# See: hooks/omniauth.rb (callback hooks — provider-agnostic)
#

# Provider wiring (strategy, gem, env vars, placeholder/real options) is
# data in Onetime::SsoProvider::Registry — the same registry AuthConfig's
# serializer gating and CSP origins read. The strategy gems themselves are
# required lazily, per definition, in configure_provider.
require_relative '../../../../../lib/onetime/sso_provider/registry'

# Runtime OIDC egress pinning (DNS-rebinding guard). Defines
# Auth::OidcHttpPinning; installed below, first thing in configure.
require_relative '../oidc_http_pinning'

# Public-host resolution shared with the Rodauth base_url override (#4221).
# Defines Auth::PublicHost.
require_relative '../../lib/public_host'

module Auth::Config::Features
  module OmniAuth
    def self.configure(auth)
      # Pin OIDC egress (discovery/JWKS/token) to save-time-validated IPs
      # BEFORE any provider registers: OpenIDConnect.http_config is
      # set-once per process and skips already-configured sub-protocols,
      # so this must be the first http_config caller. See
      # ../oidc_http_pinning.rb for the full rationale.
      Auth::OidcHttpPinning.install!

      auth.enable :omniauth

      # Build redirect_uri / callback_url from the PUBLIC host, not the
      # request authority (#4224). AFTER `enable :omniauth` — that is what
      # pulls the omniauth gem into the process (rodauth-omniauth's
      # omniauth_base feature requires it); nothing else in this file does, so
      # touching ::OmniAuth.config first is a cold-boot NameError. Specs get
      # away with it only because their helpers require omniauth first.
      # OmniAuth.config.full_host is process-global and read per request, so
      # nothing downstream of here depends on the position.
      install_public_host_full_host!

      # Route prefix for OmniAuth endpoints
      # Routes: POST /auth/sso/:provider, GET /auth/sso/:provider/callback
      auth.omniauth_prefix '/sso'

      # Table configuration for identity storage
      auth.omniauth_identities_table :account_identities
      auth.omniauth_identities_account_id_column :account_id
      auth.omniauth_identities_provider_column :provider
      auth.omniauth_identities_uid_column :uid

      # An SSO sign-in that reaches an unverified account verifies it only
      # when the provider sends the account's own address (review finding
      # G04-Q1). The sign-in can reach the account through an identity bound
      # earlier, and the account's address may have been changed or
      # un-verified since. The provider's word for another address, or for
      # none, says nothing about the mailbox the account now names. A verified
      # account never gets here, so its sign-in does not depend on this.
      #
      # Nor when the provider says it did not verify the address, or what it
      # says cannot be read (review finding G26-C1): the same
      # email_verification_hold the JIT and trusted-link paths ask
      # (hooks/omniauth.rb). A provider that does not say either way is not a
      # hold on any of the three.
      #
      # Nor when the account carries such a reason from the sign-in that
      # created it (review finding G26-C5). The account was open from then on,
      # so a passkey, a second factor or another identity on it can be older
      # than any proof of the address, and nothing tells those apart from the
      # owner's own. An operator has to have un-verified it, or changed its
      # address, for it to get here, and an operator verifies it again. It has
      # no verification key, so Resend sends it nothing. A customer lookup that
      # fails raises, and the account stays unverified.
      #
      # `features.include?` is the gem's own condition: without
      # verify_account there is no verify_account method to call.
      auth.omniauth_verify_account? do
        next false unless features.include?(:verify_account)
        next false unless OT::Utils.same_mailbox?(account[login_column], omniauth_email)

        hold          = Auth::Config::Hooks::OmniAuth.email_verification_hold(
          info: omniauth_info,
          extra: omniauth_extra,
          strategy: omniauth_strategy,
        )
        recorded_hold = Auth::Config::Hooks::OmniAuth.recorded_verification_hold(account)
        next true if hold.nil? && recorded_hold.nil?

        Auth::Logging.log_auth_event(
          :omniauth_verify_account_held,
          level: :warn,
          account_id: account_id,
          provider: omniauth_provider,
          verification_hold: hold,
          recorded_hold: recorded_hold,
        )
        false
      end

      # Where the gem sends a sign-in it refuses for an account that is still
      # unverified. Its default is Rodauth's own login route, which shows
      # nothing here.
      auth.omniauth_login_failure_redirect '/signin?auth_error=account_unverified'

      # rodauth-omniauth opens an unverified account it signs in by calling
      # verify_account itself, so after_verify_account (hooks/account.rb)
      # does not run. Two things have to happen here instead.
      #
      # A password and an API key the account had before its address was proven
      # stop working, an email change requested before is cancelled, and the
      # account's other sessions end (DiscardUnprovenCredentials). This is part
      # of the verification: when it fails, the account stays unverified.
      #
      # The customer record is marked verified as well, by 'sso', as it is for
      # an account an SSO sign-in creates (review finding R3-03). That is the
      # provider's word and no proof of the mailbox
      # (Customer::MAILBOX_VERIFIED_BY), so it gives no system role. A record
      # that already reads verified keeps how that was proven: the two stores
      # disagreed, and 'sso' says less than a followed link does.
      #
      # An unverified sign-up is due for removal after a period
      # (Customer::Features::UnverifiedExpiration). That is cancelled first,
      # whatever the record reads, since the account is open from this point
      # on.
      #
      # A failure to write the customer record is logged and the sign-in goes
      # on. The removal job keeps an account whose accounts row is Verified, so
      # the deadline cannot remove this one.
      #
      # The customer record is written before the commit. An operator's
      # un-verify writes the accounts row first and the customer record second,
      # so one that follows this verification waits for the commit and has the
      # last word in both. After the commit, this could mark a customer whose
      # account was un-verified in between. Should the commit itself fail, the
      # next sign-in through the provider verifies the account again.
      # rubocop:disable-next Lint/NestedMethodDefinition -- Rodauth's auth_class_eval pattern
      auth.auth_class_eval do
        def omniauth_verify_account
          customer = Auth::Config::Hooks::Account.resolve_customer(account)
          transaction do
            super
            Auth::Operations::DiscardUnprovenCredentials.call(
              db: db, account: account, customer: customer, except_session_id: session.id&.public_id,
            )
            Onetime::ErrorHandler.safe_execute('verify_sso_customer', external_id: account[:external_id]) do
              next unless customer

              customer.clear_unverified_expiration!
              Auth::Operations::SetCustomerVerification.record_sso_verification(customer, account[:email])
            end
          end
        end
      end

      # Auto-create accounts for new SSO users
      #
      # NOTE: omniauth_create_account? true allows any IdP user to create accounts. If the
      # IdP has many users, consider adding domain validation in account_from_omniauth hook.
      #
      auth.omniauth_create_account? true

      # Register every provider in the registry — platform creds when
      # available, placeholder routes for tenant SSO when orgs_sso_enabled.
      # Adding a provider is a Gemfile line plus a registry entry; see
      # docs/authentication/adding-sso-providers.md.
      Onetime::SsoProvider::Registry::DEFINITIONS.each do |defn|
        configure_provider(auth, defn)
      end

      # Not a registry entry: the local IdP is the development-only provider
      # backed by this app's own OAuth2 IdP (see seed_dev_oauth_client), gated
      # on oauth_enabled? and OAUTH_SP_DEV_CLIENT_SECRET. It has neither
      # platform credentials nor a tenant-SSO placeholder to describe, so it
      # stays a bespoke registration rather than a Registry::Definition.
      configure_local_idp_provider(auth)

      # Issuer-scoped identity lookup (#3840 Phase 0 / #3838 item 5).
      configure_issuer_scoped_identities(auth)
    end

    # ========================================================================
    # Issuer-scoped SSO identities — cross-tenant takeover fix (#3838 item 5)
    # ========================================================================
    #
    # account_identities is keyed on (provider, issuer, uid). `provider` is the
    # strategy NAME ('oidc', 'entra'), identical across every tenant using that
    # strategy, so (provider, uid) alone let a second IdP asserting the same
    # `sub` match the FIRST tenant's row → account takeover. Adding `issuer`
    # makes colliding identities distinct rows.
    #
    # APPROACH A — platform grace + lazy upgrade. Pre-existing rows have the
    # sentinel issuer '' (migration 008 backfills unconditionally; the real
    # issuer is unreconstructable per #3838). The read path resolves it:
    #   1. Exact lookup (provider, resolved_issuer, uid).
    #   2. PLATFORM path only, and never for a SAML strategy: fall back to the
    #      legacy (provider, '', uid) row and lazily upgrade its issuer to
    #      resolved_issuer (self-heal). No SAML identity was ever written
    #      under the sentinel, so for SAML the grace could only claim another
    #      protocol's row — see lookup_identity.
    #   3. TENANT path: issuer-exact ONLY — NEVER the '' fallback. The legacy
    #      fallback on the tenant path IS the item-5 takeover.
    #
    # ISSUERLESS PROVIDERS (GitHub, Google) — the gap Approach A cannot close.
    # Issuer-scoping isolates tenants because each OIDC/Entra tenant resolves a
    # DISTINCT issuer. OAuth2 providers with no issuer concept resolve to the ''
    # sentinel on EVERY surface (resolve_issuer #4), so a TENANT callback's step-1
    # EXACT lookup (provider, '', uid) — which carries no platform_path gate —
    # matches a PLATFORM- or OTHER-TENANT-created (provider, '', uid) row, exactly
    # the (provider, uid) cross-surface bind the re-key was meant to end. (A tenant
    # admin cannot forge a GitHub/Google uid — the provider attests it — so this is
    # not the item-5 uid-forgery takeover; but it still lets a tenant callback
    # AUTHENTICATE, and additively org-join, an account first linked on another
    # surface, breaking the surface-isolation invariant item 3 and the tenant
    # refusals in hooks/omniauth.rb enforce.) There is no per-tenant issuer to scope
    # on, so we FAIL CLOSED: refuse_issuerless_on_tenant? rejects issuerless
    # providers on the tenant surface BEFORE any lookup (wired into
    # retrieve_omniauth_identity). OIDC/Entra carry a real, tenant-distinct issuer
    # and are unaffected; issuerless SSO stays available on the PLATFORM surface.
    #
    # The pure decision functions below are driven verbatim by the auth-class
    # helpers wired in configure_issuer_scoped_identities, and unit/integration
    # tested directly.

    # Sentinel issuer for identities with no known IdP issuer. ALWAYS '' — never
    # nil (a NULL vs '' split breaks the (provider, issuer, uid) unique index).
    ISSUER_SENTINEL = ''

    # Longest identity key that a NEW identity may have, in bytes. The provider
    # chooses the uid and a tenant chooses its issuer, and the columns have no
    # limit of their own, so without one a single sign-in could store
    # megabytes in the auth database.
    #
    # The specifications ask for less: an OIDC `sub` has at most 255
    # characters, a persistent SAML NameID 256 and a SAML EntityID 1024 (a
    # tenant's is stored with its domain id in front, Saml.tenant_issuer).
    # Together the two stay below the largest entry that a PostgreSQL btree
    # index accepts (2704 bytes), which the unique index on (provider, issuer,
    # uid) needs.
    IDENTITY_UID_MAX_BYTES    = 1024
    IDENTITY_ISSUER_MAX_BYTES = 1280

    # Longest part of a uid copied into a log line.
    LOGGED_UID_MAX = 255

    # @param uid [Object] the uid as the provider sent it
    # @param issuer [String, nil] resolved issuer
    # @return [Boolean] true when a new identity with this key is refused
    def self.identity_key_too_long?(uid:, issuer:)
      uid.to_s.bytesize > IDENTITY_UID_MAX_BYTES ||
        issuer.to_s.bytesize > IDENTITY_ISSUER_MAX_BYTES
    end

    # @param uid [Object] the uid as the provider sent it
    # @return [String, nil]
    def self.loggable_uid(uid)
      uid&.to_s&.slice(0, LOGGED_UID_MAX)
    end

    # Teach OmniAuth to build absolute URLs from the request's PUBLIC host.
    #
    # `OmniAuth::Strategy#full_host` normally derives from `request.url` —
    # Rack's authority — and `callback_url` is `full_host + callback_path`
    # (omniauth-entra-id defines it exactly that way; every OAuth2-family
    # strategy inherits the same shape, and the OIDC strategies read an
    # explicit `client_options.redirect_uri` built from it in
    # hooks/omniauth_tenant.rb).
    #
    # Behind a Host-rewriting proxy the authority is the origin target, so
    # every one of those URLs names the wrong host: the tenant's IdP is handed
    # `redirect_uri=https://<origin target>/auth/sso/<provider>/callback`,
    # which it rejects as unregistered — or, worse, honors, landing the
    # visitor on a host that is not the one they authenticated from. Fixing
    # tenant credential RESOLUTION (#4224) without this just moves the failure
    # one hop later.
    #
    # The scoping rules — which hosts count as "resolved for this request",
    # why the canonical set is excluded, why this is NOT gated on
    # `domain_strategy == :custom` — live with the resolver in
    # Auth::PublicHost. This reads the SAME three-tier chain Rodauth's
    # `base_url` override reads (Auth::PublicHost.allowlisted_base_url:
    # verified tenant host → the request's own canonical host → configured
    # site.host), so a redirect_uri and an email link can never disagree
    # about the host.
    #
    # ## Never the raw authority (#4517)
    #
    # Until #4517 only the tenant tier lived here and every other request fell
    # to Rack's `base_url`, i.e. the `Host:` header verbatim. StripForwardedHost
    # (#4319) removes X-Forwarded-Host at the stack edge, so Rack no longer
    # had a forwarded value to prefer and a proxy that sends a doubled
    # `Host: a, a` (a `proxy_set_header Host` layered on a header the client
    # already sent) produced `redirect_uri=https://a, a/auth/sso/...` for
    # platform SSO on the canonical host. The canonical tiers make the
    # authority irrelevant to the HOST: DomainStrategy pins `display_domain`
    # to the canonical host on exactly those requests, and that is what the
    # URL builds on (an explicit configured canonical port also wins over the
    # request port — see Auth::PublicHost.origin_for). If no verified tenant or
    # canonical tier resolves, refuse with the same typed configuration failure
    # as Rodauth; an unconfigured site.host cannot authorize Rack's raw host.
    #
    # @param env [Hash] Rack environment
    # @return [String] scheme://host[:port] for this request
    def self.full_host_for(env)
      Auth::PublicHost.required_base_url!(env)
    end

    # The public host when it is one the middleware tier actually resolved for
    # this request rather than the canonical host DomainStrategy falls back
    # to. Same sources, same order, as the tenant hook keys credential
    # resolution on — see Auth::Config::Hooks::OmniAuthTenant.public_host, and
    # keep the two in step: a redirect_uri built from a different host than
    # the one whose credentials were injected is a broken flow either way.
    #
    # `display_domain` first, then DetectHost's result — because a canonical
    # display domain is not evidence about this request. DomainStrategy pins
    # it there whenever the domains feature is off, which is the whole test
    # topology and any deployment running `domains.enabled: false` behind a
    # Host-rewriting proxy; DetectHost still ran and still holds the browser's
    # host, gated on proxy trust.
    #
    # nil means "not a tenant request": the tenant hook then leaves the
    # platform credentials in place, and .full_host_for builds the URL on the
    # canonical tiers instead (never on the raw authority — see there).
    #
    # @param env [Hash] Rack environment
    # @return [String, nil] public tenant host, or nil
    def self.public_host_for(env)
      Auth::PublicHost.resolve(env)
    end

    # Installs .full_host_for as OmniAuth's global full_host resolver.
    #
    # OmniAuth.config.full_host accepts a String or a Proc; the Proc form is
    # called per request with the Rack env, so a process-global assignment
    # still resolves per request. Idempotent — configure runs once per Rodauth
    # configuration and the assignment is the same lambda each time.
    def self.install_public_host_full_host!
      ::OmniAuth.config.full_host = ->(env) { full_host_for(env) }
    end

    # Raised by .resolve_issuer when a SAML strategy yields no issuer. Never
    # escapes a callback in practice — retrieve_omniauth_identity rescues it
    # into an audited refusal — but it is an exception rather than a return
    # value so that NO caller (the insert/update hashes included) can ever
    # receive '' for a SAML identity and write or match a sentinel row.
    class SamlIssuerUnresolved < StandardError; end

    # Resolve the issuer for the current callback.
    #
    # SAML is decided FIRST and ALONE (#4450): when saml_strategy is true the
    # answer is saml_issuer or a raise — none of the numbered sources below is
    # consulted. See the SAML INVARIANT block under
    # configure_issuer_scoped_identities for why each one is unsafe for SAML.
    #
    # Precedence (every non-SAML strategy):
    #   1. strategy option :issuer — OIDC discovery populates and validates this.
    #   2. token issuer (`iss`) from the auth hash's extra.raw_info — id-token
    #      providers (Entra ID) expose the validated `iss` claim here. OIDC never
    #      reaches this branch (its issuer resolves at #1); its raw_info is the
    #      UserInfo response, which per OIDC core §5.3.2 may omit `iss`.
    #   3. ENV['OIDC_ISSUER'] for the OIDC route.
    #   4. '' sentinel (OAuth2 providers with no issuer concept: GitHub/Google).
    #
    # Entra matters here: its strategy exposes :tenant_id, not :issuer, so #1
    # misses and without #2 every Entra tenant would collapse to '' —
    # reintroducing the item-5 collision for `ignore_tid: true` configs (where
    # the Entra uid degrades from `tid+oid` to `oid` alone). Scoping on the
    # validated `iss` makes the security property explicit rather than an
    # implicit consequence of the gem's uid composition.
    #
    # @param strategy_options [Hash, nil] omniauth_strategy&.options
    # @param provider [String, Symbol] omniauth_provider (route name)
    # @param oidc_route_name [String] configured OIDC route name (OIDC_ROUTE_NAME)
    # @param env_oidc_issuer [String, nil] ENV['OIDC_ISSUER']
    # @param token_issuer [String, nil] validated `iss` claim from extra.raw_info
    # @param saml_strategy [Boolean] the active strategy is an
    #   OmniAuth::Strategies::SAML (decided by CLASS — route names are
    #   operator-configurable and prove nothing)
    # @param saml_issuer [String, nil] extra['idp_entity_id'] from
    #   RequestBoundSAML: the configured IdP EntityID, proven byte-equal to the
    #   validated response's single Issuer
    # @param saml_scope_domain_id [String, nil] the validated tenant domain id
    #   for a TENANT SAML callback (nil on the platform surface). A tenant SAML
    #   identity is keyed on the EntityID scoped to this domain — see
    #   Onetime::SsoProvider::Saml.tenant_issuer for why a bare EntityID is a
    #   cross-tenant takeover — so the same NameID at the "same" EntityID is a
    #   different identity on every domain, and never a platform one.
    # @param saml_scope_generation [Integer, nil] that domain's
    #   ownership_generation: a transfer ends the matches of the former
    #   organization's identities.
    # @return [String] resolved issuer or the '' sentinel (never '' for SAML)
    # @raise [SamlIssuerUnresolved] SAML strategy with a blank saml_issuer
    def self.resolve_issuer(strategy_options:, provider:, oidc_route_name:, env_oidc_issuer:,
                            token_issuer: nil, saml_strategy: false, saml_issuer: nil,
                            saml_scope_domain_id: nil, saml_scope_generation: nil)
      if saml_strategy
        # Blank-tested with strip, RETURNED unstripped: the value is one half
        # of the identity key and must stay byte-identical to what the
        # strategy compared (and to what the tenant backfill writes).
        raise SamlIssuerUnresolved, 'SAML strategy yielded no IdP EntityID' if saml_issuer.to_s.strip.empty?

        return saml_issuer.to_s if saml_scope_domain_id.to_s.strip.empty?

        return Onetime::SsoProvider::Saml.tenant_issuer(
          saml_scope_domain_id.to_s, saml_issuer.to_s, generation: saml_scope_generation
        )
      end

      option_issuer = strategy_options && strategy_options[:issuer]
      return option_issuer.to_s if option_issuer && !option_issuer.to_s.empty?

      return token_issuer.to_s if token_issuer && !token_issuer.to_s.empty?

      is_oidc = (strategy_options && strategy_options[:discovery] == true) ||
                provider.to_s == oidc_route_name.to_s
      return env_oidc_issuer.to_s if is_oidc && env_oidc_issuer && !env_oidc_issuer.to_s.empty?

      ISSUER_SENTINEL
    end

    # Platform path == no validated tenant domain for this callback. The tenant
    # hook (hooks/omniauth_tenant.rb) stamps the domain id in
    # before_omniauth_callback_route, which the gem runs BEFORE
    # retrieve_omniauth_identity. The session copy is consumed during the
    # callback, so pass omniauth_identity_scope_domain_id, which is not.
    #
    # @param validated_domain_id [Object] omniauth_identity_scope_domain_id
    # @return [Boolean] true when this is a platform (non-tenant) callback
    def self.platform_path?(validated_domain_id)
      validated_domain_id.nil? || validated_domain_id.to_s.empty?
    end

    # SECURITY-CRITICAL (#3840 follow-up / PR #3900 P1 "Issuerless identities
    # cross tenant boundaries"): must a callback be refused because it is an
    # issuerless provider (resolved issuer == '' sentinel) arriving on the TENANT
    # surface? Such a callback's exact (provider, '', uid) lookup would otherwise
    # match a platform- or other-tenant-created row (see the ISSUERLESS PROVIDERS
    # note above). Refusing here fails closed: no cross-surface match AND no JIT
    # '' row that could later collide on the platform side. Platform issuerless
    # callbacks (platform_path true) and tenant OIDC/Entra callbacks (non-''
    # issuer) are NOT refused.
    #
    # @param platform_path [Boolean] omniauth_platform_path?
    # @param resolved_issuer [String] resolve_issuer output for this callback
    # @return [Boolean] true when the callback must be refused
    def self.refuse_issuerless_on_tenant?(platform_path:, resolved_issuer:)
      !platform_path && resolved_issuer.to_s == ISSUER_SENTINEL
    end

    # Whether an identity with this provider and issuer also signs in on the
    # main site: the install has its own credentials for the provider on the same
    # route, and accepts the same issuer. An OIDC or Entra identity is stored
    # without the domain it was connected on, so one row then serves both.
    # SAML is not asked: a tenant SAML issuer names its domain.
    #
    # @param provider [String, Symbol] the route name stored with the identity
    # @param issuer [String] resolve_issuer output for the callback
    # @return [Boolean]
    def self.platform_accepts_issuer?(provider:, issuer:)
      Onetime::SsoProvider::Registry::DEFINITIONS.any? do |defn|
        next false unless [:oidc, :entra].include?(defn[:key])
        next false unless ENV.fetch(defn[:route_var], defn[:route_default]).to_s == provider.to_s
        next false if missing_env_vars(defn[:required_vars]).any?
        next ENV.fetch('OIDC_ISSUER') == issuer.to_s if defn[:key] == :oidc

        # 'common' and 'organizations' accept every directory.
        directory = ENV.fetch('ENTRA_TENANT_ID')
        !Onetime::SsoProvider::Entra.tenant_id?(directory) || issuer.to_s.downcase.include?(directory.downcase)
      end
    end

    # Issuer-scoped identity lookup (Approach A). Returns the identity row hash
    # or nil. SECURITY-CRITICAL: the legacy '' fallback + lazy upgrade is gated
    # on platform_path — it must NEVER run on a tenant callback — and on the
    # strategy NOT being SAML — it must never run for a SAML callback on ANY
    # surface.
    #
    # @param ds [Sequel::Dataset] omniauth_identities dataset
    # @param saml_strategy [Boolean] the active strategy is an
    #   OmniAuth::Strategies::SAML (omniauth_saml_strategy?)
    # @return [Hash, nil]
    def self.lookup_identity(ds:, id_col:, provider_col:, uid_col:, issuer_col:,
                             provider:, uid:, resolved_issuer:, platform_path:,
                             saml_strategy: false)
      provider_s = provider.to_s

      # 1. Exact lookup — (provider, resolved_issuer, uid).
      exact = ds.first(provider_col => provider_s, issuer_col => resolved_issuer, uid_col => uid)
      return exact if exact

      # 2. Platform-path legacy grace + lazy upgrade ONLY. Never on tenant path.
      #    When resolved_issuer is the sentinel, the exact query above already
      #    covered the legacy '' row — there is nothing to upgrade TO, so bail
      #    (also avoids a pointless '' -> '' write).
      return nil unless platform_path
      return nil if resolved_issuer == ISSUER_SENTINEL

      # SECURITY-CRITICAL (#4450): never for SAML. No SAML identity was ever
      # stored under the '' sentinel — resolve_issuer RAISES rather than
      # return it for a SAML strategy, and tenant SAML postdates migration
      # 008 — so a (route, '', uid) row under the SAML route can only be
      # another protocol's: the OIDC / GitHub / Google `sub`s that route name
      # served before an operator pointed SAML_ROUTE_NAME at it. A NameID is a
      # different namespace from a `sub`; gracing the row would let the IdP's
      # NameID that happens to equal an old `sub` sign in as, and permanently
      # rebind, someone else's account. The backfill CLI refuses SAML domains
      # for exactly this reason (lib/onetime/cli/sso/backfill_issuer_command.rb);
      # the live lookup refuses the same way. A switch to SAML needs an
      # explicit per-account mapping, never a lazy one.
      return nil if saml_strategy

      legacy = ds.first(provider_col => provider_s, issuer_col => ISSUER_SENTINEL, uid_col => uid)
      return nil unless legacy

      # Lazy self-heal: bind the legacy row to the now-known issuer so future
      # callbacks match exactly (and the '' row can never be re-graced).
      ds.where(id_col => legacy[id_col]).update(issuer_col => resolved_issuer)
      legacy[issuer_col] = resolved_issuer
      legacy
    end

    # Wire the issuer-scoped lookup, resolver, and insert/update hashes onto the
    # Rodauth auth class. The auth-class helpers are thin adapters over the pure
    # module functions above.
    def self.configure_issuer_scoped_identities(auth)
      # rubocop:disable Lint/NestedMethodDefinition -- Rodauth's auth_class_eval pattern
      auth.auth_class_eval do
        # Resolver: strategy option > token `iss` (Entra) > ENV OIDC_ISSUER > ''.
        # SAML bypasses that chain entirely — see the SAML INVARIANT below.
        def resolved_issuer
          saml = omniauth_saml_strategy?

          Auth::Config::Features::OmniAuth.resolve_issuer(
            strategy_options: omniauth_strategy&.options,
            provider: omniauth_provider,
            oidc_route_name: ENV.fetch('OIDC_ROUTE_NAME', 'oidc'),
            env_oidc_issuer: ENV.fetch('OIDC_ISSUER', nil),
            # Not even READ for SAML: every raw_info key is an attribute name
            # the IdP chooses, so an attribute called `iss` must never be
            # looked at as a token issuer.
            token_issuer: saml ? nil : omniauth_token_issuer,
            saml_strategy: saml,
            saml_issuer: saml ? omniauth_saml_issuer : nil,
            saml_scope_domain_id: saml ? omniauth_identity_scope_domain_id : nil,
            saml_scope_generation: saml ? omniauth_identity_scope_generation : nil,
          )
        end

        # ====================================================================
        # SAML INVARIANT (#4450) — RE-VERIFY on any ruby-saml / omniauth-saml
        # bump (ruby-saml is pinned exactly in the Gemfile for this reason).
        # ====================================================================
        #
        # A SAML identity is keyed ('<route>', <issuer>, <NameID or
        # uid_attribute>), where <issuer> is the IdP EntityID on the PLATFORM
        # surface and Onetime::SsoProvider::Saml.tenant_issuer(domain_id,
        # EntityID) — "<domain_id>|<EntityID>", with the domain's ownership
        # generation after the id once it has changed organization — on a
        # TENANT surface. The
        # EntityID comes from exactly one place: extra['idp_entity_id'] as
        # built by OmniAuth::Strategies::RequestBoundSAML#extra
        # (lib/onetime/sso_provider/request_bound_saml.rb) — the CONFIGURED
        # EntityID, which that strategy only hands over after proving it
        # byte-equal to the single Issuer of a response ruby-saml validated.
        #
        # WHY THE TENANT KEY CARRIES THE DOMAIN. "Configured" means configured
        # BY THE TENANT ADMIN, alongside their own signing certificate: a SAML
        # EntityID is an unauthenticated name, unlike an OIDC issuer that
        # discovery ties to a TLS origin. Tenant B can configure tenant A's
        # EntityID (or the platform's) with B's certificate and have B's IdP
        # sign a response naming it and any NameID — every strategy gate
        # passes, and on a bare-EntityID key that response resolves A's row.
        # Scoping the tenant key to the domain that pinned the certificate
        # closes it in both directions (a tenant row never matches a platform
        # row either). The scope is read through
        # omniauth_identity_scope_domain_id, NOT the consumable session key:
        # after_omniauth_create_account consumes that key BEFORE rodauth-
        # omniauth builds the identity insert hash (feature.rb
        # _handle_omniauth_callback: omniauth_create_account, then
        # create_omniauth_identity), so a reader that saw nil there would key
        # a JIT tenant identity like a platform one.
        #
        # Why none of the ordinary sources is safe for SAML:
        #   1. options[:issuer] — in ruby-saml 1.18.1 `issuer` is a deprecated
        #      alias for OUR OWN SP EntityID (settings.rb:121-122). Keying on
        #      it collapses every IdP into one issuer namespace. The registry
        #      definition never sets it (registry_spec), and this branch never
        #      reads it — a tenant record or future option source that did set
        #      it still cannot move the key.
        #   2. raw_info['iss'] — raw_info is the IdP's attribute statement;
        #      `iss` would be an attacker-nameable attribute.
        #   3. ENV OIDC_ISSUER — another protocol's issuer; reachable when an
        #      operator names the SAML route the same as OIDC_ROUTE_NAME.
        #   4. '' sentinel — accepted on the platform surface, where it also
        #      enables the legacy-row grace + lazy upgrade in lookup_identity
        #      (from which a SAML strategy is barred separately, by class: no
        #      SAML row ever held the sentinel, so the grace could only hand
        #      a NameID another protocol's legacy row).
        #
        # Gem internals this relies on (verified: omniauth-saml 2.2.5 saml.rb,
        # ruby-saml 1.18.1 response.rb / settings.rb):
        #   - saml.rb:168-182 handle_response sets soft = false, so is_valid?
        #     RAISES on the first failed check and the auth hash is built only
        #     for a validated document.
        #   - saml.rb:132 `extra` is an overridable instance method; the
        #     subclass replaces it wholesale (no response_object, plain-Hash
        #     raw_info, string keys).
        #   - response.rb:305-327 `issuers` returns the uniq'd Response +
        #     Assertion Issuer strings and raises when either is missing or
        #     repeated; response.rb:746 validate_issuer is SKIPPED when
        #     settings.idp_entity_id is nil, which is why the subclass refuses
        #     a blank one before the gem runs.
        #   - settings.rb:121-122 the `issuer` alias described in (1).
        #   - omniauth auth_hash: `extra` is wrapped in a Hashie::Mash, so the
        #     string key read below also answers for a symbol-keyed source.
        #
        # SAML is identified by STRATEGY CLASS, and by the GEM's base class
        # rather than our subclass: a plain OmniAuth::Strategies::SAML that
        # somehow got registered has no extra['idp_entity_id'], resolves
        # blank, and is refused — fail closed, not "treated as OAuth2".
        # `defined?` because omniauth-saml is only required when a SAML
        # provider registers (lazy gem_require in configure_provider).
        def omniauth_saml_strategy?
          return false unless defined?(::OmniAuth::Strategies::SAML)

          omniauth_strategy.is_a?(::OmniAuth::Strategies::SAML)
        end

        # The validated tenant domain id for identity SCOPING, readable for the
        # whole callback. The session copy is authoritative while it exists;
        # @omniauth_identity_scope_domain_id is the copy the tenant hook
        # (hooks/omniauth_tenant.rb before_omniauth_callback_route) stamps for
        # this purpose and nothing consumes, so the insert/update hashes built
        # AFTER after_omniauth_create_account still see it. nil on the
        # platform surface — and on a platform-fallback tenant flow, which
        # runs the PLATFORM IdP and is keyed like one.
        #
        # @return [String, nil]
        def omniauth_identity_scope_domain_id
          scope = session[:validated_omniauth_domain_id]
          scope = @omniauth_identity_scope_domain_id if scope.to_s.empty?
          scope.to_s.empty? ? nil : scope.to_s
        end

        # The ownership generation of that domain, stamped by the tenant hook
        # with the scope above, after it checked that the domain did not change
        # organization during the callback.
        #
        # @return [Integer, nil]
        def omniauth_identity_scope_generation
          @omniauth_identity_scope_generation
        end

        # extra['idp_entity_id'] — see the SAML INVARIANT above. Anything that
        # is not a String (a Hash/Array smuggled through a future `extra`
        # change) reads as absent.
        def omniauth_saml_issuer
          extra = omniauth_extra
          return nil unless extra.respond_to?(:[])

          value = extra['idp_entity_id'] || extra[:idp_entity_id]
          value.is_a?(String) ? value : nil
        end

        # The validated `iss` claim from the auth hash's extra.raw_info, if the
        # strategy exposes one (Entra ID's raw_info is the decoded id_token). Nil
        # for OIDC (raw_info is the UserInfo response) and OAuth2 (no id_token).
        # Read defensively — extra/raw_info may be a plain Hash or an AuthHash.
        def omniauth_token_issuer
          extra = omniauth_extra
          return nil unless extra

          raw = extra['raw_info'] || extra[:raw_info]
          return nil unless raw

          raw['iss'] || raw[:iss]
        end

        # Platform (non-tenant) callback gate, for the whole callback.
        #
        # The gem looks the identity up more than once. omniauth_identity
        # (rodauth-omniauth-0.6.2 features/omniauth.rb) memoizes a row and not
        # a miss, so a callback that creates an account runs
        # retrieve_omniauth_identity again after after_omniauth_create_account.
        # That hook consumes session[:validated_omniauth_domain_id], so the
        # session key alone reads as "platform" at the second lookup. Read the
        # copy that nothing consumes (omniauth_identity_scope_domain_id).
        #
        # VERSION-PINNED INVARIANT: before_omniauth_callback_route, where the
        # tenant hook (hooks/omniauth_tenant.rb) stamps the domain id, runs
        # before the first retrieve_omniauth_identity. It holds in
        # rodauth-omniauth >= 0.6.2; RE-VERIFY it whenever the gem is upgraded
        # — if a later version reorders the callback, tenant callbacks could
        # reach the '' legacy fallback and re-open the item-5 takeover.
        def omniauth_platform_path?
          Auth::Config::Features::OmniAuth.platform_path?(omniauth_identity_scope_domain_id)
        end
      end
      # rubocop:enable Lint/NestedMethodDefinition

      # SECURITY-CRITICAL override: issuer-aware identity lookup.
      #
      # `retrieve_omniauth_identity` is declared via auth_private_methods, so this
      # DSL block becomes the body of `_retrieve_omniauth_identity(provider, uid)`
      # — Rodauth invokes it with the two positional args (omniauth_provider,
      # omniauth_uid). The block MUST accept them or every callback 500s with
      # ArgumentError (wrong number of arguments).
      auth.retrieve_omniauth_identity do |provider, uid|
        platform_path = omniauth_platform_path?

        # SECURITY-CRITICAL (#4450): a SAML callback with no resolvable issuer
        # is refused on BOTH surfaces, before any lookup and therefore before
        # any create. It cannot be left to refuse_issuerless_on_tenant? below
        # — that gate is tenant-only by design (platform GitHub/Google are
        # legitimately issuerless), and on the platform surface a '' issuer is
        # not merely accepted but matches legacy rows. RequestBoundSAML
        # already refuses a blank EntityID at both phases, so reaching this
        # means that gate was bypassed or the gem changed under us: log it as
        # an error. Scalars only — never the auth hash.
        begin
          issuer = resolved_issuer
        rescue Auth::Config::Features::OmniAuth::SamlIssuerUnresolved
          Auth::Logging.log_auth_event(
            :omniauth_saml_issuer_unresolved_refused,
            level: :error,
            provider: provider.to_s,
            surface: platform_path ? 'platform' : 'tenant',
            strategy_class: omniauth_strategy.class.name,
          )
          redirect '/signin?auth_error=sso_failed'
        end

        # SECURITY-CRITICAL: refuse issuerless providers (GitHub/Google) on the
        # tenant surface BEFORE any identity match. Their '' issuer is shared
        # across surfaces, so the exact (provider, '', uid) lookup below would
        # otherwise resolve a platform- or other-tenant-created row and log this
        # callback into it (and the additive org-join would pull that account
        # into this tenant's org). Halting here — before lookup_identity, so no
        # match — also blocks the create path (a tenant JIT-created '' row that
        # could later collide on the platform side). See
        # refuse_issuerless_on_tenant? and the ISSUERLESS PROVIDERS note above.
        # `redirect` throws :halt, caught by Roda in _handle_omniauth_callback
        # (the same mechanism the hooks/omniauth.rb refusals use).
        if Auth::Config::Features::OmniAuth.refuse_issuerless_on_tenant?(
          platform_path: platform_path, resolved_issuer: issuer,
        )
          Auth::Logging.log_auth_event(
            :omniauth_tenant_issuerless_refused,
            level: :warn,
            provider: provider,
          )
          redirect '/signin?auth_error=sso_not_configured'
        end

        identity = Auth::Config::Features::OmniAuth.lookup_identity(
          ds: omniauth_identities_ds,
          id_col: omniauth_identities_id_column,
          provider_col: omniauth_identities_provider_column,
          uid_col: omniauth_identities_uid_column,
          issuer_col: :issuer,
          provider: provider,
          uid: uid,
          resolved_issuer: issuer,
          platform_path: platform_path,
          saml_strategy: omniauth_saml_strategy?,
        )

        # Everything that stores this key for a callback without an identity
        # comes after this lookup: a new account, a trusted-email link and the
        # two pending links in the datastore. An identity that is already
        # stored keeps signing in, whatever its length. Connect does not look
        # up here and has the same check (hooks/omniauth_connect.rb).
        if identity.nil? &&
           Auth::Config::Features::OmniAuth.identity_key_too_long?(uid: uid, issuer: issuer)
          Auth::Logging.log_auth_event(
            :omniauth_identity_key_too_long_refused,
            level: :warn,
            provider: provider,
            surface: platform_path ? 'platform' : 'tenant',
            uid_bytes: uid.to_s.bytesize,
            issuer_bytes: issuer.to_s.bytesize,
          )
          record_tenant_sso_failure('account', 'sso_failed') if respond_to?(:record_tenant_sso_failure)
          redirect '/signin?auth_error=sso_failed'
        end

        identity
      end

      # Persist the resolved issuer when a NEW identity row is created.
      auth.omniauth_identity_insert_hash do
        {
          omniauth_identities_account_id_column => account_id,
          omniauth_identities_provider_column => omniauth_provider.to_s,
          omniauth_identities_uid_column => omniauth_uid,
          issuer: resolved_issuer,
        }
      end

      # On re-login, keep the row's issuer in sync with the resolved value
      # (self-heals any row still carrying the '' sentinel on the platform path).
      auth.omniauth_identity_update_hash do
        { issuer: resolved_issuer }
      end
    end

    # Returns names of env vars that are nil or empty.
    def self.missing_env_vars(required)
      required.select do |name|
        val = ENV.fetch(name, nil)
        val.nil? || val.empty?
      end
    end

    # Register one provider from its Onetime::SsoProvider::Registry definition.
    #
    # NOTE: The route name (name: option) controls both the URL route segment
    # AND the provider value stored in account_identities.provider and
    # returned in the auth hash. E.g. route name 'entra' means:
    #   - Route: POST /auth/sso/entra, GET /auth/sso/entra/callback
    #   - Auth hash: { provider: 'entra', ... }
    #   - DB: account_identities.provider = 'entra'
    #
    # Three outcomes, mirroring the original per-provider methods:
    #   - required env vars present  -> register with real credentials
    #   - vars missing, org SSO on   -> register with placeholder credentials
    #     (the OmniAuthTenant hook injects tenant credentials at request time)
    #   - vars missing, org SSO off  -> log the missing vars and skip
    # Plus one for a definition whose strategy_options RAISES (SAML):
    #   - vars present but unusable  -> log the reason; placeholder when org
    #     SSO is on, otherwise skip (see the rescue below)
    # And one that precedes all of the above, for a definition with an
    # install-wide :enabled switch (SAML_ENABLED, #4604):
    #   - switch off                 -> log it and skip, whatever the vars
    #     and whether or not org SSO is on: no platform route, no tenant
    #     placeholder, no gem loaded
    def self.configure_provider(auth, defn)
      provider_name = ENV.fetch(defn[:route_var], defn[:route_default]).to_sym
      display_name  = ENV.fetch(defn[:display_var], nil) || display_default_for(defn)

      # Before required_vars and before the gem require, so a switched-off
      # provider registers nothing on either surface. Not rescued: the
      # callable parses an operator flag with strict_bool! and an
      # unrecognized token must fail boot (ADR-037), which ValidateAuthConfig
      # already did by name before this file configures.
      if defn[:enabled] && !defn[:enabled].call
        OT.li "[OmniAuth] #{defn[:label]} is switched off (#{defn[:enabled_var]} is not true): " \
              "route '#{provider_name}' is not registered"
        return
      end

      missing = missing_env_vars(defn[:required_vars])
      if missing.any? && !Onetime.auth_config.orgs_sso_enabled?
        # Skipped entirely — do NOT require the strategy gem, so a registry
        # entry for an optionally-bundled gem cannot break boot on
        # deployments that neither configure it nor enable org SSO.
        OT.le "[OmniAuth] Missing #{defn[:label]} configuration: #{missing.join(', ')}"
        return
      end

      # Lazy per-definition require: the gem loads only when the provider
      # actually registers (real credentials or tenant-SSO placeholder), and
      # the registry itself stays loadable without the omniauth gems.
      require defn[:gem_require]

      if missing.any?
        warn_saml_session_cookie(defn)
        register_placeholder(auth, defn, provider_name)
        return
      end

      # '(none)' rather than a silent blank when a definition has no
      # *_CLIENT_ID var (e.g. a future provider keyed on an API key), so a
      # mis-keyed env var can't masquerade as a truncated credential.
      client_id         = defn[:required_vars].find { |var| var.end_with?('_CLIENT_ID') }
        &.then { |var| ENV.fetch(var, '') }
      client_id_snippet = client_id ? "#{client_id[0..8]}..." : '(none)'
      OT.li "[OmniAuth] Configuring #{defn[:label]} provider '#{provider_name}' (#{display_name}), client_id: #{client_id_snippet}"

      # A definition may reject a value its required_vars check cannot express
      # — e.g. raising on a schemeless URL variable, because the CSP
      # form-action origin is derived from it and a bare hostname would
      # authenticate while silently contributing no origin.
      #
      # SKIP THE PROVIDER, DO NOT KILL BOOT. This runs inside Rodauth
      # configuration, so an escaping exception fails the whole auth app: ALL
      # authentication down — password, MFA, magic links — because one
      # optional SSO provider was misconfigured. Every other misconfiguration
      # here degrades to a log line and a skipped provider (see the
      # missing-vars branch above); this keeps that contract for the one case
      # that can raise. The operator still gets a loud, specific error naming
      # the provider and the reason.
      #
      # THE SERIALIZER AGREES. A definition that can raise here also carries
      # :vars_valid, which AuthConfig#provider_active? checks, so a provider
      # skipped below is not advertised as a login button either. This rescue
      # stays as the general net: strategy_options can raise for reasons no
      # predicate anticipated, and boot must survive that too.
      #
      # WITH ORG SSO ON, THE ROUTE STILL REGISTERS — as the placeholder. That
      # is the same outcome as the vars being absent altogether (above), and
      # it matters for a tenant-capable provider (SAML, #4450): a typo in the
      # PLATFORM's SAML_IDP_CERT must not delete the route every TENANT's SAML
      # config is injected into. The platform side stays unadvertised
      # (:vars_valid) and the placeholder's own options decide what an
      # un-injected request does (SAML's blank trust anchors refuse it).
      #
      # SAML's session-cookie prerequisite is one of these raises (#4450):
      # Saml.platform_options checks it first, so under an incompatible
      # cookie the skip line below names the cookie settings, and the
      # placeholder (when org SSO is on) registers without a second cookie
      # line — the tenant-only warning is reserved for the missing-vars
      # branch above, where nothing else would have said it.
      begin
        options = defn[:strategy_options].call
      rescue StandardError => ex
        OT.le "[OmniAuth] Skipping #{defn[:label]} provider '#{provider_name}': #{ex.message}"
        register_placeholder(auth, defn, provider_name) if Onetime.auth_config.orgs_sso_enabled?
        return
      end

      auth.omniauth_provider(defn[:strategy], name: provider_name, **options)
    end

    # The saml route is about to register as the tenant PLACEHOLDER
    # (ORGS_SSO_ENABLED with no platform SAML_* vars) — say so, once, if the
    # install's session cookie means no SAML callback can ever complete.
    # Error level, one line, and boot goes on: the tenant API refuses to save
    # a saml config under the same rule (SamlFields), so an operator reads
    # this before an org admin hits that error. Logged BEFORE the
    # registration line so the latter stays the last word on what happened.
    #
    # The PLATFORM case does not come through here: with SAML_* vars present
    # the same rule is the first check in Saml.platform_options, and the
    # provider is skipped with the skip line naming it (configure_provider).
    def self.warn_saml_session_cookie(defn)
      return unless defn[:key] == :saml

      problem = Onetime::SsoProvider::Saml.session_cookie_problem
      return if problem.nil?

      OT.le "[OmniAuth] SAML is enabled (tenant SSO (ORGS_SSO_ENABLED=true)) but #{problem}"
    end

    # Register a definition's route with its placeholder options, for the
    # OmniAuthTenant hook to inject tenant credentials into at request time.
    def self.register_placeholder(auth, defn, provider_name)
      OT.li "[OmniAuth] Registering #{defn[:label]} route '#{provider_name}' for tenant SSO (no platform credentials)"
      auth.omniauth_provider(defn[:strategy], name: provider_name, **defn[:placeholder_options])
    end

    # Display-name default for boot logs. Consults AuthConfig's overlaid
    # provider_definitions so the OIDC log honors the operator's legacy
    # sso_display_name exactly like the serializer does — guarded because
    # standalone specs stub Onetime.auth_config with a minimal double.
    def self.display_default_for(defn)
      auth_config = Onetime.auth_config
      if auth_config.respond_to?(:provider_definitions)
        overlaid = auth_config.provider_definitions.find { |d| d[:key] == defn[:key] }
        return overlaid[:display_default] if overlaid
      end

      defn[:display_default]
    end

    # Named per-provider entry points, kept as thin wrappers over the
    # registry-driven configure_provider (existing specs and callers use
    # them). New providers do NOT need one — the configure loop registers
    # every registry definition.
    def self.configure_oidc_provider(auth)
      configure_provider(auth, Onetime::SsoProvider::Registry.fetch(:oidc))
    end

    def self.configure_entra_id_provider(auth)
      configure_provider(auth, Onetime::SsoProvider::Registry.fetch(:entra))
    end

    def self.configure_github_provider(auth)
      configure_provider(auth, Onetime::SsoProvider::Registry.fetch(:github))
    end

    # Local IdP provider — points this SP back at our own OAuth2/OIDC
    # Identity Provider (rodauth-oauth, see config/features/oauth.rb).
    # Primary use: developer-loop testing so OTS can act as both SP and IdP
    # without an external IdP (Zitadel, Entra, Google, etc.).
    #
    # Gates:
    #   1. Onetime.auth_config.oauth_enabled? — IdP must be on, otherwise
    #      this provider has nowhere to talk to.
    #   2. OAUTH_SP_DEV_CLIENT_SECRET must be set — same secret as the
    #      seeded `onetimesecret-sp-dev` row in oauth_applications.
    #
    # Default issuer matches the IdP's oauth_jwt_issuer fallback so a
    # vanilla dev boot just works. Override via OAUTH_SP_DEV_ISSUER or
    # the shared OAUTH_ISSUER if those are explicitly set.
    #
    # See: apps/web/auth/config/features/oauth.rb (IdP side)
    # See: apps/web/auth/initializers/seed_dev_oauth_client.rb (client row)
    def self.configure_local_idp_provider(auth)
      return unless Onetime.auth_config.oauth_enabled?

      client_secret = ENV.fetch('OAUTH_SP_DEV_CLIENT_SECRET', nil)
      if client_secret.nil? || client_secret.empty?
        OT.ld '[OmniAuth] OAUTH_SP_DEV_CLIENT_SECRET not set — skipping local IdP provider'
        return
      end

      client_id     = ENV.fetch('OAUTH_SP_DEV_CLIENT_ID', 'onetimesecret-sp-dev')
      provider_name = ENV.fetch('OAUTH_SP_DEV_ROUTE_NAME', 'local').to_sym
      issuer        = ENV.fetch('OAUTH_SP_DEV_ISSUER') do
        ENV.fetch('OAUTH_ISSUER', 'http://localhost:3000/auth')
      end
      redirect_uri  = ENV.fetch(
        'OAUTH_SP_DEV_REDIRECT_URI',
        "http://localhost:3000/auth/sso/#{provider_name}/callback",
      )

      OT.li "[OmniAuth] Configuring local IdP provider '#{provider_name}' (issuer: #{issuer}, client_id: #{client_id})"

      auth.omniauth_provider(
        :openid_connect,
        name: provider_name,
        # offline_access is required by rodauth-oauth (oidc.rb:769-773) for refresh-token issuance; do not remove.
        scope: [:openid, :email, :profile, :offline_access],
        response_type: :code,
        issuer: issuer,
        client_options: {
          identifier: client_id,
          secret: client_secret,
          redirect_uri: redirect_uri,
        },
        discovery: true,
        pkce: true,
      )
    end

    def self.configure_google_provider(auth)
      configure_provider(auth, Onetime::SsoProvider::Registry.fetch(:google))
    end
  end
end
