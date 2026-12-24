# apps/web/auth/operations/destroy_customer_record.rb
#
# frozen_string_literal: true

#
# Deletes a Customer record. The single delete primitive for the customer
# domain, used by:
#   - account closure (passes the Rodauth `account:` hash)
#   - admin purge: the colonel endpoint, `bin/ots customers purge` and the
#     `customers purge-inactive` sweep
#     (pass a pre-resolved `customer:`, wrapped by Auth::Operations::Customers::Purge
#     which adds the admin audit event)
#
# It performs no audit itself — auditing is an admin-context concern layered on
# top by Customers::Purge, so the plain account-closure path stays audit-free.
#
# Log tag `[delete-customer]` is kept as a stable operational identifier
# (correlates current and historical activity; renaming this class must not
# silently invalidate saved searches, dashboards, alerts, or runbooks). It
# intentionally does not track the class name.
#

module Auth
  module Operations
    class DestroyCustomerRecord
      # Redis sub-keys that make up a customer, for the raw-key delete path used
      # when purging directly against a foreign Redis (e.g. a pre-migration db via
      # `--redis-url`) where Familia models and their indexes are not available.
      # Owned here so there is one authoritative list (folded from the former CLI
      # copy in customers/purge_inactive_command.rb).
      CUSTOMER_SUB_KEYS = %w[object metadata receipts reset_secret
                             pending_email_change pending_email_delivery_status email_change_generation
                             feature_flags].freeze

      # @param account [Hash, nil] Rodauth account hash containing :external_id
      #   (account-closure path)
      # @param customer [Onetime::Customer, nil] a pre-resolved customer to delete
      #   (admin purge path). Takes precedence over account.
      # @param unless_verified [Boolean] delete the record only while the stored
      #   one is not verified, read in the same atomic step
      #   (Customer#destroy_unless_verified!)
      def initialize(account: nil, customer: nil, unless_verified: false)
        @account         = account
        @customer        = customer
        @unless_verified = unless_verified
      end

      # Executes the customer deletion.
      # @return [Boolean] true if a customer was deleted, false if none was
      #   found or unless_verified kept it
      def call
        customer = @customer || find_by_account
        return false unless customer

        delete_customer(customer)
      end

      # Delete a customer's Redis keys directly on the given client, without
      # loading a model or cleaning class-level indexes. Used only for the
      # `--redis-url` foreign-Redis purge path where indexes are being abandoned
      # wholesale. DEL silently ignores missing keys.
      #
      # @param dbclient the Redis/Valkey client to delete against
      # @param objid [String] the customer's objid
      # @return [Integer] number of keys removed
      def self.delete_customer_keys(dbclient, objid)
        keys = CUSTOMER_SUB_KEYS.map { |suffix| "customer:#{objid}:#{suffix}" }
        # Also try the bare key (Familia v1 pattern)
        keys << "customer:#{objid}"
        dbclient.del(*keys)
      end

      private

      # Finds the customer named by the Rodauth account's external_id.
      # @return [Onetime::Customer, nil]
      def find_by_account
        return nil unless @account && @account[:external_id]

        customer = Onetime::Customer.find_by_extid(@account[:external_id])

        if customer.nil?
          OT.info "[delete-customer] Customer not found for extid: #{@account[:external_id]}"
        end

        customer
      end

      # Deletes the customer record.
      # @param customer [Onetime::Customer]
      # @return [Boolean] false when unless_verified kept the record
      def delete_customer(customer)
        custid = customer.custid
        extid  = customer.extid

        if @unless_verified
          unless customer.destroy_unless_verified!
            OT.info "[delete-customer] Kept customer: #{custid} (extid: #{extid}): verified, or changed during every attempt"
            return false
          end
        else
          customer.destroy!
        end

        OT.info "[delete-customer] Deleted customer: #{custid} (extid: #{extid})"
        true
      end
    end
  end
end
