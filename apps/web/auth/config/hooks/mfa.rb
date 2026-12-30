# apps/web/auth/config/hooks/mfa.rb
#
# frozen_string_literal: true

require 'onetime/utils/client_ip'

module Auth::Config::Hooks
  # All Valid Hooks:
  # after_otp_authentication_failure: after OTP authentication failure.
  # after_otp_disable: after OTP authentication has been disabled.
  # after_otp_setup: after OTP authentication has been setup.
  # before_otp_auth_route: before handling an OTP authentication route.
  # before_otp_authentication: before OTP authentication.
  # before_otp_disable: before OTP authentication disabling.
  # before_otp_disable_route: before handling an OTP authentication disable route.
  # before_otp_setup: before OTP authentication setup.
  # before_otp_setup_route: before handling an OTP authentication setup route.
  #
  module MFA
    def self.configure(auth) # rubocop:disable Metrics/PerceivedComplexity
      # ========================================================================
      # HOOK: Before OTP Setup Route
      # ========================================================================
      #
      # This hook logs MFA setup attempts and validates session state.
      #
      # Logging strategy:
      # - GET requests: Log route access for debugging
      # - POST requests: Log setup attempts (with/without OTP code)
      #
      # This provides visibility into:
      # - Initial setup page loads (GET)
      # - Secret generation attempts (POST without OTP code)
      # - Verification attempts (POST with OTP code)
      #
      auth.before_otp_setup_route do
        # ----------------------------------------------------------------
        # Emit Rodauth's authoritative TOTP provisioning URI (issue #3431)
        # ----------------------------------------------------------------
        #
        # By the time this hook body runs, Rodauth's json feature has already
        # executed (via super) its own before_otp_setup_route, which — in the
        # HMAC JSON flow — generates the setup secret and populates the
        # response with:
        #   - otp_setup_param     => otp_user_key (the HMAC'd key the
        #                            authenticator must actually use)
        #   - otp_setup_raw_param => the raw key, used ONLY for the setup
        #                            handshake (NOT a valid TOTP secret)
        #
        # The SPA historically reconstructed the otpauth:// URI itself and, on
        # the HMAC path, encoded the raw key — so scanned codes never matched
        # what the server validates (otp built from otp_user_key), while the
        # manually-displayed otp_setup key worked. We instead emit Rodauth's
        # own otp_provisioning_uri (built from otp_user_key, with the
        # brand-configured otp_issuer and correct digits/period) as the single
        # source of truth, so the frontend can render the QR directly without
        # guessing the secret, issuer, or params.
        #
        # Rebuild the tmp OTP key from the raw secret we just handed the client
        # so otp_provisioning_uri reflects exactly that secret, independent of
        # any later key regeneration in the route body.
        if otp_keys_use_hmac? && (raw_secret = json_response[otp_setup_raw_param])
          otp_tmp_key(raw_secret)
          json_response[:provisioning_uri] = otp_provisioning_uri
        end

        is_post      = request.post?
        has_otp_code = !param_or_nil(otp_auth_param).to_s.empty?
        has_password = !param_or_nil(password_param).to_s.empty?

        # Log setup attempts (POST requests)
        if is_post
          # Determine attempt type based on parameters
          attempt_type = if has_otp_code
                          :verification  # Step 2: Verifying OTP code
                        else
                          :initiation    # Step 1: Generating secret
                        end

          Auth::Logging.log_auth_event(
            :mfa_setup_attempt,
            level: :info,
            log_metric: true,
            account_id: session_value,
            email: account&.[](:email),
            attempt_type: attempt_type,
            has_otp_code: has_otp_code,
            has_password: has_password,
            ip: Onetime::Utils::ClientIp.from_request(request),
            request_method: request.request_method,
          )
        else
          # GET request - just accessing setup page
          Auth::Logging.log_auth_event(
            :mfa_setup_route_start,
            level: :debug,
            account_id: session_value,
            ip: Onetime::Utils::ClientIp.from_request(request),
            request_method: request.request_method,
          )
        end

        # Session validation (debug logging)
        if session_value
          begin
            acct = _account_from_session
            unless acct
              Auth::Logging.log_auth_event(
                :mfa_setup_account_not_found,
                level: :error,
                account_id: session_value,
                message: 'Session has account_id but account not found in database',
              )
            end
          rescue StandardError => ex
            Auth::Logging.log_auth_event(
              :mfa_setup_account_lookup_error,
              level: :error,
              account_id: session_value,
              error: ex.message,
            )
          end
        else
          Auth::Logging.log_auth_event(
            :mfa_setup_missing_session,
            level: :error,
            message: 'No account_id in session during MFA setup',
          )
        end
      end

      # ========================================================================
      # NOTE: after_two_factor_authentication (the completion hook for ANY
      # second factor — OTP, recovery code, or WebAuthn passkey) is owned by
      # Hooks::TwoFactor (hooks/two_factor.rb), NOT this module. This module
      # only loads when AUTH_MFA_ENABLED=true, but webauthn-only deployments
      # (AUTH_WEBAUTHN_ENABLED=true, AUTH_MFA_ENABLED=false) need the
      # completion hook too — see the ownership note in that file.
      # ========================================================================

      # ========================================================================
      # HOOK: After OTP Disable
      # ========================================================================
      auth.after_otp_disable do
        Auth::Logging.log_auth_event(
          :mfa_disabled,
          level: :info,
          log_metric: true,
          account_id: account_id,
          email: account[:email],
          ip: Onetime::Utils::ClientIp.from_request(request),
        )

        # Best-effort security notification that MFA was turned off.
        Onetime::ErrorHandler.safe_execute('mfa_disabled_email', account_id: account_id) do
          recipient = Onetime::Customer.find_by_email(account[:email])
          # Customers default locale to "" (matches Redis string load), which is
          # truthy and would slip past a bare `||`. Treat blank as missing.
          locale    = recipient&.locale
          locale    = OT.default_locale if locale.to_s.strip.empty?
          Onetime::Jobs::Publisher.enqueue_email(
            :mfa_disabled,
            {
              email_address: account[:email],
              disabled_at: Time.now.utc.iso8601,
              locale: locale,
            },
            fallback: :async_thread,
          )
        end
        # Rodauth handles session cleanup automatically
      end

      # ========================================================================
      # HOOK: Before OTP Setup
      # ========================================================================
      #
      # Fires inside the setup transaction, after the password and code have
      # verified. Records whether the session is two-factor authenticated
      # yet, which decides whether after_otp_setup renews the session id
      # (hooks/two_factor.rb, #4466).
      #
      auth.before_otp_setup do
        Auth::Operations::RemoveUnprovenAccess.refuse_overtaken!(db: db, account_id: account_id, env: request.env)
        note_two_factor_state_before_setup
      end

      # ========================================================================
      # HOOK: After OTP Setup
      # ========================================================================
      #
      # This hook runs after successful MFA setup completion.
      # It fires inside the database transaction, ensuring atomicity.
      #
      # At this point:
      # - OTP secret has been validated and stored
      # - Password has been verified
      # - OTP code has been confirmed
      # - Recovery codes have been generated (if auto_add_recovery_codes? true)
      # - Rodauth has marked the session two-factor authenticated, unless it
      #   already was; then the session id is renewed first
      #
      auth.after_otp_setup do
        # First, so a refused setup sends nothing (hooks/two_factor.rb, #4466).
        renew_session_id_after_factor_setup('totp')
        end_other_sessions_after_first_factor

        recovery_codes_count = respond_to?(:recovery_codes) ? recovery_codes.length : 0

        Auth::Logging.log_auth_event(
          :mfa_setup_success,
          level: :info,
          log_metric: true,
          account_id: account_id,
          email: account[:email],
          recovery_codes_generated: recovery_codes_count,
          hmac_enabled: otp_keys_use_hmac?,
        )

        # Include recovery codes in JSON response for user to save
        # Recovery codes are auto-generated by auto_add_recovery_codes? true
        if json_request? && respond_to?(:recovery_codes)
          json_response[:recovery_codes] = recovery_codes
        end

        # Best-effort security notification that MFA was enabled.
        Onetime::ErrorHandler.safe_execute('mfa_enabled_email', account_id: account_id) do
          recipient = Onetime::Customer.find_by_email(account[:email])
          # Customers default locale to "" (matches Redis string load), which is
          # truthy and would slip past a bare `||`. Treat blank as missing.
          locale    = recipient&.locale
          locale    = OT.default_locale if locale.to_s.strip.empty?
          Onetime::Jobs::Publisher.enqueue_email(
            :mfa_enabled,
            {
              email_address: account[:email],
              enabled_at: Time.now.utc.iso8601,
              locale: locale,
            },
            fallback: :async_thread,
          )
        end
      end

      # ========================================================================
      # HOOK: Before OTP Auth Route
      # ========================================================================
      #
      # This hook logs MFA verification attempts before processing.
      # Provides visibility into:
      # - GET requests: Accessing verification page
      # - POST requests: Submitting OTP code for verification
      #
      auth.before_otp_auth_route do
        is_post        = request.post?
        has_otp_code   = !param_or_nil(otp_auth_param).to_s.empty?
        correlation_id = session[:auth_correlation_id]

        if is_post
          # Log verification attempt with timing
          session[:mfa_verification_start] = Onetime.now_in_μs

          Auth::Logging.log_auth_event(
            :mfa_verification_attempt,
            level: :info,
            log_metric: true,
            account_id: session_value,
            email: account&.[](:email),
            has_otp_code: has_otp_code,
            ip: Onetime::Utils::ClientIp.from_request(request),
            correlation_id: correlation_id,
          )
        else
          # GET request - accessing verification page
          Auth::Logging.log_auth_event(
            :mfa_verification_route_start,
            level: :debug,
            account_id: session_value,
            ip: Onetime::Utils::ClientIp.from_request(request),
            correlation_id: correlation_id,
          )
        end
      end

      # ========================================================================
      # HOOK: Before OTP Authentication
      # ========================================================================
      #
      # This hook fires just before validating the OTP code.
      # Use for last-minute checks or enriched logging.
      #
      auth.before_otp_authentication do
        correlation_id = session[:auth_correlation_id]

        Auth::Logging.log_auth_event(
          :mfa_verification_validating,
          level: :debug,
          account_id: account_id,
          correlation_id: correlation_id,
        )
      end

      # ========================================================================
      # HOOK: After OTP Authentication Failure
      # ========================================================================
      #
      # This hook logs failed MFA verification attempts.
      # Captures timing, IP, and increments failure metrics.
      #
      auth.after_otp_authentication_failure do
        correlation_id = session[:auth_correlation_id]

        # Calculate verification duration if we have start time
        duration_ms = if session[:mfa_verification_start]
                       start = session.delete(:mfa_verification_start)
                       ((Onetime.now_in_μs - start) / 1000.0).round(2)
                     end

        Auth::Logging.log_auth_event(
          :mfa_verification_failure,
          level: :warn,
          log_metric: true,
          account_id: account_id,
          email: account[:email],
          ip: Onetime::Utils::ClientIp.from_request(request),
          duration_ms: duration_ms,
          correlation_id: correlation_id,
        )
      end

      # ========================================================================
      # HOOK: Before Recovery Auth
      # ========================================================================
      #
      # This hook logs recovery code authentication attempts.
      # Recovery codes are backup codes used when primary MFA is unavailable.
      #
      auth.before_recovery_auth do
        correlation_id = session[:auth_correlation_id]
        recovery_code  = param_or_nil(recovery_codes_param)

        Auth::Logging.log_auth_event(
          :mfa_recovery_code_attempt,
          level: :info,
          log_metric: true,
          account_id: account_id,
          email: account[:email],
          ip: Onetime::Utils::ClientIp.from_request(request),
          has_recovery_code: !recovery_code.to_s.empty?,
          correlation_id: correlation_id,
        )
      end

      # ========================================================================
      # HOOK: Before Add Recovery Codes
      # ========================================================================
      #
      # Runs when a person asks for new recovery codes, inside the transaction
      # that adds them, and not when a second factor is set up. The old codes
      # end here, so Rodauth then adds a full set. If the new codes cannot be
      # stored, the old ones stay.
      #
      # The accounts row is locked before the second factor is read and any code
      # is removed: without it, two requests at the same moment on PostgreSQL
      # would each add a set and leave both in place. SQLite ignores the clause;
      # its transactions already run one at a time.
      #
      # Rodauth checks the second factor before the transaction, and for a
      # session that has used one it does not read the database. MFA can have
      # been turned off since, here or in another session. Codes for an account
      # without a second factor would make every later sign-in ask for one, so
      # the request is then refused as Rodauth refuses it without a setup.
      #
      auth.before_add_recovery_codes do
        Auth::Operations::RemoveUnprovenAccess.refuse_overtaken!(db: db, account_id: account_id, env: request.env)
        db[accounts_table].where(account_id_column => account_id).for_update.get(account_id_column)

        if otp_key_ds.empty? && !(features.include?(:webauthn) && webauthn_setup?)
          set_redirect_error_status(two_factor_not_setup_error_status)
          set_error_reason :two_factor_not_setup
          set_redirect_error_flash two_factor_not_setup_error_flash
          redirect two_factor_need_setup_redirect
        end

        recovery_codes_remove
        @recovery_codes = nil
      end

      # ========================================================================
      # HOOK: After Add Recovery Codes
      # ========================================================================
      #
      # This hook logs when recovery codes are generated/regenerated.
      # Important for security auditing.
      #
      auth.after_add_recovery_codes do
        codes_count = respond_to?(:recovery_codes) ? recovery_codes.length : 0

        Auth::Logging.log_auth_event(
          :mfa_recovery_codes_generated,
          level: :info,
          log_metric: true,
          account_id: account_id,
          email: account[:email],
          ip: Onetime::Utils::ClientIp.from_request(request),
          codes_count: codes_count,
        )
      end

      # ========================================================================
      # HOOK: Before View Recovery Codes
      # ========================================================================
      #
      # This hook logs when users access their recovery codes.
      # Important for detecting potential account compromise.
      #
      auth.before_view_recovery_codes do
        Auth::Logging.log_auth_event(
          :mfa_recovery_codes_viewed,
          level: :info,
          log_metric: true,
          account_id: account_id,
          email: account[:email],
          ip: Onetime::Utils::ClientIp.from_request(request),
        )
      end
    end
  end
end
