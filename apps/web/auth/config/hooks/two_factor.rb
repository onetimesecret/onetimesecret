# apps/web/auth/config/hooks/two_factor.rb
#
# frozen_string_literal: true

require 'onetime/utils/client_ip'

module Auth::Config::Hooks
  # Owner of the two_factor_base completion hook.
  #
  # after_two_factor_authentication fires after ANY successful second factor
  # (OTP via otp-auth, recovery code via recovery-auth, passkey via
  # webauthn-auth — each ends in two_factor_authenticate(type)). It performs
  # the app-side completion of a two-factor login: session sync, the deferred
  # SSO bind, the session-id rotation (#4466), the sign-in alert, and clearing
  # the awaiting_mfa hand-off flag.
  #
  # OWNERSHIP: this hook used to live in Hooks::MFA, which config.rb only
  # registers when AUTH_MFA_ENABLED=true. That stranded webauthn-only
  # deployments (AUTH_WEBAUTHN_ENABLED=true, AUTH_MFA_ENABLED=false): Rodauth's
  # POST /auth/webauthn-auth completed the second factor, but no app hook ran —
  # SyncSession never fired and session['awaiting_mfa'] stayed true, locking
  # the user out of every gated route. It now lives here, registered by
  # config.rb whenever ANY two-factor feature is loaded (mfa_enabled? OR
  # webauthn_enabled?), after the feature modules have enabled two_factor_base
  # so the hook method exists. One owner, per the invariant in
  # config/hooks.rb — Hooks::MFA keeps the OTP-specific hooks only.
  module TwoFactor
    def self.configure(auth)
      # ========================================================================
      # HOOK: After Successful Two-Factor Authentication
      # ========================================================================
      #
      # USER JOURNEY CONTEXT:
      # This hook fires after successful second-factor verification during
      # login (OTP code, recovery code, or WebAuthn passkey). It completes the
      # authentication flow and syncs the session.
      #
      # NOTE: This hook is provided by two_factor_base (enabled transitively by
      # BOTH the otp feature and the webauthn feature via `depends
      # :two_factor_base`). It fires after successful two-factor
      # authentication of any type.
      #
      auth.after_two_factor_authentication do
        # The second factor was accepted and has been removed since. Rodauth has
        # marked the session by now, so it goes.
        begin
          Auth::Operations::RemoveUnprovenAccess.refuse_overtaken!(db: db, account_id: account_id, env: request.env)
        rescue Onetime::TemporarilyUnavailable
          clear_session
          raise
        end

        correlation_id = session[:auth_correlation_id]

        # Calculate verification duration if we have start time
        duration_ms = if session[:mfa_verification_start]
                       start = session.delete(:mfa_verification_start)
                       ((Onetime.now_in_μs - start) / 1000.0).round(2)
                     end

        Auth::Logging.log_auth_event(
          :mfa_verification_success,
          level: :info,
          log_metric: true,
          account_id: account_id,
          email: account[:email],
          ip: Onetime::Utils::ClientIp.from_request(request),
          duration_ms: duration_ms,
          correlation_id: correlation_id,
        )

        # Measure and log session sync duration
        Auth::Logging.measure(:mfa_session_sync, account_id: account_id, correlation_id: correlation_id) do
          # Rodauth handles session management automatically, but we sync session data
          Onetime::ErrorHandler.safe_execute(
            'sync_session_after_mfa',
            account_id: account_id,
            external_id: account[:external_id],
          ) do
            Auth::Operations::SyncSession.call(
              account: account,
              account_id: account_id,
              session: session,
              request: request,
              correlation_id: correlation_id,
              # As in after_login (hooks/login.rb): a session that an SSO
              # sign-in began is not linked by address.
              link_by_address: !Array(authenticated_by).include?('omniauth'),
            )
          end
        end

        # Complete a DEFERRED SSO identity bind (#3877 / #3840 Phase 4.A). The
        # link-sso interstitial verifies the existing password but must NOT bind
        # the (provider, issuer, uid) identity while a second factor is pending
        # (SSO logins are MFA-exempt — a pre-2FA bind would be an MFA-bypassing
        # login path), so it stashes the authorized bind in a short-TTL
        # Onetime::Session::Sidecar key bound to the partial MFA session's sid (#3858).
        # The second factor has now succeeded — finish it. Single-use (atomic
        # GETDEL at the store), account-bound, and audit-and-skip on
        # conflict/mismatch: MFA already succeeded, so nothing here may fail
        # the login — hence the best-effort wrapper. :none for every login
        # that didn't come through the interstitial's deferred branch (the
        # common case: one Redis GETDEL, no DB access).
        Onetime::ErrorHandler.safe_execute('complete_deferred_sso_bind', account_id: account_id) do
          outcome = db.transaction do
            Auth::Operations::RemoveUnprovenAccess.refuse_overtaken!(db: db, account_id: account_id, env: request.env)
            Auth::Operations::DeferredSsoBind.complete(
              db: db,
              sid: session.id&.public_id,
              account_id: account_id,
            )
          end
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

        # Rotate the session id (#4466, RISK-2026-09-19-02). Rodauth renews the
        # id at the password step (login_session -> clear_session ->
        # session.destroy, config/base.rb) and not here; the second factor is
        # the privilege transition that turns an MFA-pending session into an
        # authenticated one, so it gets a fresh id too. Onetime::Session::Rotation
        # destroys the old id through the store (Onetime::Session::Ended marker, blob,
        # sidecar keys, metadata record) and writes the session data back under
        # the new id in this request; the response sets the new cookie.
        #
        # ORDER. After the deferred SSO bind above: its stash is a sidecar key
        # bound to the OLD id and is consumed there (GETDEL). After SyncSession:
        # the data it wrote is what crosses. Before Onetime::Session::RecentReauth.record and
        # remember_me_after_two_factor below: the proof is a sidecar key and the
        # remember stamp sizes the blob, and both must belong to the NEW id.
        #
        # PRESERVED, because it is in the session hash the rotation carries:
        #   - account_id, authenticated, authenticated_at, external_id, email,
        #     role (SyncSession), Rodauth's authenticated_by;
        #   - the active-session token and its join key active_session_id_hmac
        #     (config/features/active_sessions.rb): the row in
        #     account_active_session_keys is keyed by that digest, not by the
        #     Rack id, so the row survives and the remember stamp below finds it;
        #   - the surface marker (Onetime::Session::Surface::KEY): login_session
        #     stamped the surface the password step was served on
        #     (config/overrides/surface_binding.rb) and Auth::SessionRecheck
        #     refused a challenge replayed on another surface before this hook
        #     could run (session_recheck.rb), so the marker describes this
        #     request's surface and is kept;
        #   - remember_me_pending, consumed below.
        # CLEARED, on purpose:
        #   - the CSRF secrets (Onetime::Session::CsrfToken): a token seen
        #     under the old id must not work under the new one.
        #     Onetime::Middleware::CsrfResponseHeader sends a token for the new
        #     id on this response, so the client is not left with a stale one;
        #   - awaiting_mfa on the old id: named as `completed:` so the store's
        #     stranded-hand-off warning stays quiet; the healing FALSE below
        #     converges the field to absent under the new id;
        #   - elevated_until: SyncSession already deleted it (#4327);
        #   - the old id's recent_reauth proof, if any: a fresh one is recorded
        #     below under the new id, or none when the primary was not local;
        #   - the snapshot version counter: ADR-046 scopes the epoch to one
        #     session id, and the epoch is derived per request, so the next
        #     snapshot starts a new stream. The SPA asks for it as an
        #     authentication mutation (MfaChallenge -> ensureAuthenticated ->
        #     authStore.setAuthenticated -> refresh kind 'auth-mutation'), which
        #     classifySnapshot applies as 'new-epoch' (src/utils/
        #     snapshotOrdering.ts) with no forced page load.
        #
        # FAILURE: fail closed. An incomplete rotation could leave the old id
        # readable without its awaiting_mfa key (the store's destroy keeps the
        # blob but purges the sidecars when the ended marker cannot be
        # written), and a Rodauth-logged-in blob without that key reads as
        # :not_authenticated to the /auth router, like an autologin session
        # (Auth::SessionRecheck). The router ends such a blob when
        # after_login stamped it and it presented one factor. This hook
        # does not rely on that.
        # Onetime::Session::Rotation writes the marker before touching anything
        # and puts the key back if the blob survives, but the login must not
        # continue on a session it could not end either: the hash is cleared
        # (the commit then writes an anonymous session under whichever id the
        # request ends with) and the error propagates to the router's error
        # handler, the same treatment the active-session join-key stamp gives
        # a login it cannot make revocable (config/features/active_sessions.rb).
        # The user signs in again. A nil result is a session with no
        # server-side id (a bare Hash, internal requests and some specs):
        # nothing to rotate and nothing left behind, so the login continues.
        begin
          rotation = Onetime::Session::Rotation.rotate!(session, completed: ['awaiting_mfa'])
          if rotation.nil?
            Auth::Logging.log_auth_event(
              :session_rotation_skipped,
              level: :warn,
              account_id: account_id,
              reason: 'no server-side session id to rotate',
              correlation_id: correlation_id,
            )
          elsif rotation.complete
            Auth::Logging.log_auth_event(
              :session_rotated,
              level: :info,
              account_id: account_id,
              reason: 'mfa_completed',
              session_id: rotation.new_sid,
              previous_session_handle: Onetime::Session::Ended.handle_for(rotation.old_sid),
              correlation_id: correlation_id,
            )
          else
            raise Onetime::Session::Rotation::Incomplete,
              "session id rotation incomplete (#{rotation.reason}); login refused"
          end
        rescue StandardError => ex
          session.clear
          Auth::Logging.log_auth_event(
            :session_rotation_FAILED,
            level: :error,
            account_id: account_id,
            error: ex.message,
            error_class: ex.class.name,
            correlation_id: correlation_id,
            security_warning: 'second factor completed but the old session id could not be ended; session cleared and login refused',
          )
          raise
        end

        # Best-effort new-sign-in security alert for MFA logins. The password
        # step's after_login deferred the alert (awaiting_mfa), so this is the
        # single alert for a two-factor login. Location is the country Otto's
        # IPPrivacyMiddleware resolved (env['otto.privacy.geo_country']),
        # falling back to the already-masked client IP — never the raw request
        # IP (#3989).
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

        # Log metric for MFA completion
        Auth::Logging.log_metric(
          :mfa_authentication_complete,
          value: 1,
          unit: :count,
          account_id: account_id,
          correlation_id: correlation_id,
        )

        # Recent full re-authentication (#4410). The second factor just
        # completed on top of the primary credential from after_login, so
        # this is the completion of a full local ceremony — EXCEPT when the
        # primary was not an explicit local credential: a magic link
        # (email_auth) or an SSO callback (omniauth) is not local proof, and a
        # session minted by a path that never fires after_login (the
        # autologins, which call login_session directly) has no auth_method
        # at all. An allowlist of local primaries refuses all of those; a
        # denylist would turn an unknown primary + OTP into a false full
        # proof. (Rodauth's remember feature is not enabled, so there is no
        # remember restoration to consider here; remember-me extends the
        # session itself, Onetime::Session::RememberMe, lib/onetime/session/remember_me.rb.)
        primary_auth = session['auth_method']
        if Onetime::Session::RecentReauth::LOCAL_PRIMARIES.include?(primary_auth)
          Onetime::Session::RecentReauth.record(
            session,
            request.env,
            account_id: account_id,
            methods: (respond_to?(:authenticated_by) ? Array(authenticated_by) : [primary_auth].compact),
          )
        end

        # Write the healing FALSE over the hand-off flag.
        #
        # STRING key deliberately (#3854): it is the key PrepareMfaSession wrote,
        # and BaseSessionAuthStrategy enforces MFA by reading
        # session['awaiting_mfa'] — a symbol :awaiting_mfa would silently never
        # match. SyncSession above already deletes both key forms, but it runs
        # inside safe_execute and swallows errors, so on a sync failure this line
        # is the only remaining clear and it must target the string key or the
        # user stays locked in the awaiting-MFA state after completing MFA.
        #
        # FALSE rather than a delete (#3858): this is not parked state — the
        # sidecar commit treats a falsy awaiting_mfa as a DELETE
        # (absent_when_falsy), so on success this request converges the field to
        # absent everywhere. The write is load-bearing for exactly one failure
        # case: if this request's sidecar commit FAILS, the DEL of the stale
        # sidecar awaiting_mfa=true is lost with it — but write_session's rescue
        # keeps this false in the BLOB, where blob-wins outranks the stale true
        # on the next read and the next healthy commit heals it. A deletion here
        # could not win that conflict: the blob would carry nothing, and the
        # stale true would re-merge (and re-commit with a fresh TTL) on every
        # request — an authenticated session locked out of every gated route
        # indefinitely.
        session['awaiting_mfa'] = false

        # Remember me, when the password step asked for it
        # (features/remember_me.rb). The 30 days run from here.
        remember_me_after_two_factor if respond_to?(:remember_me_after_two_factor)

        # Clean up correlation ID after successful completion
        session.delete(:auth_correlation_id)

        # Billing redirect: add plan selection to JSON response (issue #3275).
        # Billing.configure defines add_billing_redirect_to_response via auth_class_eval,
        # so the method is only available when billing is enabled. Check respond_to?
        # to avoid NoMethodError when billing is disabled (self-hosted).
        if json_request? && respond_to?(:add_billing_redirect_to_response)
          add_billing_redirect_to_response
        end
      end

      configure_setup_session_renewal(auth)
    end

    # ==========================================================================
    # HELPERS: Session id at second-factor setup (#4466, RISK-2026-09-19-02)
    # ==========================================================================
    #
    # Setting up the first second factor on a session that is not yet
    # two-factor authenticated makes it one: Rodauth's otp-setup and
    # webauthn-setup routes call two_factor_update_session(type), which
    # appends the factor to authenticated_by and marks the session as
    # using two-factor authentication, inside the setup transaction. The
    # session then passes Rodauth's require_two_factor_authenticated gates
    # (otp-disable, recovery-codes, webauthn-remove). That is a gain in
    # capability, so the id is renewed the way the second factor at
    # sign-in renews it (after_two_factor_authentication above): a copy of
    # the earlier id is signed out rather than upgraded.
    #
    # The owning hooks call these: before_otp_setup and after_otp_setup in
    # hooks/mfa.rb, before_webauthn_setup and after_webauthn_setup in
    # hooks/webauthn.rb. A setup on a session that is already two-factor
    # authenticated (a second passkey, TOTP after a passkey) does not mark
    # the session and does not renew the id.
    #
    # FAILURE: the setup is refused. The marks Rodauth just added are taken
    # off the session, and Onetime::Session::Rotation::Incomplete propagates
    # out of the setup transaction, which rolls back the new factor (and
    # the recovery codes added with it). Nothing else in the session is
    # removed: the user stays signed in as before the setup, unless the old
    # id was marked ended but not re-keyed, which signs it out. The error
    # reaches the router's error handler before the after_*_setup hooks do
    # anything else, so no "MFA enabled" email is sent for a setup that was
    # rolled back.
    def self.configure_setup_session_renewal(auth)
      # rubocop:disable Lint/NestedMethodDefinition -- auth_class_eval evaluates in Auth class context
      auth.auth_class_eval do
        # Called from before_*_setup, inside the setup transaction and before
        # Rodauth decides whether to mark the session (the same
        # two_factor_authenticated? test, in the same request).
        #
        # The accounts row is locked until the commit, as a sign-in locks it
        # (before_login, hooks/login.rb). A sign-in that came first has
        # committed its session row by now, and Rodauth's active_sessions
        # deletes it after the setup of a first factor. One that comes later
        # waits, and then finds the new factor.
        #
        # Rodauth asks whether this is the first factor before the lock. When
        # the last factor is removed at the same moment, it can still see that
        # one and would leave the other sessions. So it is asked again here, of
        # the database, for the factors that a sign-in asks for.
        def note_two_factor_state_before_setup
          db[accounts_table].where(account_id_column => account_id).lock_style(:no_key_update).get(account_id_column)
          factors                         = Auth::Operations::MfaStateChecker.new(db).check(account_id)
          @two_factor_setup_is_first      = !(respond_to?(:otp_auth_route) && factors.has_otp_secret) &&
                                            !(respond_to?(:webauthn_auth_route) && factors.has_webauthn)
          @two_factor_setup_marks_session = !two_factor_authenticated?
        end

        # Called in after_*_setup. Does nothing with active sessions off, where
        # there is no row to delete.
        def end_other_sessions_after_first_factor
          return unless @two_factor_setup_is_first && respond_to?(:remove_all_active_sessions_except_current)

          remove_all_active_sessions_except_current
        end

        # Called first in after_*_setup.
        #
        # @param type [String] the factor Rodauth added: 'totp' or 'webauthn'
        # @raise [Onetime::Session::Rotation::Incomplete] when the old id could
        #   not be ended; the setup transaction rolls back
        def renew_session_id_after_factor_setup(type)
          return unless @two_factor_setup_marks_session

          rotation = Onetime::Session::Rotation.rotate!(session)
          if rotation.nil?
            Auth::Logging.log_auth_event(
              :session_rotation_skipped,
              level: :warn,
              account_id: account_id,
              reason: 'no server-side session id to rotate',
            )
          elsif rotation.complete
            Auth::Logging.log_auth_event(
              :session_rotated,
              level: :info,
              account_id: account_id,
              reason: "#{type}_setup",
              session_handle: Onetime::Session::Ended.handle_for(rotation.new_sid),
              previous_session_handle: Onetime::Session::Ended.handle_for(rotation.old_sid),
            )
          else
            raise Onetime::Session::Rotation::Incomplete,
              "session id rotation incomplete (#{rotation.reason}); #{type} setup refused"
          end
        rescue StandardError => ex
          two_factor_remove_session(type)
          remove_session_value(authenticated_webauthn_id_session_key) if type == 'webauthn'
          Auth::Logging.log_auth_event(
            :session_rotation_FAILED,
            level: :error,
            account_id: account_id,
            error: ex.message,
            error_class: ex.class.name,
            security_warning: "#{type} setup verified but the old session id could not be ended; setup refused",
          )
          raise
        end
      end
      # rubocop:enable Lint/NestedMethodDefinition
    end
  end
end
