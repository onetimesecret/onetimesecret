# apps/web/auth/config/features/lockout.rb
#
# frozen_string_literal: true

module Auth::Config::Features
  # Brute force lockout protection.
  #
  # ENV: AUTH_LOCKOUT_ENABLED (default: enabled, set to 'false' to disable)
  #
  module Lockout
    def self.configure(auth)
      auth.enable :lockout

      # Lockout settings (brute force protection)
      auth.max_invalid_logins 5
      # auth.lockout_expiration_default 3600  # 1 hour

      # Redeeming an unlock key lifts the lockout and signs nobody in. Stated
      # here because Rodauth defaults unlock_account_autologin? to true and
      # unlock_account_requires_password? to false (rodauth 2.51.0
      # lockout.rb), so the emailed key alone would open a session: without
      # the passkey on an account that has no other credential, and without
      # the permitted method on a host restricted to one (Auth::RestrictTo
      # leaves both unlock routes ungated). An autologin also skips
      # after_login, so that session would reach Rodauth's login-required
      # routes (Auth::SessionRecheck, "Autologin sessions") on the strength of
      # a mailbox. After the unlock the account holder signs in the usual way.
      auth.unlock_account_autologin? false
    end
  end
end
