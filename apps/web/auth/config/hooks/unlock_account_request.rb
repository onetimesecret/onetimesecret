# apps/web/auth/config/hooks/unlock_account_request.rb
#
# frozen_string_literal: true

require 'onetime/security/no_client_ip'
require 'onetime/security/reset_request_rate_limiter'

#
# Unlock-Account-Request Preflight (rate limiting)
#
# SOLE OWNER of the before_unlock_account_request_route hook (hooks do not
# chain, see config/hooks.rb). Not to be confused with
# before_unlock_account_request, which fires later, inside the route's
# transaction and only for a locked account.
#
# POST /auth/unlock-account-request mails an unlock link to a locked account.
# Rodauth's resend window (unlock_account_skip_resend_email_within) limits the
# mails per ACCOUNT, not the requests per source, so one client could lock
# account after account and have a mail sent to each. This hook charges
# Onetime::Security::ResetRequestRateLimiter under its :unlock_account_request
# scope, per client IP and per submitted login, BEFORE the route body runs,
# i.e. before Rodauth's account lookup.
#
# KNOWN COST: the per-login tier counts requests from every source, so other
# people's requests can use up the allowance of one address. A person who is
# locked out then waits for the limiter's lockout to end, or an operator clears
# it with kind unlock_account_request_email; see "CLEARING A STUCK LOCKOUT" in
# the limiter's header. The caps are those of the reset-request limiter.
#
# FULL MODE AND LOCKOUT ONLY: the route exists only with the :lockout feature
# (AUTH_LOCKOUT_ENABLED), so config.rb configures this inside the lockout
# block. Simple mode has no unlock route.
#
# CLIENT IP and ENUMERATION SAFETY: as in hooks/reset_password_request.rb. The
# limiter reads the client IP and the submitted text only, so a 429 says
# nothing about the account or its lock state. Unlike that hook, this one does
# not check the request's origin. POST-only for the same reason as there.
#
# INTERNAL REQUESTS are skipped, as in hooks/email_login_request.rb: a
# server-initiated request is not the anonymous volume this limits.
# respond_to? takes include_all because internal_request? is private.
#
module Auth::Config::Hooks
  module UnlockAccountRequest
    def self.configure(auth)
      # The before_unlock_account_request_route configuration method exists
      # only when :lockout is enabled. The guard keeps a misplaced call a no-op.
      auth_class = auth.instance_variable_get(:@auth)
      return unless auth_class&.features&.include?(:lockout)

      auth.auth_class_eval do
        include Onetime::Security::ResetRequestRateLimiter
      end

      auth.before_unlock_account_request_route do
        next if respond_to?(:internal_request?, true) && internal_request?
        next unless request.post?

        enforce_unlock_account_request_rate_limit!(
          Onetime::Security::NoClientIp.request_subject(request),
          param_or_nil(login_param),
        )
      end
    end
  end
end
