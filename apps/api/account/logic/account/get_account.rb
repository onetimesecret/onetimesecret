# apps/api/account/logic/account/get_account.rb
#
# frozen_string_literal: true

require 'onetime/refinements/stripe_refinements'
require 'onetime/session/impersonation'

module AccountAPI::Logic
  module Account
    # Get Account
    #
    # @api Retrieves the authenticated user's account details, including
    #   their API token and safe-dumped customer record.
    class GetAccount < AccountAPI::Logic::Base
      SCHEMAS = { response: 'account' }.freeze

      attr_accessor :billing_enabled
      attr_reader :stripe_subscription, :stripe_customer

      using Onetime::StripeRefinements

      def process_params
        OT.ld "[GetAccount#process_params] params: #{params.inspect}"
        @billing_enabled = OT.billing_config.enabled?
      end

      def raise_concerns; end

      def process
        success_data
      end

      def success_data
        {
          user_id: cust.extid,
          record: {
            apitoken: visible_apitoken,
            cust: cust.safe_dump,
          },
          details: {},
        }
      end

      private

      # The API key outlives a colonel impersonation and is not read-only, so
      # it is withheld from one (ADR-041). The response contract allows null.
      def visible_apitoken
        return nil if Onetime::Session::Impersonation.active_context?
        # The key works on every host and for every organization of the
        # account, so a session on a custom domain does not read it.
        return nil unless session_scope.account_wide?(cust)

        cust.apitoken
      end
    end
  end
end
