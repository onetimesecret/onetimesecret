# apps/web/auth/operations/discard_unproven_password.rb
#
# frozen_string_literal: true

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
    #
    # The emailed link redeemed with a new password replaces the old one, and
    # must not call this: it would remove the password just chosen. Not called
    # for a verification by an operator either: an account an operator created
    # with a password signs in with it afterwards.
    #
    # Call it inside the transaction that verifies the account. It raises on
    # failure, and the account then stays unverified. The Redis writes do not
    # roll back, which leaves an unverified account without a password.
    class DiscardUnprovenPassword
      def self.call(**) = new(**).call

      # @param db [Sequel::Database] the auth database
      # @param account [Hash] the accounts row being verified
      # @param customer [Onetime::Customer, nil] its customer record
      def initialize(db:, account:, customer:)
        @db       = db
        @account  = account
        @customer = customer
      end

      # The login route accepts the passphrase of the customer it finds by
      # address when the accounts row has no hash
      # (MigratePasswordFromRedis#find_customer), so that record is cleared as
      # well, should it differ from the linked one.
      def call
        @db[:account_password_hashes].where(id: @account[:id]).delete

        by_email = Onetime::Customer.find_by_email(@account[:email])
        [@customer, by_email].compact.uniq(&:objid).each do |customer|
          customer.remove_field(:passphrase)
          customer.remove_field(:passphrase_encryption)
          customer.passphrase            = nil
          customer.passphrase_encryption = nil
        end
        nil
      end
    end
  end
end
