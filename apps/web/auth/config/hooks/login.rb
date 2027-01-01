# apps/web/auth/config/hooks/login.rb
#
# frozen_string_literal: true

require 'onetime/utils/client_ip'
require 'onetime/security/login_source_rate_limiter'

# The shared emit-if-colonel guard behind the colonel.signin_failed security
# event (#4339), used by after_login_failure below. Required explicitly
# (mirroring account.rb) so the constant is loaded when the hook fires rather
# than relying on ambient load order.
require 'onetime/colonel_signin_failure'
require 'onetime/models/custom_domain/sso_signin_outcome'

module Auth::Config::Hooks
  module Login
    # Pick the completion ROUTE (no mount prefix) for an MFA-required JSON
    # response. OTP keeps precedence when configured (established UX; the
    # otp-auth page also hosts recovery-code entry, which is why the
    # recovery-codes-only fallthrough lands there too). The webauthn route is
    # chosen whenever a passkey is available and OTP is not — INCLUDING the
    # common [:webauthn, :recovery_codes] shape (recovery codes are
    # auto-minted on passkey registration when AUTH_MFA_ENABLED=true, via
    # Rodauth's add_webauthn_credential + auto_add_recovery_codes?), where an
    # OTP URL would point at a factor the account cannot satisfy.
    #
    # The after_login caller gates each factor on its feature being loaded, so
    # the route argument matching the returned branch is always non-nil there.
    # Module function (not hook-closure logic) so it is unit-testable.
    #
    # @param decision [Auth::Operations::DetectMfaRequirement::Decision]
    # @param otp_route [String, nil] otp_auth_route when the OTP feature is loaded
    # @param webauthn_route [String, nil] webauthn_auth_route when webauthn is loaded
    # @return [String] the route segment to append to the auth mount prefix
    def self.mfa_auth_route(decision, otp_route:, webauthn_route:)
      return otp_route if decision.has_otp?
      return webauthn_route if decision.has_webauthn?

      otp_route # recovery-codes-only: entry lives on the OTP verify page
    end

    # Mirrors web.login.errors.account_needs_administrator.
    ACCOUNT_NEEDS_ADMINISTRATOR = 'Your account needs attention from an administrator before you can sign in this way. ' \
                                  'Please contact your administrator.'

    # Refuse a sign-in to an account whose customer record is gone while
    # another customer record has its address (throws :halt). Without this the
    # sign-in would be complete for Rodauth and have no customer.
    #
    # Asked after the credential was accepted, so the answer tells nobody else
    # anything about the address. SSO sign-ins are answered the same way, and
    # for more states, as soon as the row is located
    # (refuse_row_without_customer! in hooks/omniauth.rb).
    #
    # @param rodauth [Rodauth::Auth] the request's Rodauth instance
    # @return [void]
    # @see Auth::Operations::SyncSession.other_customer_at_address
    def self.refuse_account_of_removed_customer!(rodauth)
      return if Auth::Operations::SyncSession.other_customer_at_address(rodauth.account).nil?

      # Rodauth read the row before it checked the credential. A sign-in at the
      # same moment can have made the missing record since, and linked the row.
      account  = rodauth.db[:accounts].where(id: rodauth.account_id).first || rodauth.account
      customer = Auth::Operations::SyncSession.other_customer_at_address(account)
      return if customer.nil?

      Auth::Logging.log_auth_event(
        :login_blocked_account_of_removed_customer,
        level: :warn,
        account_id: account[:id],
        email: OT::Utils.obscure_email(account[:email]),
        external_id: customer.extid,
        diagnostic_hint: Auth::Config::Hooks::OmniAuth::ROW_WITHOUT_CUSTOMER_HINT,
      )

      unless rodauth.use_json?
        rodauth.send(:redirect, '/signin?auth_error=account_needs_administrator')
      end

      rodauth.send(:set_response_error_reason_status, :account_needs_administrator, 403)
      rodauth.send(:set_error_flash, ACCOUNT_NEEDS_ADMINISTRATOR)
      rodauth.send(:return_json_response)
    end

    # Mirrors web.login.errors.not_a_domain_member.
    NOT_A_DOMAIN_MEMBER = 'This account is not a member of the organization that this site belongs to. ' \
                          'Ask an administrator of the organization for an invitation.'

    # Refuse a sign-in on a custom domain to an account that is not a member
    # of the domain's organization with access to that domain (throws :halt).
    # ADR-055, #4138. Nothing happens on a canonical host.
    #
    # Asked after the credential was accepted, like the refusal above, so the
    # answer tells nobody else anything about the account. The account can
    # still sign in on the canonical host.
    #
    # A sign-in through the domain's own SSO provider is let through for an
    # account that was created on the domain and for an identity that names
    # the domain (SAML): the join that follows makes the account a member.
    # That is read from the domain id that before_omniauth_callback_route
    # validated, and not from the domain's SSO config, which can be turned off
    # while the person is at the provider. A platform provider on a tenant
    # host never sets the id, and neither does any other sign-in method, so
    # those are checked.
    #
    # Asked twice for a tenant SSO identity that is linked already: as soon as
    # its account is located (account_from_omniauth_identity in
    # hooks/omniauth.rb), so that a refused sign-in has changed nothing on the
    # account, and in before_login like every other method.
    #
    # @param rodauth [Rodauth::Auth] the request's Rodauth instance
    # @return [void]
    # @see Onetime::DomainSigninMembership
    def self.refuse_non_member_on_custom_domain!(rodauth)
      env              = rodauth.request.env
      account          = rodauth.account
      via_sso          = rodauth.respond_to?(:omniauth_provider) && !rodauth.omniauth_provider.to_s.empty?
      tenant_domain_id = via_sso ? rodauth.omniauth_identity_scope_domain_id : nil
      customer         = Onetime::Customer.find_by_extid(account[:external_id]) ||
                         Onetime::Customer.find_by_email(account[:email])

      decision = if tenant_domain_id
                   decide_tenant_sso(rodauth, customer, tenant_domain_id)
                 else
                   Onetime::DomainSigninMembership.decide(customer: customer, env: env)
                 end

      if decision.allowed?
        return if decision.reason == :not_a_custom_domain

        Auth::Logging.log_auth_event(
          :login_domain_membership_checked,
          level: :debug,
          account_id: account[:id],
          reason: decision.reason,
          domain_id: decision.domain&.identifier,
        )
        return
      end

      Auth::Logging.log_auth_event(
        :login_blocked_not_a_domain_member,
        level: :warn,
        log_metric: true,
        account_id: account[:id],
        email: OT::Utils.obscure_email(account[:email]),
        reason: decision.reason,
        domain_id: decision.domain&.identifier,
        organization_id: decision.organization&.objid,
        host: env['onetime.display_domain'],
      )

      linked_identity = decision.reason == :linked_identity_of_non_member
      code            = linked_identity ? 'sso_account_not_a_member' : 'not_a_domain_member'

      # For the domain's settings page. Nothing is recorded for other methods.
      if tenant_domain_id
        rodauth.record_tenant_sso_failure('account', code)
        rodauth.session.delete(:validated_omniauth_domain_id)
      end

      rodauth.send(:redirect, "/signin?auth_error=#{code}") unless rodauth.use_json?

      rodauth.send(:set_response_error_reason_status, :not_a_domain_member, 403)
      rodauth.send(:set_error_flash, NOT_A_DOMAIN_MEMBER)
      rodauth.send(:return_json_response)
    end

    # The membership decision for a sign-in through a domain's own SSO.
    #
    # The domain is the one whose provider signed the person in, also where
    # DomainStrategy did not classify the request as :custom: with
    # `domains.enabled: false` behind a proxy that rewrites the host, tenant
    # SSO still resolves its domain from the public host.
    #
    # @return [Onetime::DomainSigninMembership::Decision]
    def self.decide_tenant_sso(rodauth, customer, domain_id)
      domain = rodauth.request.env['onetime.custom_domain']
      domain = Onetime::CustomDomain.find_by_identifier(domain_id) unless domain&.identifier.to_s == domain_id.to_s

      Onetime::DomainSigninMembership.decide_for(
        customer: customer,
        domain_strategy: :custom,
        domain: domain,
        tenant_sso_domain_id: domain_id,
        identity_names_domain: rodauth.omniauth_saml_strategy?,
      )
    end
    private_class_method :decide_tenant_sso

    def self.configure(auth) # rubocop:disable Metrics/PerceivedComplexity
      #
      # Hook: Before Login Attempt
      #
      # This hook is triggered before processing a login attempt. It generates
      # a correlation ID for tracking the entire authentication flow.
      #
      # NOTE: Rodauth hooks don't chain — each call overwrites the previous
      # definition. All before_login_attempt logic must live here, not split
      # across hook files. billing.rb's capture_plan_selection was moved here
      # after the hook-collision bug (#3275).
      #
      #
      # Hook: Before Login Route / After No Matching Login
      #
      # Per-source cap on failed sign-ins across every account
      # (Onetime::Security::LoginSourceRateLimiter). The account-scoped
      # lockout feature bounds guesses per account only; this bounds one
      # source spraying many accounts. A locked source gets 429 before the
      # login is looked up; every failure (unknown login here, wrong password
      # in after_login_failure, a failed WebAuthn assertion in webauthn.rb)
      # is counted.
      #
      auth.before_login_route do
        if request.post?
          Onetime::Security::LoginSourceRateLimiter.check_login_source_rate_limit!(
            Onetime::Utils::ClientIp.from_request(request),
          )
        end
      end

      auth.after_no_matching_login do
        Onetime::Security::LoginSourceRateLimiter.record_login_source_failure!(
          Onetime::Utils::ClientIp.from_request(request),
        )
      end

      auth.before_login_attempt do
        # Billing: capture plan selection from query params before validation.
        # Method defined by Billing.configure via auth_class_eval; no-op if billing disabled.
        capture_plan_selection if respond_to?(:capture_plan_selection)

        email = param_or_nil('login') || param_or_nil('email')

        # Generate correlation ID for this authentication attempt
        correlation_id                = Auth::Logging.generate_correlation_id
        session[:auth_correlation_id] = correlation_id

        Auth::Logging.log_auth_event(
          :login_attempt,
          level: :info,
          email: OT::Utils.obscure_email(email),
          ip: Onetime::Utils::ClientIp.from_request(request),
          correlation_id: correlation_id,
        )
      end

      #
      # Hook: Before Login
      #
      # Rodauth calls this once the credential of a sign-in is accepted and
      # before there is a session, for every method: password, emailed link,
      # passkey, SSO and the two SSO link routes (which call rodauth.login).
      # An internal request only checks a password (see after_login).
      #
      auth.before_login do
        next if respond_to?(:internal_request?, true) && internal_request?

        Auth::Config::Hooks::Login.refuse_account_of_removed_customer!(self)
        Auth::Config::Hooks::Login.refuse_non_member_on_custom_domain!(self)

        # One at a time with the setup of a second factor, which takes the same
        # lock (note_two_factor_state_before_setup, hooks/two_factor.rb). The
        # setup of the first factor ends the other sessions of the account, and
        # after_login asks for a factor that is there. On PostgreSQL neither
        # sees what the other has not committed, so without the lock a sign-in
        # that is under way during the setup would go on without the factor.
        # Locked before the session row is written, not after. NO KEY UPDATE, not
        # UPDATE: each insert of a row that refers to the account, such as one of
        # the audit log, would wait for the latter, and a sign-out that has
        # deleted its session row by then would end in a deadlock with the setup.
        # SQLite gets no clause; its transactions already run one at a time.
        db[accounts_table].where(account_id_column => account_id).lock_style(:no_key_update).get(account_id_column)

        # The sign-in link was mailed to the address. On an account that an SSO
        # sign-in opened without a verified address, the sign-in methods from
        # before go now: ahead of the second-factor check in after_login, and
        # ahead of the session of this sign-in, which stays. Not rescued: when
        # it fails, nobody is signed in. The emailed SSO link does this before
        # it gets here (ConfirmSsoLink).
        #
        # Every other sign-in is refused when that happened after its request
        # came in: its credential was accepted, and is gone.
        case (login_auth_type if respond_to?(:login_auth_type))
        when 'email_auth'
          Auth::Operations::RemoveUnprovenAccess.call(
            db: db, account_id: account_id, link: 'email_auth', except_session_id: session.id&.public_id,
          )
        when 'sso_link_confirm'
          nil
        else
          Auth::Operations::RemoveUnprovenAccess.refuse_overtaken!(db: db, account_id: account_id, env: request.env)
        end
      end

      #
      # Hook: After Login
      #
      # This hook is triggered after a user successfully authenticates. It's
      # the primary integration point for syncing the application session.
      #
      # After successful authentication (password OR passwordless), check MFA requirement
      # BEFORE syncing session to prevent granting full access prematurely.
      #
      # SECURITY FLOW:
      # 1. Query database for MFA configuration state (MfaStateChecker)
      # 2. Make MFA requirement decision with primitive data (DetectMfaRequirement)
      # 3. Either prepare session for MFA flow OR sync full session
      #
      auth.after_login do
        # INTERNAL REQUESTS ARE NOT LOGINS. `Auth::Config.valid_login_and_password?`
        # (account destroy, change email, change password, /auth/link-sso) is a
        # Rodauth internal request: it runs the real login route to check a
        # password, then throws the result away. It has no web session — Rodauth
        # hands the internal instance a bare Hash — and no user-visible sign-in
        # happened, so every side effect below is wrong for it:
        #   - `session.id` raises NoMethodError on a Hash (BACKEND-B0/B1/B3/B4,
        #     one Sentry issue per confirmation endpoint);
        #   - a password CONFIRMATION was logging `login_success` into the auth
        #     audit stream and could fire the new-sign-in security alert;
        #   - SyncSession and the deferred SSO bind would act on a session that
        #     is discarded microseconds later.
        # The real logins that need this hook are real requests: /auth/link-sso
        # verifies with the internal request but establishes the session with its
        # own `rodauth.login('password')` on the actual route.
        #
        # The include_all argument is MANDATORY, not stylistic:
        # internal_request? is private on the Rodauth instance (base.rb
        # defines it after its `private`, and the internal-request subclass
        # overrides it the same way), so the one-argument respond_to? returns
        # false and the guard would silently never fire. The respond_to? is
        # house style — it is defined on Rodauth::Base, so it is always there
        # regardless of which features are enabled.
        next if respond_to?(:internal_request?, true) && internal_request?

        correlation_id = session[:auth_correlation_id]

        Auth::Logging.log_auth_event(
          :login_success,
          level: :info,
          account_id: account_id,
          email: OT::Utils.obscure_email(account[:email]),
          correlation_id: correlation_id,
        )

        # Detect SSO callback context. omniauth_provider is defined by
        # rodauth-omniauth when the omniauth feature is enabled; it returns a
        # truthy value (e.g. 'oidc') only when this login originated from an
        # OmniAuth callback. For password logins it is nil or absent.
        via_omniauth = respond_to?(:omniauth_provider) && !omniauth_provider.to_s.empty?

        # Stamp how this session authenticated, ONCE, at auth time. Rodauth's
        # login(auth_type) sets authenticated_by = [auth_type] immediately before
        # this hook fires, so authenticated_by.first is the PRIMARY login method:
        # 'password', 'email_auth' (magic link), 'webauthn', or 'omniauth'. This is
        # the only point where the mechanism is reliably known — downstream (e.g.
        # Onetime::Session::RackStore#write_session) cannot re-derive it (the omniauth markers are
        # deleted later in the callback, and password/magic-link/webauthn leave no
        # trace in session_data). The value persists in the encrypted session and
        # is copied verbatim into the SessionMetadata sidecar (spec
        # docs/specs/colonel-ui/40-*). Second factors (otp, webauthn-as-2FA) append
        # to authenticated_by later via after_two_factor_authentication; the sidecar
        # tracks those separately as mfa_used, so first == primary is what we want.
        # String key matches the app-session convention written by SyncSession.
        primary_auth           = authenticated_by.first if respond_to?(:authenticated_by)
        session['auth_method'] = primary_auth || (via_omniauth ? 'omniauth' : 'password')

        # The surface marker (#4409) is NOT stamped here. `login_session`
        # already recorded it via the prepended update_session override
        # (config/overrides/surface_binding.rb), which is the seam this hook
        # shares with the autologins that never fire after_login.

        # Join domain organization for SSO logins on custom domains.
        # Runs BEFORE MFA detection so SSO users with OTP configured (e.g.,
        # legacy password+MFA accounts now using SSO) still get joined. This
        # is also the final point of cleanup for the validated domain id:
        # whether or not the join happens, it is consumed here.
        # New accounts have already been joined by after_omniauth_create_account
        # (which consumed it); for them, the consumer returns nil and the guard
        # below short-circuits — no duplicate call.
        #
        # Rodauth's login_session has already cleared the Rack session by the
        # time this hook runs, so the session key alone can never reach here;
        # the consumer also reads the instance copy the tenant callback hook
        # carries for exactly this reader (hooks/omniauth_tenant.rb).
        domain_id = respond_to?(:consume_validated_omniauth_domain_id) && consume_validated_omniauth_domain_id
        if domain_id
          customer = Onetime::Customer.find_by_extid(account[:external_id])
          if customer
            # Nothing to invalidate afterwards: OrganizationLoader resolves the
            # organization on every request, so the next one sees the new
            # membership.
            Onetime::ErrorHandler.safe_execute(
              'join_domain_organization_login',
              account_id: account_id,
              domain_id: domain_id,
            ) do
              hooks        = Auth::Config::Hooks::OmniAuth
              # Whatever address the provider sends with it, or none: a value
              # that cannot be compared must not remove the doubt.
              current_hold = if via_omniauth
                               hooks.email_verification_hold(
                                 info: omniauth_info,
                                 extra: omniauth_extra,
                                 strategy: omniauth_strategy,
                               )
                             end
              Auth::Operations::JoinDomainOrganization.new(
                customer: customer,
                domain_id: domain_id,
                address_hold: hooks.invited_address_hold(account, customer, current_hold: current_hold),
                ownership_generation: (omniauth_identity_scope_generation if via_omniauth),
                sso_config: (request.env['onetime.tenant_sso_config'] if via_omniauth),
              ).call
            end
          end

          # Where the verified-email-domain rule is on for this domain, a
          # returning tenant identity whose account address lies outside
          # every domain the organization has proven is still signed in, and
          # recorded (#4734): creation of such accounts is refused in
          # before_omniauth_create_account, so a hit here is a binding that
          # predates the rule being on or a proof that lapsed. Silent with
          # the rule off. Visibility only, so a datastore error is logged and
          # never fails the sign-in.
          Onetime::ErrorHandler.safe_execute(
            'log_unverified_tenant_email_domain_login',
            account_id: account_id,
            domain_id: domain_id,
          ) do
            Auth::Config::Hooks::OmniAuthTenant.log_unverified_tenant_email_domain(
              domain_id,
              account[:email],
              provider: via_omniauth ? omniauth_provider : nil,
              sso_config: via_omniauth ? request.env['onetime.tenant_sso_config'] : nil,
            )
          end
        end

        # A completed TENANT SSO sign-in is recorded for the domain's settings
        # page (CustomDomain::SsoSigninOutcome, `last_sign_in`). Keyed on the
        # callback request's injected record, not the consumable domain id
        # above: omniauth_setup set it by host, and before_omniauth_callback_
        # route refused (403) every flow whose pending domain did not match
        # that host, so a login that reaches here with it set is a validated
        # tenant sign-in whether the account was just created or existed.
        # Platform flows, including platform fallback on a tenant host, never
        # set it. Best-effort: the model rescues its own writes.
        tenant_sso_config = via_omniauth ? request.env['onetime.tenant_sso_config'] : nil
        if tenant_sso_config
          Onetime::CustomDomain::SsoSigninOutcome.record_success!(
            tenant_sso_config.domain_id,
            config: tenant_sso_config,
            provider_type: tenant_sso_config.provider_type,
          )
        end

        # MFA detection: run when ANY second-factor feature is loaded. The OTP
        # methods exist only when AUTH_MFA_ENABLED=true (config.rb); the
        # webauthn methods only when AUTH_WEBAUTHN_ENABLED=true. WebAuthn is a
        # second factor in its own right (the webauthn feature transitively
        # enables two_factor_base), so a webauthn-only deployment must reach
        # this branch too — everything below stays nil-safe for the
        # missing-OTP case (otp_auth_route is only called when an OTP-family
        # method is among the decision's methods).
        mfa_decision = nil

        otp_loaded      = respond_to?(:otp_auth_route)
        recovery_loaded = respond_to?(:recovery_auth_route)
        webauthn_loaded = respond_to?(:webauthn_auth_route)

        # Was the FIRST factor of this login a passkey? POST /auth/webauthn-login
        # calls login('webauthn'), whose login_session sets authenticated_by to
        # ['webauthn'] immediately before this hook fires (gem webauthn_login.rb;
        # with webauthn_login_user_verification_additional_factor? it may already
        # be ['webauthn', 'webauthn-verification']). Second-factor webauthn
        # completion appends to authenticated_by via two_factor_authenticate
        # WITHOUT re-firing after_login, so 'webauthn' here can only mean the
        # PRIMARY credential of this very login.
        webauthn_first_factor = !!(respond_to?(:authenticated_by) &&
                                   authenticated_by&.include?('webauthn'))

        # Align Rodauth's own two-factor state with the policy that a passkey
        # login is FULLY authenticated. Without this, an account that also has a
        # password/OTP (possible_authentication_methods >= 2) is left
        # two_factor_partially_authenticated? after a passkey login, and
        # Rodauth-internal routes (change-password, webauthn-setup, ...) wall it
        # behind a second factor it may be unable to complete — webauthn-auth
        # rejects re-use of the login type. Rodauth does this natively when
        # webauthn_login_user_verification_additional_factor? is on and the
        # authenticator reported user verification (same auth type string, same
        # session keys). A non-verifying assertion never reaches this hook:
        # hooks/webauthn.rb refuses it on webauthn-login, so this branch is the
        # backstop for a session where the native step did not run.
        if webauthn_first_factor && !two_factor_authenticated? && uses_two_factor_authentication?
          two_factor_update_session('webauthn-verification')
        end

        if otp_loaded || webauthn_loaded
          # Step 1: Check MFA configuration state from database.
          # Queries account_otp_keys, account_recovery_codes, and
          # account_webauthn_keys directly — the tables exist in the migration
          # regardless of which features are loaded, so this is always safe.
          mfa_state = Auth::Operations::MfaStateChecker.new(db).check(account_id)

          # Only count factors whose completion route is actually loaded: a
          # factor the user cannot complete must never gate the login. OTP
          # rows with AUTH_MFA_ENABLED=false get the same no-MFA outcome as
          # before (when this branch was skipped entirely); webauthn rows with
          # AUTH_WEBAUTHN_ENABLED=false likewise do not gate.
          has_otp      = otp_loaded && mfa_state.has_otp_secret
          has_recovery = recovery_loaded && mfa_state.has_recovery_codes
          has_webauthn = webauthn_loaded && mfa_state.has_webauthn

          Auth::Logging.log_auth_event(
            :mfa_state_checked,
            level: :debug,
            account_id: account_id,
            has_otp: mfa_state.has_otp_secret,
            has_recovery: mfa_state.has_recovery_codes,
            has_webauthn: mfa_state.has_webauthn,
            mfa_enabled: mfa_state.mfa_enabled?,
            via_omniauth: via_omniauth,
            via_webauthn_login: webauthn_first_factor,
            correlation_id: correlation_id,
          )

          # Step 2: Make MFA requirement decision (pure function, no side effects)
          # This accepts only primitive data and returns an immutable decision object.
          # SSO logins (via_omniauth: true) bypass MFA — the IdP is trusted to
          # handle authentication factors. Passkey-first logins
          # (via_webauthn_login: true) bypass MFA — the credential just used IS
          # a second factor, and re-demanding it would loop (see the op's doc).
          mfa_decision = Auth::Operations::DetectMfaRequirement.call(
            account_id: account_id,
            has_otp_secret: has_otp,
            has_recovery_codes: has_recovery,
            has_webauthn: has_webauthn,
            via_omniauth: via_omniauth,
            via_webauthn_login: webauthn_first_factor,
          )
        end

        if mfa_decision&.requires_mfa?
          # Step 3a: MFA required - prepare session for MFA flow
          Auth::Logging.log_auth_event(
            :mfa_required,
            level: :info,
            account_id: mfa_decision.account_id,
            email: account[:email],
            mfa_methods: mfa_decision.mfa_methods,
            reason: mfa_decision.reason,
            correlation_id: correlation_id,
            note: 'Deferring full session sync until after second factor',
          )

          # Prepare minimal session for MFA verification flow
          Auth::Operations::PrepareMfaSession.call(
            session: session,
            account_id: account_id,
            email: account[:email],
            external_id: account[:external_id],
            correlation_id: correlation_id,
          )

          # For JSON mode, indicate MFA is required and provide auth URL.
          # Route selection lives in Login.mfa_auth_route (unit-tested): OTP
          # keeps precedence when configured; webauthn wins otherwise — even
          # combined with auto-minted recovery codes. The URL is prefixed with
          # the app's mount point (SCRIPT_NAME, '/auth' via the registry's
          # Rack::URLMap) so the client receives a request-able path, not a
          # bare route segment. (The SPA currently routes to /mfa-verify
          # itself and ignores this field — keep it truthful anyway.)
          if json_request?
            mfa_route = Auth::Config::Hooks::Login.mfa_auth_route(
              mfa_decision,
              otp_route: otp_loaded ? otp_auth_route : nil,
              webauthn_route: webauthn_loaded ? webauthn_auth_route : nil,
            )

            json_response[:mfa_required] = true
            json_response[:mfa_auth_url] = "#{request.script_name}/#{mfa_route}"
            json_response[:mfa_methods]  = mfa_decision.mfa_methods

            Auth::Logging.log_auth_event(
              :mfa_json_response,
              level: :debug,
              account_id: mfa_decision.account_id,
              email: account[:email],
              correlation_id: correlation_id,
              json_response_keys: json_response.keys,
            )
          end
        else
          # Step 3b: No MFA required - proceed with full session sync
          Auth::Logging.log_auth_event(
            :session_sync_start,
            level: :info,
            account_id: account_id,
            external_id: account[:external_id],
            reason: mfa_decision&.reason || 'mfa_not_loaded',
            correlation_id: correlation_id,
            note: 'No MFA required',
          )
          session['awaiting_mfa'] = false

          # Self-heal a DEFERRED SSO bind whose MFA prediction went stale
          # (#3877). The link-sso interstitial stashes a deferred bind (a
          # sid-bound Onetime::Session::Sidecar key written in the rodauth.login block,
          # i.e. BEFORE this hook — #3858) only when its pre-login MFA check
          # said a second factor was pending. If the decision just made HERE
          # disagrees (the account's factors changed in the window between the
          # two checks), no second factor will ever fire to complete the stash
          # — so complete it now: the password verified moments ago and no
          # factor is pending, which is exactly the authorization the
          # interstitial's direct-bind branch requires. For every other login
          # the stash cannot exist (login_session re-keyed the sid before this
          # hook, and sidecar keys are sid-bound) and this is a no-op (:none).
          Onetime::ErrorHandler.safe_execute('complete_deferred_sso_bind', account_id: account_id) do
            outcome = Auth::Operations::DeferredSsoBind.complete(
              db: db,
              sid: session.id&.public_id,
              account_id: account_id,
            )
            unless outcome == :none
              Auth::Logging.log_auth_event(
                :sso_deferred_bind_completed,
                level: outcome == :ok ? :info : :warn,
                log_metric: true,
                account_id: account_id,
                outcome: outcome,
                correlation_id: correlation_id,
              )
            end
          end

          Onetime::ErrorHandler.safe_execute(
            'sync_session_after_login',
            account_id: account_id,
            external_id: account[:external_id],
          ) do
            signed_in = Auth::Operations::SyncSession.call(
              account: account,
              account_id: account_id,
              session: session,
              request: request,
              correlation_id: correlation_id,
              link_by_address: !via_omniauth,
            )

            # An SSO sign-in that verifies an account ends every session up to
            # and including its own second (DiscardUnprovenCredentials). The
            # session check (<=) would refuse this one too, and one of an SSO
            # sign-in that follows within the second. The customer record read
            # here has the cutoff already, so both came after it: stamp them
            # later than it.
            #
            # The two mailed links do the same on an account whose address was
            # never proven (RemoveUnprovenAccess).
            #
            # Only for an account without a password, which is what those
            # leave. The other writer of the cutoff is a password
            # change or reset. It leaves a password, and it goes on refusing
            # every sign-in of its second.
            cutoff      = signed_in&.last_password_update.to_i
            mailed_link = %w[email_auth sso_link_confirm].include?(primary_auth)
            if (via_omniauth || mailed_link) && session['authenticated'] && session['authenticated_at'].to_i <= cutoff &&
               db[:account_password_hashes].where(id: account_id).empty?
              session['authenticated_at'] = cutoff + 1
            end
          end

          # Recent full re-authentication (#4410). A login that reaches
          # branch 3b has ALREADY satisfied MFA policy: DetectMfaRequirement
          # said no factor was pending. That covers the three "no factor
          # pending" cases the epic accepts as local proof: no MFA
          # configured, MFA configured but not required by policy, and
          # WebAuthn primary (via_webauthn_login) that Rodauth counts as
          # covering the requirement. Only explicitly reviewed local primaries
          # may create proof; unknown and future methods remain fail-closed.
          # after_two_factor_authentication owns the MFA-completion path.
          if Onetime::Session::RecentReauth::LOCAL_PRIMARIES.include?(primary_auth)
            Onetime::Session::RecentReauth.record(
              session,
              request.env,
              account_id: account_id,
              methods: (respond_to?(:authenticated_by) ? Array(authenticated_by) : [primary_auth].compact),
            )
          end

          # Best-effort new-sign-in security alert for password-only logins.
          # MFA logins fire this from after_two_factor_authentication instead,
          # so each completed login produces exactly one alert. Location is the
          # country Otto's IPPrivacyMiddleware resolved
          # (env['otto.privacy.geo_country']), falling back to the already-masked
          # client IP — never the raw request IP (#3989).
          Onetime::ErrorHandler.safe_execute('new_login_alert_email', account_id: account_id) do
            recipient = Onetime::Customer.find_by_email(account[:email])
            # Customers default locale to "" (matches Redis string load), which is
            # truthy and would slip past a bare `||`. Treat blank as missing.
            locale    = recipient&.locale
            locale    = OT.default_locale if locale.to_s.strip.empty?
            Onetime::Jobs::Publisher.enqueue_email(
              :new_login_alert,
              {
                email_address: account[:email],
                device_info: request.user_agent || 'Unknown device',
                location: Auth::Operations::ResolveLoginLocation.call(
                  geo_country: request.env['otto.privacy.geo_country'],
                  masked_ip: request.env['otto.client_ip'],
                ),
                login_at: Time.now.utc.iso8601,
                locale: locale,
                # The host the sign-in was made on, for the subject and the
                # link: a custom domain for a member of its organization, the
                # canonical host otherwise. The alert carries no key, so an
                # account that was not created on the domain gets it too, unlike
                # the credential emails (Auth::PublicHost.credential_host).
                baseuri: Auth::PublicHost.notice_base_url(request.env, account),
                display_domain: Auth::PublicHost.notice_display_host(request.env, account),
              },
              fallback: :async_thread,
            )
          end

          # Invitation acceptance is intentionally not performed here. The
          # frontend issues an explicit POST /api/invite/:token/accept after
          # login completes, giving a single acceptance code path regardless
          # of whether the user signed up fresh or already had an account.
        end

        # Remember me (features/remember_me.rb): remember this session now,
        # or, when a second factor is still owed, hold the choice until
        # after_two_factor_authentication completes the login. Defined only
        # when AUTH_REMEMBER_ME_ENABLED is on; off, the parameter is ignored.
        if respond_to?(:remember_me_after_login)
          remember_me_after_login(second_factor_pending: mfa_decision&.requires_mfa? || false)
        end

        # Billing redirect: add plan selection to JSON response (issue #3275).
        # Billing.configure defines add_billing_redirect_to_response via auth_class_eval,
        # so the method is only available when billing is enabled. Check respond_to?
        # to avoid NoMethodError when billing is disabled (self-hosted).
        #
        # Only when this login is COMPLETE (no second factor pending) — the same
        # condition that picked branch 3a/3b above. The SPA never reads
        # billing_redirect off the mfa_required response, so surfacing it there
        # would be dead weight on a body the client discards; an MFA-gated login
        # defers to after_two_factor_authentication (two_factor.rb), which emits
        # it on the completion body the challenge view actually reads (#4306).
        #
        # add_billing_redirect_to_response only PEEKS at the intent — nothing is
        # deleted here or in the two-factor hook. Consumption happens later, at
        # the authenticated billing handoff (Onetime::Customer#consume_pending_plan_intent!,
        # called by Billing::Controllers::BillingController#subscription_status),
        # so a client that never completes the handoff can retry on a later login.
        if json_request? && !mfa_decision&.requires_mfa? && respond_to?(:add_billing_redirect_to_response)
          add_billing_redirect_to_response
        end
      end

      #
      # Hook: After Login Failure
      #
      # This hook is triggered after a login attempt fails. Rodauth handles
      # rate limiting via the lockout feature, so we log the failure — and,
      # when the account that was tried is a COLONEL, also record one
      # `colonel.signin_failed` security event (#4339). See the note above that
      # emit for why an audit write belongs on a failure path at all.
      #
      # SCOPE: the Rodauth SQL audit log (account_authentication_audit_logs) is
      # a separate stream with its own writer and is untouched here.
      #
      auth.after_login_failure do
        email          = param_or_nil('login') || param_or_nil('email')
        correlation_id = session[:auth_correlation_id]

        # Check if this might be an empty auth database scenario
        # Rodauth's login_failure doesn't distinguish between "account not found"
        # and "wrong password", so we check the accounts table
        account_count = nil
        begin
          account_count = db[:accounts].count
        rescue StandardError => ex
          OT.debug "[auth] Could not check account count: #{ex.message}"
        end

        if account_count&.zero?
          diagnostic_hint = <<~HINT.strip
            Login failed and auth database has 0 accounts. This typically occurs in
            worktree/multi-instance dev setups with empty SQLite. Consider: (1) seeding
            accounts table from another instance, (2) creating a new account via signup,
            or (3) using a shared database for auth data.
          HINT

          Auth::Logging.log_auth_event(
            :login_failure_empty_database,
            level: :error,
            email: OT::Utils.obscure_email(email),
            ip: Onetime::Utils::ClientIp.from_request(request),
            correlation_id: correlation_id,
            diagnostic_hint: diagnostic_hint,
          )
        else
          Auth::Logging.log_auth_event(
            :login_failure,
            level: :warn,
            email: OT::Utils.obscure_email(email),
            ip: Onetime::Utils::ClientIp.from_request(request),
            correlation_id: correlation_id,
          )
        end

        # The queryable counterpart of that log line, for the one case worth
        # querying: a failed attempt against an account that actually holds the
        # colonel role (#4339). Emitted ONCE per failed attempt, outside the
        # branch above, because both branches are the same event — Rodauth's
        # login_failure cannot tell "no such account" from "wrong password", so
        # there is one coarse failure_reason and nothing to vary here.
        #
        # Only `login` is on hand at this point (Rodauth has no account for a
        # failed attempt), so the helper resolves it; it records nothing unless
        # that resolves to a real colonel Customer, and it never raises — which
        # is why this is not wrapped in ErrorHandler.safe_execute like the
        # best-effort side effects in after_login.
        #
        # No throttle: the event lands in `security_events`, whose budget is
        # trimmed independently of the operator trail, so a flood evicts only
        # other anonymous telemetry. Budget separation is the control here —
        # see the WRITE-FREQUENCY INVARIANT on Onetime::ColonelAuditEvent.
        Onetime::ColonelSigninFailure.record(auth_mode: 'full', login: email)

        Onetime::Security::LoginSourceRateLimiter.record_login_source_failure!(
          Onetime::Utils::ClientIp.from_request(request),
        )
      end
    end
  end
end
