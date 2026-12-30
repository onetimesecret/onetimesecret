# apps/web/auth/operations/disable_mfa.rb
#
# frozen_string_literal: true

#
# Disables multi-factor authentication for a customer account.
# This operation removes all MFA setup including OTP keys and recovery codes.
#
# SECURITY NOTE: This should ONLY be used in console sessions for account
# recovery purposes, never exposed via API endpoints or web routes.
#
# Usage in console:
#   Auth::Operations::DisableMfa.new(email: 'user@example.com').call
#
# Or via the convenience class method:
#   Auth::Operations::DisableMfa.call(email: 'user@example.com')
#

module Auth
  module Operations
    class DisableMfa
      # @param email [String] The customer's email address
      # @param db [Sequel::Database] The database connection (optional)
      def initialize(email:, db: nil)
        @email = email
        @db    = db || Auth::Database.connection
      end

      # Executes the MFA disable operation
      # @return [Boolean] true if MFA was disabled, false otherwise
      def call
        return false unless validate_customer
        return false unless validate_account
        return false unless remove_second_factor

        log_success
        notify_customer
        true
      rescue StandardError => ex
        log_error(ex)
        false
      end

      # Convenience class method for direct calls
      # Forwards all arguments to new instance
      # @return [Boolean] true if MFA was disabled
      def self.call(*, **)
        new(*, **).call
      end

      private

      # Best-effort security notification that MFA was disabled via the console
      # recovery path. Uses the :sync fallback so the alert is actually
      # attempted before a one-shot console script exits, but a delivery
      # failure must not fail (or raise out of) the recovery operation.
      def notify_customer
        # Blank ("") locales are truthy and slip past a bare `||`; treat as missing.
        email_locale = @customer.respond_to?(:locale) ? @customer.locale : nil
        email_locale = OT.default_locale if email_locale.to_s.strip.empty?
        Onetime::Jobs::Publisher.enqueue_email(
          :mfa_disabled,
          {
            email_address: @email,
            disabled_at: Time.now.utc.iso8601,
            locale: email_locale,
          },
          fallback: :sync,
        )
      rescue StandardError => ex
        OT.auth_logger.error '[disable-mfa] Failed to send MFA-disabled email',
          { email: OT::Utils.obscure_email(@email), error: ex.message }
      end

      # Validates that the customer exists
      # @return [Boolean]
      def validate_customer
        @customer = Onetime::Customer.find_by_email(@email)

        unless @customer
          OT.auth_logger.info "❌ Customer not found: #{@email}"
          return false
        end

        true
      end

      # Validates that an active Rodauth account exists
      # @return [Boolean]
      def validate_account
        @account = @db[:accounts].where(email: @email, status_id: 2).first

        unless @account
          OT.auth_logger.info "❌ Active account not found for: #{@email}"
          return false
        end

        @account_id = @account[:id]
        true
      end

      # Removes the authenticator and the recovery codes together. The accounts
      # row is locked first, so that a request for new recovery codes at the
      # same moment (before_add_recovery_codes, config/hooks/mfa.rb) leaves no
      # codes behind: it ends before this, or it finds the authenticator gone.
      # @return [Boolean] false when there was nothing to remove
      def remove_second_factor
        @db.transaction do
          @db[:accounts].where(id: @account_id).for_update.get(:id)
          next false unless mfa_enabled?

          disable_otp_authentication
          disable_recovery_codes
          true
        end
      end

      # Checks if MFA is enabled for this account
      # @return [Boolean]
      def mfa_enabled?
        @otp_key_exists       = @db[:account_otp_keys].where(id: @account_id).any?
        @recovery_codes_exist = @db[:account_recovery_codes].where(id: @account_id).any?

        unless @otp_key_exists || @recovery_codes_exist
          OT.auth_logger.info "ℹ️  No MFA setup found for: #{@email}"
          return false
        end

        true
      end

      # Removes OTP keys from the database
      def disable_otp_authentication
        return unless @otp_key_exists

        @db[:account_otp_keys].where(id: @account_id).delete
        OT.auth_logger.info "✅ Removed OTP key for: #{@email}"
      end

      # Removes all recovery codes from the database
      def disable_recovery_codes
        return unless @recovery_codes_exist

        codes_removed = @db[:account_recovery_codes].where(id: @account_id).delete
        OT.auth_logger.info "✅ Removed #{codes_removed} recovery code(s) for: #{@email}"
      end

      # Logs successful operation
      def log_success
        OT.auth_logger.info "✅ MFA successfully disabled for: #{@email}"
        OT.auth_logger.info '⚠️  User should re-enable MFA from account settings after login'

        OT.auth_logger.info '[disable-mfa] MFA disabled for account',
          {
            email: OT::Utils.obscure_email(@email),
            id: @account_id,
            customer_id: @customer.custid,
          }
      end

      # Logs error information
      # @param error [Exception]
      def log_error(error)
        OT.auth_logger.info "❌ Error disabling MFA: #{error.message}"
        OT.auth_logger.info error.backtrace.first(5).join("\n")

        OT.auth_logger.error '[disable-mfa] Failed to disable MFA',
          {
            email: OT::Utils.obscure_email(@email),
            error: error.message,
          }
      end
    end
  end
end
