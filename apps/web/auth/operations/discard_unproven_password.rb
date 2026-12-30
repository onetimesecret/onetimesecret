# apps/web/auth/operations/discard_unproven_password.rb
#
# frozen_string_literal: true

# Also loaded outside the auth app's autoloader (CLI, colonel API).
require 'auth/account_statuses'

module Auth
  module Operations
    # Removes the password an account had before its address was proven.
    #
    # Whoever chose it did so without proving the address, and nothing on the
    # account says who that was. The owner can choose a new one through the
    # password reset, which is mailed to the address.
    #
    # Called by the verifications that do not set a password themselves:
    #   - the emailed link redeemed with a passkey (after_verify_account,
    #     config/hooks/account.rb)
    #   - an SSO sign-in (DiscardUnprovenCredentials)
    #   - an operator (SetCustomerVerification, discard_sign_up_password:),
    #     for a pending sign-up only (.pending_sign_ups)
    # and by Customers::ClearPendingPasswords, which verifies nothing.
    #
    # The emailed link redeemed with a new password replaces the old one, and
    # must not call this: it would remove the password just chosen.
    #
    # Call it inside the transaction that verifies the account. It raises on
    # failure, and the account then stays unverified. The Redis writes do not
    # roll back, which leaves an unverified account without a password.
    class DiscardUnprovenPassword
      def self.call(**) = new(**).call

      # The accounts of a dataset that someone signed up for and whose emailed
      # link was not redeemed: Unverified, with a verification key. Only a
      # sign-up makes a key, and redeeming the link deletes it. So this leaves
      # out an account made by `bin/ots customers create --no-verified`, whose
      # password an operator chose, and one that was un-verified after its
      # owner had verified it.
      #
      # It cannot leave out a sign-up that an operator verified and that became
      # unverified again (an operator un-verified it or changed its address),
      # because the first of the two leaves the key in place. A password its
      # owner has chosen since is then taken for one of a pending sign-up.
      #
      # @param accounts [Sequel::Dataset] over the accounts table
      # @return [Sequel::Dataset]
      def self.pending_sign_ups(accounts)
        accounts
          .where(status_id: AccountStatuses::UNVERIFIED)
          .where(id: accounts.db[:account_verification_keys].select(:id))
      end

      # @param db [Sequel::Database] the auth database
      # @param account [Hash] the accounts row being verified
      # @param customer [Onetime::Customer, nil] its customer record
      def initialize(db:, account:, customer:)
        @db       = db
        @account  = account
        @customer = customer
      end

      # The login route accepts the passphrase of the customer it finds by
      # address when the accounts row has no hash and names that customer or
      # none (MigratePasswordFromRedis), so that record is cleared as
      # well, should it differ from the linked one.
      #
      # @return [Boolean] whether there was a password, in either store
      def call
        removed = @db[:account_password_hashes].where(id: @account[:id]).delete.positive?

        by_email = Onetime::Customer.find_by_email(@account[:email])
        [@customer, by_email].compact.uniq(&:objid).each do |customer|
          removed ||= customer.has_passphrase?

          customer.remove_field(:passphrase)
          customer.remove_field(:passphrase_encryption)
          customer.passphrase            = nil
          customer.passphrase_encryption = nil
        end
        removed
      end
    end
  end
end
