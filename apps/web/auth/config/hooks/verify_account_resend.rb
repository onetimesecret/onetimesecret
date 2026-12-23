# apps/web/auth/config/hooks/verify_account_resend.rb
#
# frozen_string_literal: true

require 'onetime/security/no_client_ip'
require 'onetime/security/reset_request_rate_limiter'

#
# Verify-Account-Resend Preflight (rate limiting, review finding G26-C3)
#
# SOLE OWNER of the before_verify_account_resend_route hook (hooks do not
# chain, see config/hooks.rb).
#
# The SPA asks for a new verification link through POST
# /api/account/resend-verification-email, whose logic class charges
# Onetime::Security::ResetRequestRateLimiter under its :verification_resend
# scope. This is the other door to the same resend: Rodauth's own route is
# mounted at /auth and can be called directly. Both charge one allowance, per
# client IP and per submitted login, before any account lookup, so a client
# cannot try address after address on either.
#
# INTERNAL REQUESTS are skipped: the API endpoint reaches this route through
# Auth::Config.verify_account_resend and has already charged the request.
# respond_to? takes include_all because internal_request? is private.
#
# CLIENT IP and ENUMERATION SAFETY: as in hooks/reset_password_request.rb. The
# limiter reads the client IP and the submitted text only, so a 429 says
# nothing about the account. POST-only for the same reason as there.
#
module Auth::Config::Hooks
  module VerifyAccountResend
    # Called at the end of config.rb: the hook exists only with
    # :verify_account, which more than one feature can enable.
    def self.configure(auth)
      auth_class = auth.instance_variable_get(:@auth)
      return unless auth_class&.features&.include?(:verify_account)

      auth.auth_class_eval do
        include Onetime::Security::ResetRequestRateLimiter
      end

      auth.before_verify_account_resend_route do
        next if respond_to?(:internal_request?, true) && internal_request?
        next unless request.post?

        enforce_verification_resend_rate_limit!(
          Onetime::Security::NoClientIp.request_subject(request),
          param_or_nil(login_param),
        )
      end
    end
  end
end
