# apps/api/account/logic/account/resend_verify_account.rb
#
# frozen_string_literal: true

require_relative '../base'
require 'onetime/logic/sso_only_gating'
require 'onetime/security/no_client_ip'
require 'onetime/security/reset_request_rate_limiter'

module AccountAPI::Logic
  module Account
    # Resend the account verification email for an Unverified account.
    #
    # POST /api/account/resend-verification-email   (auth=noauth)
    #
    # ANTI-ENUMERATION CONTRACT:
    #   Returns an IDENTICAL HTTP 200 + identical body ({ sent: true }) for ALL
    #   outcomes:
    #     - nonexistent login
    #     - already-verified account
    #     - unverified, email just (re)sent
    #     - unverified, throttled within verify_account_skip_resend_email_within
    #     - any internal error
    #     - verify_account disabled (no-op)
    #   The ONLY observable difference between outcomes is the SERVER-SIDE audit
    #   log (Auth::Logging.log_auth_event). Never branch the HTTP response on
    #   account state. Two answers are allowed to be something else than 200,
    #   and neither says anything about an account:
    #     - a structurally malformed request (blank/missing login)
    #     - a 429 once the client, or the submitted address, has used up its
    #       allowance (Onetime::Security::ResetRequestRateLimiter, scope
    #       :verification_resend). It is decided from the client IP and the
    #       submitted text only, before any lookup, and must stay that way.
    #   (/api/ paths are CSRF-exempt by design — see
    #   lib/onetime/middleware/security.rb — so CSRF is not enforced here; the
    #   endpoint must work for a cold, sessionless user.)
    #
    # MECHANISM, simple auth mode:
    #   Sends for the accounts that a sign-in sends for (pending, not suspended,
    #   autoverify off), through Logic::Base#send_verification_email, so the
    #   per-address window (Onetime::Security::VerificationEmailWindow) bounds
    #   both paths together. The password is not asked for: signing up again
    #   and asking for a password reset send the same email to the same
    #   address without one.
    #
    # MECHANISM, full auth mode:
    #   Delegates to Rodauth's verify_account feature via internal_request:
    #     Auth::Config.verify_account_resend(login:)
    #   Rodauth internally enforces:
    #     - status_id == 1 (Unverified) gate
    #     - verify_account_skip_resend_email_within (300s) throttle via
    #       account_verification_keys.email_last_sent
    #     - reuse of create_verify_account_email (Welcome) template
    #   Rodauth raises Rodauth::InternalRequestError for every no-op branch
    #   (unknown login, already-verified, throttled); we catch it and still
    #   return the uniform 200.
    class ResendVerifyAccount < AccountAPI::Logic::Base
      include Onetime::LoggerMethods
      include Onetime::Logic::SsoOnlyGating
      include Onetime::Security::ResetRequestRateLimiter

      # Frozen, account-state-independent body. Returned for EVERY outcome.
      # success_data returns a .dup so callers can never mutate the shared body.
      UNIFORM_RESPONSE = { sent: true }.freeze

      def process_params
        # scrub: an invalid byte would raise here, in the constructor, before
        # the request is counted (see ResetPasswordRequest#process_params).
        @login = sanitize_email(params['login'].to_s.scrub(''))
      end

      def raise_concerns
        # NOTE: deliberately NOT calling require_non_sso_only! here. That helper
        # raises Forbidden (403), which would make this anti-enumeration endpoint
        # return a non-uniform response in SSO-only deployments and thereby leak
        # the deployment's auth configuration to an unauthenticated probe. SSO-only
        # mode is instead handled as a uniform no-op in #process (returns
        # { sent: true }), exactly like the verify_account-disabled and
        # non-full-mode cases.
        #
        # First: every request costs the client some of its allowance, and one
        # over it reaches no lookup. Each answer is a sample of how long the
        # request took, and an address that is waiting for its link does more
        # work; the per-address email window does not bound a client that tries
        # many addresses. In every auth mode and configuration, so that the
        # limit does not tell them apart either.
        enforce_verification_resend_rate_limit!(resend_client_ip, @login)

        # A blank login is a client error that reveals neither account
        # existence nor deployment configuration.
        raise_form_error('Email is required', error_type: :invalid) if @login.to_s.empty?
      end

      def process
        obscured = OT::Utils.obscure_email(@login)

        return resend_in_simple_mode(obscured) if simple_mode_resend_available?

        # Uniform no-op for any deployment where there is no email-verification
        # flow to resend through:
        #   - verify_account feature disabled in full mode
        #   - SSO-only mode (password/verify-account management is disabled)
        # Returning the uniform { sent: true } keeps the endpoint both
        # enumeration-safe AND configuration-opaque across every deployment.
        #
        # IMPORTANT: in non-full modes the auth boot chain
        # (apps/web/auth/config.rb) is NOT loaded — the Application Registry
        # rejects `web/auth/` files unless full_enabled? (see
        # lib/onetime/application/registry.rb). That means `Auth::Logging` and
        # `Auth::Config` are UNDEFINED here, so this branch must NOT reference
        # them (doing so raises NameError -> Otto 500, breaking the uniform-200
        # contract on the default 'simple' deployment). log_resend_event guards
        # Auth::Logging with defined?; we never touch Auth::Config in this branch.
        unless verify_account_resend_available?
          log_resend_event(
            :verify_account_resend_noop,
            level: :debug,
            email: obscured,
            reason: resend_unavailable_reason,
          )
          return success_data
        end

        begin
          # internal_request: runs status check, throttle, send_verify_account_email.
          # Raises Rodauth::InternalRequestError on the no-op branches (unknown
          # login, already verified, throttled). Returns normally on a real send.
          Auth::Config.verify_account_resend(login: @login)

          log_resend_event(
            :verify_account_resend_sent,
            level: :info,
            log_metric: true,
            email: obscured,
          )
        rescue Rodauth::InternalRequestError => ex
          # Expected for: unknown login, already-verified, throttled.
          # These are NOT errors from the caller's perspective — log + uniform 200.
          log_resend_event(
            :verify_account_resend_blocked,
            level: :debug,
            email: obscured,
            reason: ex.message,
          )
        rescue StandardError => ex
          # Infrastructure failure (DB, mailer). Still uniform 200 to the client.
          auth_logger.error '[resend-verify-account] resend failed', exception: ex
          log_resend_event(
            :verify_account_resend_error,
            level: :error,
            email: obscured,
            exception: ex.class.name,
          )
        end

        success_data
      end

      # Override Base#success_data: return the frozen uniform body verbatim.
      # Do NOT call super (which would strip :success / rename :custid) — there
      # is no account context here and the body must be byte-identical every
      # call, for every account state.
      def success_data
        UNIFORM_RESPONSE.dup
      end

      private

      # As ResetPasswordRequest#reset_request_client_ip: the masked client IP
      # from the auth strategy, or the shared bucket when there is none.
      def resend_client_ip
        Onetime::Security::NoClientIp.subject_for(strategy_result&.metadata&.[](:ip))
      end

      def simple_mode_resend_available?
        Onetime.auth_config.simple_enabled? && !Onetime.auth_config.sso_only_enabled?
      end

      # The simple-mode counterpart of Auth::Config.verify_account_resend. The
      # conditions are those of a sign-in to a pending account
      # (Core::Logic::Authentication::AuthenticateSession#process).
      def resend_in_simple_mode(obscured)
        customer = Onetime::Customer.find_by_email(@login)

        if resendable?(customer)
          # Not the outcome of the delivery, which is outside this request.
          outcome = send_verification_email(customer: customer)
          event   = outcome == true ? :verify_account_resend_sent : :verify_account_resend_blocked
          log_resend_event(event, level: :info, email: obscured, throttled: outcome == :throttled)
        else
          log_resend_event(:verify_account_resend_blocked, level: :debug, email: obscured, reason: 'not_pending')
        end

        success_data
      rescue StandardError => ex
        auth_logger.error '[resend-verify-account] resend failed', exception: ex
        success_data
      end

      def resendable?(customer)
        return false unless customer&.pending?
        return false if customer.suspended?

        OT.conf.get('site.authentication.autoverify').to_s != 'true'
      end

      # True only when there is a live rodauth verify_account flow to resend
      # through. Folding the SSO-only check in here (rather than raising via
      # require_non_sso_only!) keeps the endpoint's response uniform across every
      # deployment configuration — an unauthenticated probe can never tell full
      # vs simple vs SSO-only vs verify-account-disabled apart.
      def verify_account_resend_available?
        Onetime.auth_config.full_enabled? &&
          Onetime.auth_config.verify_account_loaded? &&
          !Onetime.auth_config.sso_only_enabled?
      end

      # Human-readable reason for the uniform no-op (server-side audit only;
      # never surfaced to the client).
      def resend_unavailable_reason
        return 'sso_only_mode' if Onetime.auth_config.sso_only_enabled?
        return 'full_mode_disabled' unless Onetime.auth_config.full_enabled?

        'verify_account_disabled'
      end

      # Emit a differentiated, server-side-only audit event.
      #
      # Prefers Auth::Logging.log_auth_event (the auth subsystem's structured
      # event logger with metric support), but that constant is ONLY defined
      # when the full-mode auth boot chain (apps/web/auth/config.rb) has loaded.
      # In non-full ('simple'/'disabled') modes the Application Registry never
      # loads `web/auth/` files, so Auth::Logging is undefined; referencing it
      # would raise NameError and produce a 500, breaking the uniform-200
      # contract. We therefore fall back to auth_logger (always available via
      # Onetime::LoggerMethods) with a distinct, greppable "[event]" message.
      def log_resend_event(event, level: :info, log_metric: false, **payload)
        if defined?(Auth::Logging)
          Auth::Logging.log_auth_event(event, level: level, log_metric: log_metric, **payload)
        else
          auth_logger.public_send(level, "[#{event}]", **payload)
        end
      end
    end
  end
end
