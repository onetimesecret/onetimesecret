# apps/web/auth/credential_failure_code.rb
#
# frozen_string_literal: true

#
# The one seam between Rodauth's error reasons and the stable failure codes
# (#4469; vocabulary in Onetime::Session::FailureCode).
#
# Rodauth renders its own JSON error body and offers no hook into it, but it
# names every error it throws: `set_error_reason(reason)` runs first in
# `throw_error_reason` and `set_response_error_reason_status`, immediately
# before the response is finalized, on every route it serves. The override in
# config/overrides/failure_code.rb calls .record from that method, and the
# Rack middleware (Onetime::Middleware::SessionFailureCode) renders whatever
# reason is left in the env onto the 401. One seam, no per-route edits, and a
# new Rodauth feature's rejections are covered the day it is enabled.
#
# WHERE THIS LIVES. Like restrict_to.rb: a plain module with no boot chain,
# so its unit spec (apps/web/auth/spec/unit/credential_failure_code_spec.rb)
# and the route coverage spec can read the table without configuring Rodauth.
# config/overrides/failure_code.rb is the thin wiring.
#
# THREE OUTCOMES for a Rodauth reason:
#
#   credential   The reason names a credential the request presented and
#                Rodauth rejected. Stashed, replacing the router's anonymous
#                stash (a failed login is answered as a credential refusal,
#                not as "no session"). The code is deliberately coarser than
#                Rodauth's field error: `no matching login` and `invalid
#                password` are one `invalid_credentials`, so the code adds no
#                enumeration surface the message did not already have.
#   session      `login_required` is Rodauth refusing a login-required route
#                to a request it does not consider logged in. The router
#                already stashed why (session_missing / not_authenticated)
#                before r.rodauth, so the stash stands.
#                `two_factor_need_authentication` is Rodauth refusing a route
#                to a session that has presented only its first factor: the
#                evaluator's `awaiting_mfa`, stashed here.
#   none         Every other reason: a key that did not resolve, a malformed
#                parameter, a duplicate, a policy refusal. Whatever the
#                router stashed is withdrawn so the response, if it is a
#                401, stays uncoded: it is not about the session and not
#                about a credential.
#
# Rodauth answers a locked-out account (`account_locked_out`) and an
# unverified one (`unverified_account`) with 403 (`lockout_error_status`,
# `unopen_account_error_status`) and a message of its own on the same login
# path. Both are credential refusals and are coded; the middleware renders a
# credential-scope pair onto a 403 as well as a 401, and a session reason
# onto a 401 only.
#
# ONE MORE OUTPUT, apart from the codes: BODY_REASONS lists the Rodauth
# reasons the JSON error body also names, under `reason`. Such a response
# stays uncoded (the "none" outcome above still applies to it).
#

require 'onetime/session/failure_code'

