# apps/api/v3/logic/secrets.rb
#
# frozen_string_literal: true

# V3 Secret Logic Classes
#
# Inherits from V2 logic but uses JSON-type serialization via V3::Logic::Base.
# Includes all secret operations (create, reveal, receipt, burn).
# No business logic changes needed - only serialization format differs.
#
# @see docs/specs/domain-permissions/domain-permissions.md for domain permission truth tables
#
# Guest route gating is enforced for operations that support anonymous access:
# - ConcealSecret: guest conceal toggle
# - GenerateSecret: guest generate toggle
# - RevealSecret: guest reveal toggle
# - BurnSecret: guest burn toggle
# - ShowSecret: guest show toggle
# - ShowReceipt: guest receipt toggle
# - ShowSecretStatus, ListSecretStatus: guest show toggle (in the V2 classes)

require_relative '../../v2/logic/secrets'
require_relative 'base'
require_relative 'receipt_shape'

module V3
  module Logic
    module Secrets
      # V3 uses modern "receipt" terminology exclusively.
      # This module removes the legacy "metadata" key from V2 responses.
      module ModernResponseFormat
        def success_data
          data = super
          return data unless data.is_a?(Hash)

          # Remove legacy "metadata" key from record (V3 uses "receipt" only)
          if data[:record].is_a?(Hash)
            data[:record].delete(:metadata)
            data[:record].delete('metadata')
          end

          data
        end
      end

      # Conceal a secret (create from user-provided value)
      #
      # @api Store a user-provided secret value and return share metadata
      #   including a secret link for the recipient and a receipt link for
      #   the creator. The secret can only be retrieved once before it is
      #   permanently destroyed.
      class ConcealSecret < V2::Logic::Secrets::ConcealSecret
        prepend ::V3::Logic::ReceiptShape
        include ModernResponseFormat
        include Onetime::Logic::GuestRouteGating

        SCHEMAS = { response: 'concealData', request: 'concealSecret' }.freeze

        def raise_concerns
          require_guest_route_enabled!(:conceal)
          super
        end
      end

      # Generate a secret (create from system-generated value)
      #
      # @api Generate a random secret value using configurable character sets
      #   and length, then return share metadata including a secret link and
      #   a receipt link. The generated value can only be retrieved once.
      class GenerateSecret < V2::Logic::Secrets::GenerateSecret
        prepend ::V3::Logic::ReceiptShape
        include ModernResponseFormat
        include Onetime::Logic::GuestRouteGating

        SCHEMAS = { response: 'concealData', request: 'generateSecret' }.freeze

        def raise_concerns
          require_guest_route_enabled!(:generate)
          super
        end
      end

      # Reveal a secret (decrypt and return value)
      #
      # The owner's reveal notice (secret_revealed) is not sent from here: it
      # goes out from Secret#consume_after_reveal!, which every reveal path in
      # every API version reaches, once per reveal.
      #
      # @api Retrieve and decrypt a secret value. The secret is permanently
      #   destroyed immediately after retrieval and cannot be accessed again.
      #   Requires a passphrase if one was set during creation. The secret
      #   owner is optionally notified when the secret is revealed.
      class RevealSecret < V2::Logic::Secrets::RevealSecret
        include Onetime::Logic::GuestRouteGating

        SCHEMAS = { response: 'secret' }.freeze

        def raise_concerns
          require_guest_route_enabled!(:reveal)
          super
        end
      end

      # Show secret receipt without revealing value
      #
      # @api Return metadata about a secret without revealing its value.
      #   Includes state, expiration details, and whether a passphrase is
      #   required. Records the access as telemetry on the receipt (#3633);
      #   a metadata GET no longer advances the secret's lifecycle state.
      class ShowSecret < V2::Logic::Secrets::ShowSecret
        include Onetime::Logic::GuestRouteGating

        SCHEMAS = { response: 'secret' }.freeze

        def raise_concerns
          require_guest_route_enabled!(:show)
          super
        end
      end

      # Show secret status
      #
      # @api Check the current status of a secret by its identifier.
      #   Returns the secret's state and expiration details, or an
      #   unknown state if the secret does not exist.
      class ShowSecretStatus < V2::Logic::Secrets::ShowSecretStatus
        SCHEMAS = { response: 'secret' }.freeze

        # include ::V3::Logic::Base
      end

      # List secret status for multiple identifiers
      #
      # @api Retrieve the status of multiple secrets in a single request.
      #   Accepts a comma-separated list of secret identifiers and returns
      #   their current state and metadata.
      class ListSecretStatus < V2::Logic::Secrets::ListSecretStatus
        SCHEMAS = { response: 'secretList' }.freeze

        # include ::V3::Logic::Base
      end

      # List user's receipts
      #
      # @api List receipts for the authenticated user's recent secrets.
      #   Returns receipts from the last 30 days, sorted by most recently
      #   updated. Supports scoping by organization or custom domain.
      class ListReceipts < V2::Logic::Secrets::ListReceipts
        prepend ::V3::Logic::ReceiptShape

        SCHEMAS = { response: 'receiptList' }.freeze

        private

        # Normalize the V3 row before it appears in both records and its
        # details group. Leave the stored state and V2 spelling alone.
        def safe_dump_for(receipt)
          record = super
          case record[:state]
          when 'received'
            record[:state] = 'revealed'
          when 'viewed'
            record[:state] = 'previewed'
          end
          record
        end

        # A burn or reveal can finish between the list read and the key
        # check. Re-read only the affected receipts before inferring expiry.
        def serialize_receipts(receipts)
          missing = missing_secret_receipt_ids(receipts)
          return super if missing.empty?

          current = Onetime::Receipt.load_multi(missing.to_a).compact.to_h { |r| [r.identifier, r] }
          receipts.filter_map do |receipt|
            next safe_dump_for(receipt) unless missing.include?(receipt.identifier)

            latest = current[receipt.identifier]
            next unless latest

            record = safe_dump_for(latest)
            if latest.live?
              record.merge!(state: 'expired', is_expired: true, is_destroyed: true, secret_identifier: nil)
            end
            record
          end
        end

        # Match the detail page's missing-secret check in one batch without
        # loading secret values or writing transitions from a list read.
        def missing_secret_receipt_ids(receipts)
          due = receipts.select { |receipt| check_expiry?(receipt) }
          return Set.new if due.empty?

          present = Onetime::Secret.dbclient.pipelined do |pipe|
            due.each { |receipt| pipe.exists?(Onetime::Secret.dbkey(receipt.secret_identifier)) }
          end
          due.zip(present).filter_map { |receipt, exists| receipt.identifier unless exists }.to_set
        end

        def check_expiry?(receipt)
          receipt.live? && receipt.created.to_f.positive? && receipt.secret_ttl.to_i.positive? &&
            receipt.secret_expiration <= now.to_i && !receipt.secret_identifier.to_s.empty?
        end
      end

      # Burn a secret
      #
      # @api Permanently destroy a secret before it has been revealed.
      #   Requires continue set to true to confirm the burn, and a passphrase
      #   if one was set during creation. Returns the receipt. success is true
      #   when this request burned the secret, and false when the secret was
      #   already revealed, burned or expired. For a guest while the guest
      #   receipt route is off, the answer to a burn has success and details
      #   and no record, and a burn of a secret that was already revealed,
      #   burned or expired is refused with 403.
      class BurnSecret < V2::Logic::Secrets::BurnSecret
        prepend ::V3::Logic::ReceiptShape
        include Onetime::Logic::GuestRouteGating

        SCHEMAS = { response: 'burnSecret' }.freeze

        def raise_concerns
          require_guest_route_enabled!(:burn)
          super
        end
      end

      # Show receipt for a secret
      #
      # @api Retrieve a receipt with full details about a secret's lifecycle,
      #   including share and burn URLs, expiration, and current state. On
      #   first access, may include the generated secret value briefly.
      class ShowReceipt < V2::Logic::Secrets::ShowReceipt
        prepend ::V3::Logic::ReceiptShape
        include Onetime::Logic::GuestRouteGating

        SCHEMAS = { response: 'receipt' }.freeze

        def raise_concerns
          require_guest_route_enabled!(:receipt)
          super
        end
      end

      # Show multiple receipts for guest users (batch status check)
      #
      # @api Retrieve multiple receipts in a single request by providing an
      #   array of receipt identifiers. Returns up to 25 receipts per
      #   request. Useful for checking the status of several secrets at once.
      class ShowMultipleReceipts < V2::Logic::Base
        prepend ::V3::Logic::ReceiptShape
        include Onetime::Logic::GuestRouteGating

        SCHEMAS = { response: 'receiptList' }.freeze

        # Maximum receipt identifiers per batch request
        MAX_RECEIPT_IDENTIFIERS_PER_BATCH = 25

        attr_reader :identifiers, :records

        def process_params
          # Accept JSON array of identifiers
          raw          = params['identifiers']
          @identifiers = case raw
                         when Array
                           raw.map { |id| id.to_s.strip.downcase.gsub(/[^a-z0-9]/, '') }
                         when String
                           raw.strip.downcase.gsub(/[^a-z0-9,]/, '').split(',')
                         else
                           []
                         end.compact.reject(&:empty?)
        end

        def raise_concerns
          require_guest_route_enabled!(:receipt)
          return if identifiers.length <= MAX_RECEIPT_IDENTIFIERS_PER_BATCH

          raise_form_error("Too many identifiers (max #{MAX_RECEIPT_IDENTIFIERS_PER_BATCH})")
        end

        def process
          receipt_objects = Onetime::Receipt.load_multi(identifiers).compact
          @records        = receipt_objects.map(&:safe_dump)
          success_data
        end

        def success_data
          { records: records, count: records.length }
        end
      end

      # Update receipt (memo field)
      #
      # @api Update the memo field on a receipt owned by the authenticated
      #   user. Returns the updated receipt record.
      class UpdateReceipt < V2::Logic::Secrets::UpdateReceipt
        prepend ::V3::Logic::ReceiptShape

        SCHEMAS = { response: 'receipt' }.freeze

        # include ::V3::Logic::Base
      end
    end
  end
end
