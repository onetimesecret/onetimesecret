# apps/web/auth/config/overrides/password_migration.rb
#
# frozen_string_literal: true

#
# Password Migration Override
#
# MECHANISM: method override — `auth.password_match?`,
# `auth.modifications_require_password?` and
# `auth.change_password_requires_password?` REPLACE Rodauth's
# implementations (overrides clobber like hooks do: last definition wins).
# It is not a before/after hook, which is why this file lives in
# config/overrides/ rather than config/hooks/.
#
# Enables transparent password migration from Redis (simple auth mode) to
# Rodauth (full auth mode) during login.
#
# When a user logs in and their account exists but has no password hash in
# the Rodauth database, this hook:
# 1. Verifies the password against the Redis Customer record
# 2. If valid, creates a new Rodauth password hash (argon2)
# 3. Returns true to allow login to proceed
#
# The password in Redis also counts where Rodauth asks whether an account has
# to confirm its password before a change (modifications_require_password?).
#
# This allows gradual, zero-downtime migration from simple to full auth mode.
# After successful migration, subsequent logins use Rodauth directly.
#
# The hook only activates when:
# - An account exists in accounts table
# - No password hash exists in account_password_hashes
# - A Customer with passphrase exists in Redis
#

module Auth::Config::Overrides
  module PasswordMigration
    def self.configure(auth)
      #
      # Override: password_match?
      #
      # Rodauth calls this to verify passwords during login. We intercept
      # to check for password migration scenarios.
      #
      auth.password_match? do |password|
        # Check if a password hash exists in Rodauth
        has_rodauth_password = begin
          # get_password_hash returns the hash if it exists, nil otherwise
          !get_password_hash.nil?
        rescue StandardError => ex
          Auth::Logging.log_auth_event(
            :password_hash_check_error,
            level: :error,
            email: OT::Utils.obscure_email(account[:email]),
            account_id: account_id,
            error: ex.message,
            backtrace: ex.backtrace&.first(10),
          )
          false
        end

        if has_rodauth_password
          # Normal Rodauth password verification (argon2)
          super(password)
        else
          # No Rodauth password - attempt migration from Redis
          migrate_password_from_redis(password)
        end
      end

      #
      # Override: modifications_require_password?
      #
      # SECURITY: an account that HAS a password must confirm it for
      # change-login and close-account, and, through
      # two_factor_modifications_require_password? (which asks this method),
      # for otp-setup, otp-disable, recovery-codes, webauthn-setup and
      # webauthn-remove.
      # Accounts without a password (SSO-only: none in
      # account_password_hashes AND none in Redis; the accounts table has no
      # password column) are exempt because they CANNOT satisfy a password
      # gate; a hard `true` here would make account management impossible for
      # them. change-password does not go by this: see the next override.
      #
      # Rodauth's own default is bare has_password?, which reads ONLY
      # account_password_hashes. It cannot see a password that is still in
      # Redis, although password_match? above accepts it. Those users CAN
      # satisfy the gate, so they MUST be asked: exempting them would let a
      # hijacked session close the account, or add or remove a passkey or second
      # factor, with no re-authentication, and
      # someone who signs in by emailed link, SSO or passkey may never do the
      # password sign-in that writes the Rodauth hash.
      #
      # Set here, next to the override that makes such a password count, and
      # not in a feature module: every full-mode install can have these
      # accounts, whichever features it has on.
      auth.modifications_require_password? { password_modification_challengeable? }

      #
      # Override: change_password_requires_password?
      #
      # SECURITY: change-password asks EVERY account for the current password,
      # so an account that has none cannot use it. Its first password would
      # otherwise rest on the session alone, and a password outlives the
      # session and is what other checks ask for as proof of the person (the
      # colonel step-up, /auth/reauth, an email change). Such an account sets
      # its first password with the link that reset-password-request mails, as
      # Settings -> Security already has it do.
      #
      # An internal request (Auth::Config.change_password) is not asked:
      # Rodauth answers false for those, and the caller has checked the
      # password (AccountAPI::Logic::Account::UpdatePassword).
      auth.change_password_requires_password? true
    end

    # Instance methods included into Rodauth::Auth at file load time
    module InstanceMethods
      # Can this account be challenged for a password? True when a Rodauth
      # argon2 hash exists (has_password?) or when a legacy password is still
      # in Redis awaiting migration. The Redis probe is the one that the
      # SSO-linking interstitial uses. It fails CLOSED here: an outage must
      # not read as "no password".
      #
      # @return [Boolean]
      def password_modification_challengeable?
        return true if has_password?

        acct  = account || account_from_session
        email = acct && acct[:email]
        return false unless email

        Auth::Config::Hooks::OmniAuth.account_has_challengeable_password?(
          db[password_hash_table].where(password_hash_id_column => acct[account_id_column]),
          OT::Utils.normalize_email(email),
          'password_modification_gate',
          error_result: true,
        )
      end

      # Refuses a new passkey that nothing vouches for, for the site operator,
      # once the admin session has ended (Onetime::AdminReach). An account with
      # a password was asked for it. One without has nothing to be asked for,
      # and the passkey would start a new admin session. It signs in again
      # first.
      #
      # @raise [Onetime::Forbidden] and the transaction rolls back
      def refuse_setup_past_admin_session!
        return unless Onetime::AdminReach.session_expired?
        return if password_modification_challengeable?
        return unless Auth::Config::Hooks::Account.resolve_customer(account)&.role.to_s == 'colonel'

        raise Onetime::Forbidden, 'The admin session of this account has ended. Sign in again, then try again.'
      end

      private

      # Attempts to migrate password from Redis Customer to Rodauth.
      #
      # @param password [String] The plaintext password from login form
      # @return [Boolean] true if password verified and migration succeeded
      def migrate_password_from_redis(password)
        email = account[:email]

        Auth::Logging.log_auth_event(
          :password_migration_attempt,
          level: :info,
          email: OT::Utils.obscure_email(email),
          account_id: account_id,
        )

        # Verify password against Redis Customer
        result = Auth::Operations::MigratePasswordFromRedis.new(
          email: email,
          password: password,
          external_id: account[:external_id],
        ).call

        unless result.success?
          Auth::Logging.log_auth_event(
            :password_migration_failed,
            level: :info,
            email: OT::Utils.obscure_email(email),
            account_id: account_id,
            reason: result.reason,
          )
          return false
        end

        # Password verified - create Rodauth password hash
        # This uses Rodauth's set_password which creates an argon2 hash
        begin
          set_password(password)

          Auth::Logging.log_auth_event(
            :password_migration_success,
            level: :info,
            email: OT::Utils.obscure_email(email),
            account_id: account_id,
            customer_id: result.customer.custid,
          )

          true
        rescue StandardError => ex
          Auth::Logging.log_auth_event(
            :password_migration_error,
            level: :error,
            email: OT::Utils.obscure_email(email),
            account_id: account_id,
            error: ex.message,
            backtrace: ex.backtrace&.first(10),
          )
          false
        end
      end
    end
  end
end

# Register instance methods with Rodauth
Rodauth::Auth.include(Auth::Config::Overrides::PasswordMigration::InstanceMethods)
