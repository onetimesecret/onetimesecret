# apps/api/v2/logic/secrets/update_receipt.rb
#
# frozen_string_literal: true

module V2::Logic
  module Secrets
    # Update Receipt
    #
    # @api Updates a receipt's mutable fields. Currently supports setting
    #   the memo field (up to 500 characters). Only the receipt owner
    #   can perform updates, while they are an active member with API access
    #   in the organization the receipt is filed in. Returns the updated
    #   receipt record.
    class UpdateReceipt < V2::Logic::Base
      include Onetime::Logic::GuestRouteGating

      SCHEMAS = { response: 'receipt' }.freeze

      # Maximum length for memo field
      MEMO_MAX_LENGTH = 500

      # Working variables
      attr_reader :identifier, :receipt, :memo

      def process_params
        @identifier = sanitize_identifier(route_param('identifier'))
        if params['memo']
          # Compare the saved text verbatim, without sanitizing it a second time.
          if params.key?('expected_memo') && !params['expected_memo'].is_a?(String)
            raise_form_error 'Invalid memo', field: 'expected_memo'
          end

          @memo = sanitize_plain_text(params['memo'], max_length: MEMO_MAX_LENGTH, on_error: nil)
          raise_form_error 'Invalid memo', field: 'memo' if memo.nil?
        end

        @receipt = Onetime::Receipt.load(identifier)
      end

      def raise_concerns
        # A guest owns no receipt, so the owner check below refuses every
        # guest. With the guest receipt route off this refusal comes before
        # the receipt checks, and is the same for a receipt that exists and
        # for one that does not. process_params runs before it: a memo that
        # is not valid gets its form error first, also with no receipt data.
        require_guest_route_enabled!(:receipt)
        require_entitlement!('api_access')
        raise OT::MissingSecret if receipt.nil?
        raise OT::Unauthorized, 'Not authorized to update this receipt' unless receipt.owner?(cust)

        require_entitlement_in_receipt_organization!('api_access')
      end

      def process
        # V3 inherits this operation; the model owns the conditional write,
        # while success_data retains the safe_dump boundary and wire shape.
        if memo
          raise OT::MissingSecret unless receipt.update_memo!(memo, expected: params['expected_memo'])

          # Refresh the response projection, not the write precondition. The
          # atomic model operation already protected lifecycle fields and TTL.
          @receipt = Onetime::Receipt.load(identifier)
          raise OT::MissingSecret if receipt.nil?

          # A queued edit will use the response as its next comparison.
          # Never acknowledge a different writer's text as our own.
          memo_conflict!(receipt) if params.key?('expected_memo') && receipt.memo.to_s != memo
        end

        success_data
      rescue Onetime::Receipt::MemoConflict
        memo_conflict!(Onetime::Receipt.load(identifier))
      end

      def success_data
        { record: receipt.safe_dump }
      end

      private

      def memo_conflict!(current)
        raise OT::MissingSecret if current.nil?

        raise_form_error(
          error_key: 'api.secrets.errors.memo_changed',
          field: 'memo',
          error_type: :conflict,
          details: { memo: current.memo.to_s },
        )
      end

      # A receipt is filed in the organization its creator acted in
      # (Receipt#org_id), and a request can name any organization the creator
      # belongs to. require_entitlement! asks only the organization the request
      # names, so the receipt's own organization is asked as well: the creator
      # needs an active membership there that carries the entitlement. A
      # refusal from the receipt's organization is then the same whichever
      # organization the request names.
      #
      # Runs after the owner check, so a caller who is not the creator learns
      # nothing about the receipt's organization. A receipt with no
      # organization, or with one whose record is gone, has nothing to ask.
      def require_entitlement_in_receipt_organization!(entitlement)
        return if receipt.org_id.to_s.empty?

        organization = Onetime::Organization.load(receipt.org_id)
        return if organization.nil?

        require_entitlement_in!(organization, entitlement)
      end
    end
  end
end
