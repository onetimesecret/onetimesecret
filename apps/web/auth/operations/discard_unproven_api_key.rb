# apps/web/auth/operations/discard_unproven_api_key.rb
#
# frozen_string_literal: true

module Auth
  module Operations
    # Removes the API key a customer had before the address was proven, and
    # retires the v3 bearer tokens minted with it (review findings G26-C2 and
    # G26-C4). It also cancels an email change that was requested before and
    # still waits for its confirmation.
    #
    # Basic auth accepts an API key whether or not its customer is verified,
    # and an unverified customer can have one: an operator can make it
    # (bin/ots apitoken), and releases before v0.20 let a customer sign in, and
    # make one, before following the link. Whoever has it did not prove the
    # address. The owner makes a new one in the account settings. The same goes
    # for the email change: its confirmation needs the link mailed to the new
    # address and no sign-in (AccountAPI ConfirmEmailChange).
    #
    # Called by every way in which a person proves the address of an unverified
    # account:
    #   - the emailed link in full auth mode (after_verify_account,
    #     config/hooks/account.rb)
    #   - the emailed link in simple auth mode
    #     (SetCustomerVerification.record_mailbox_proof)
    #   - an SSO sign-in (DiscardUnprovenCredentials)
    #
    # Not called for a verification by an operator, who may have made the key.
    #
    # Call it before the account is recorded as verified, or in the transaction
    # that does so. It raises when the key cannot be removed or the change
    # cannot be cancelled, and the account then stays unverified. The Redis
    # writes do not roll back, which leaves an unverified account without them.
    class DiscardUnprovenApiKey
      include Onetime::LoggerMethods

      def self.call(**) = new(**).call

      # @param customer [Onetime::Customer, nil] the customer being verified
      # @param email [String, nil] the address being proven. Basic auth finds
      #   the customer by address, so the record at this address is cleared as
      #   well, should it differ from the customer.
      # @param db [Sequel::Database, nil] the active verification transaction
      def initialize(customer:, email: nil, db: nil)
        @customer = customer
        @email    = email
        @db       = db
      end

      def call
        by_email = Onetime::Customer.find_by_email(@email) unless @email.to_s.empty?
        [@customer, by_email].compact.uniq(&:objid).each { |customer| discard(customer) }
        nil
      end

      private

      # The stamp retires the bearer tokens minted up to now
      # (Customer#bearer_token_watermark). It does not end any session. It is
      # written without looking for a key first: a call that removed the key
      # and then failed is finished by the next one.
      def discard(customer)
        customer.cancel_email_change_for_credentials!(db: @db)

        had_key = !customer.apitoken.to_s.empty?

        customer.remove_field(:apitoken)
        customer.apitoken             = nil
        customer.last_apitoken_update = customer.next_apitoken_update
        customer.save_fields(:last_apitoken_update, update_expiration: false)
        return unless had_key

        auth_logger.info '[discard-unproven-api-key] API key made before the address was proven removed',
          customer_id: customer.extid
      end
    end
  end
end