module Auth
  module CredentialFailureCode
    # Rodauth reasons that are a rejected credential, and the code each one
    # is answered with.
    CREDENTIAL_REASONS = {
      # POST /auth/login, and the unlock request: the login matched no open
      # account. The email-auth request and the verification resend raise it
      # only for internal requests; over HTTP they answer a miss like a send
      # (config/overrides/login_request_enumeration.rb).
      no_matching_login: :invalid_credentials,
      # The password: on login, on unlock, and on every password confirmation
      # an account route asks for (change password, change login, close
      # account, OTP setup and disable, passkey setup and removal).
      invalid_password: :invalid_credentials,
      # The current password on change-password, which Rodauth names apart
      # (change_password.rb:39) but answers with the same 401.
      invalid_previous_password: :invalid_credentials,
      # Second factors during a login or a step-up.
      invalid_otp_auth_code: :invalid_credentials,
      invalid_recovery_code: :invalid_credentials,
      # A passkey assertion that failed verification (401). Rodauth reuses
      # the reason for a malformed assertion too, but answers that with
      # `invalid_field_error_status` (422), which the middleware leaves alone.
      invalid_webauthn_auth_param: :invalid_credentials,
      # A passwordless passkey login whose authenticator did not verify the
      # user (no PIN or biometric; hooks/webauthn.rb). The signature was
      # valid, but the key alone is one factor, so it is a rejected
      # credential for this route (401).
      webauthn_user_verification_required: :invalid_credentials,
      # 403s. Rodauth already tells these apart from a wrong password by
      # message, so a matching code is no new disclosure.
      account_locked_out: :account_locked,
      unverified_account: :account_unverified,
    }.freeze

    # Rodauth reasons that are a refusal of the SESSION, and the evaluator
    # reason each one corresponds to. nil keeps what the router stashed.
    SESSION_REASONS = {
      login_required: nil,
      two_factor_need_authentication: :awaiting_mfa,
    }.freeze

    # Rodauth reasons the JSON error body names under `reason`, verbatim,
    # beside the message. For a failure the page has to tell apart from
    # another one the same route answers with the same message. A reason
    # belongs here only if naming it tells the client nothing the response
    # does not already show, and never if it has a code in the tables above
    # (those are deliberately coarser than Rodauth's reasons).
    BODY_REASONS = [
      # POST /auth/verify-account: the key matches no account awaiting
      # verification. Rodauth answers a wrong key, a used key and a key for
      # an account that is gone with this one reason (email_base.rb
      # account_from_key), and with the message it also uses for a rejected
      # password or passkey on that route ("Unable to verify account"). The
      # verification page needs the difference: another password cannot
      # help, a new link or signing in can. The status already differs (401
      # here, 422 for the password and passkey errors).
      :invalid_verify_account_key,
      # POST /auth/otp-auth: the authenticator code is locked out after
      # `otp_auth_failures_limit` wrong codes. Rodauth answers with 403
      # (`lockout_error_status`) and a lockout message of its own, so the
      # response already says it. The page needs the reason all the same:
      # it reads statuses and reasons, never message text, and this route
      # answers 403 for other refusals too (a session that already passed
      # its second factor, an account with no authenticator). Only the
      # lockout is helped by a recovery code, which the page then points at.
      :otp_locked_out,
      # POST /auth/email-login: the key is good, but this browser did not
      # request the link, so the person has to confirm the account first
      # (config/hooks/email_auth.rb). The page shows the confirm step on it.
      :email_auth_confirmation_required,
      # Any sign-in on a custom domain: the credential was accepted, but the
      # account is not a member of the organization the domain belongs to
      # (ADR-055, config/hooks/login.rb). It is sent only after the
      # credential check, so it tells nothing to a person without the
      # credential. The page shows its own translated text for it.
      :not_a_domain_member,
    ].freeze

    class << self
      # Stash, keep, or withdraw the failure code for a Rodauth error reason.
      #
      # @param env [Hash] the Rack env
      # @param reason [Symbol, nil] the reason Rodauth passed to
      #   set_error_reason
      # @return [Symbol, nil] the reason now stashed
      def record(env, reason)
        key = reason&.to_sym

        if CREDENTIAL_REASONS.key?(key)
          Onetime::Session::FailureCode.stash(env, CREDENTIAL_REASONS.fetch(key))
        elsif SESSION_REASONS.key?(key)
          mapped = SESSION_REASONS.fetch(key)
          Onetime::Session::FailureCode.stash(env, mapped) if mapped
        else
          Onetime::Session::FailureCode.forget(env)
        end

        env.is_a?(Hash) ? env[Onetime::Session::FailureCode::ENV_KEY] : nil
      end

      # The value of `reason` in the JSON error body for a Rodauth error
      # reason, or nil when the body does not name it.
      #
      # @param reason [Symbol, String, nil] the reason Rodauth passed to
      #   set_error_reason
      # @return [String, nil]
      def body_reason(reason)
        key = reason&.to_sym

        BODY_REASONS.include?(key) ? key.to_s : nil
      end
    end
  end
end
