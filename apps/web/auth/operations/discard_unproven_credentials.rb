# apps/web/auth/operations/discard_unproven_credentials.rb
#
# frozen_string_literal: true

require 'onetime/jobs/publisher'
require 'onetime/operations/sessions/revoke_all_for_customer_except_current'
require 'auth/operations/discard_unproven_api_key'

module Auth
  module Operations
    # Removes the password and the API key an account had before its address
    # was proven, cancels an email change that waits for its confirmation, and
    # ends the account's other sessions (review findings G05-V1-5 and G26-C2).
    #
    # Called when an SSO sign-in is what verifies the account: it opens an
    # unverified one (config/features/omniauth.rb), or links a new account to
    # an unverified customer record (config/hooks/omniauth.rb). Whoever chose
    # the password did so without proving the address, and nothing on the
    # account says who that was, so the password goes. The owner can choose a
    # new one through the password reset, which is mailed to the address. The
    # API key and the email change go for the same reason
    # (DiscardUnprovenApiKey, which the emailed link calls as well).
    #
    # NOT removed: passkeys, authenticator and SMS codes, recovery codes, other
    # linked identities and OAuth grants. Each needs a signed-in session of an
    # open account, or the link in the email, so on an account that was
    # un-verified later they are normally its owner's. An account an SSO
    # sign-in created while the provider withheld the verification of the
    # address (Customer#verification_hold) was open before anything was proven,
    # so there they may not be. An SSO sign-in does not verify such an account
    # (omniauth_verify_account?, config/features/omniauth.rb), so it does not
    # get here. One whose hold was not recorded does, and cannot be told apart:
    # created by a release before the field, or its customer record was lost
    # and made again.
    #
    # Not called for a verification by an operator: an account an operator
    # created with a password signs in with it afterwards.
    #
    # Call it inside the transaction that verifies the account. Everything up
    # to the end of the sessions raises on failure, so the verification rolls
    # back with it: the account opens without the old password, or stays
    # unverified, or is not created. The Redis writes do not roll back, which
    # leaves an unverified account or record without a password.
    class DiscardUnprovenCredentials
      include Onetime::LoggerMethods

      def self.call(**) = new(**).call

      # @param db [Sequel::Database] the auth database
      # @param account [Hash] the accounts row being verified
      # @param customer [Onetime::Customer, nil] its customer record
      # @param except_session_id [String, nil] the session that is signing in
      def initialize(db:, account:, customer:, except_session_id: nil)
        @db                = db
        @account           = account
        @customer          = customer
        @except_session_id = except_session_id
      end

      def call
        @db[:account_password_hashes].where(id: @account[:id]).delete
        clear_customer_passwords
        DiscardUnprovenApiKey.call(customer: @customer, email: @account[:email], db: @db)
        end_other_sessions

        auth_logger.info '[discard-unproven-credentials] Password, API key and other sessions removed',
          account_id: @account[:id],
          customer_id: @customer&.extid
        nil
      end

      private

      # The login route accepts the passphrase of the customer it finds by
      # address when the accounts row has no hash
      # (MigratePasswordFromRedis#find_customer), so that record is cleared as
      # well, should it differ from the linked one.
      def clear_customer_passwords
        by_email = Onetime::Customer.find_by_email(@account[:email])
        [@customer, by_email].compact.uniq(&:objid).each do |customer|
          customer.remove_field(:passphrase)
          customer.remove_field(:passphrase_encryption)
          customer.passphrase            = nil
          customer.passphrase_encryption = nil
        end
      end

      # The rows are deleted by account id and not through Rodauth, whose
      # helpers act on the account of the browser session. That can be another
      # account here: the sign-in has not replaced it yet.
      def end_other_sessions
        @db[:account_active_session_keys].where(account_id: @account[:id]).delete
        @db[:account_remember_keys].where(id: @account[:id]).delete
        return unless @customer

        # Sessions up to and including this second are refused from now on,
        # wherever they are stored, so also one from just before that is not
        # tracked. This sign-in, and an SSO sign-in that follows within the
        # second, is stamped later than this (hooks/login.rb).
        @customer.last_password_update!(Familia.now.to_i)

        Onetime::Operations::Sessions::RevokeAllForCustomerExceptCurrent.new(
          customer: @customer,
          except_session_id: @except_session_id,
          scan_untracked: false,
        ).call

        @db.after_commit { enqueue_sweep }
      end

      # Deletes the sessions that are stored without being tracked. The cut-off
      # above already refuses them, so a failure here is logged and no more: the
      # verification has been committed.
      def enqueue_sweep
        Onetime::Jobs::Publisher.enqueue_session_revocation_sweep(
          @customer.extid, except_session_id: @except_session_id
        )
      rescue StandardError => ex
        auth_logger.error '[discard-unproven-credentials] Session sweep not enqueued',
          account_id: @account[:id],
          customer_id: @customer.extid,
          error: ex.message
      end
    end
  end
end
