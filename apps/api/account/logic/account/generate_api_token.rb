# apps/api/account/logic/account/generate_api_token.rb
#
# frozen_string_literal: true

module AccountAPI::Logic
  module Account
    # Generate API Token
    #
    # @api Regenerates the authenticated user's API token and returns
    #   the new token value. Requires an active session; anonymous
    #   users are rejected. Every v3 bearer token issued before the
    #   rotation is refused from then on (Customer#regenerate_apitoken
    #   stamps the watermark PasetoAuthStrategy checks); the session that
    #   made the request is unaffected. Refused with 403 API_DISABLED while
    #   the operator has the API off, and with 403 for a colonel whose
    #   admin session has ended.
    class GenerateAPIToken < AccountAPI::Logic::Base
      SCHEMAS = { response: 'apiToken' }.freeze

      attr_reader :apitoken, :greenlighted

      def process_params
        OT.ld "[GenerateAPIToken#process_params] params: #{params.inspect}"
      end

      def raise_concerns
        # Requires both session authentication AND non-anonymous user.
        # This endpoint is session-only (no BasicAuth) to ensure the user
        # has an active browser session, not just valid API credentials.
        session_authenticated = @sess['authenticated'] == true
        unless session_authenticated
          raise_form_error('Session authentication required', field: :session, error_type: :authentication_required)
        end

        verify_authenticated!
        require_account_wide_session!
        require_current_admin_session!

        # A key that opens nothing is not worth issuing, and the rotation would
        # replace the one that works again once the API is back on.
        raise Onetime::ApiAccessDisabled if Onetime::Application::ApiDisabled.active?
      end

      def process
        @greenlighted = true
        @apitoken     = cust.regenerate_apitoken
        discard_key_of_retired_session!

        success_data
      end

      private

      # A password change or reset stamps the watermark that retires the
      # sessions signed in before it, and then removes the API key. A request
      # that such a session sent just before the stamp can write its key just
      # after the removal, and that key would outlive the change. So the
      # watermark is read again from the datastore once the key is written:
      # when it has passed this session, the key is removed and the request is
      # answered as one without a session. The removal follows the stamp, so
      # either this check or that removal sees the key.
      #
      # The comparison is the one that retires the session on its next request
      # (Onetime::Session::CustomerSessionEvaluator#predates_credential_change?).
      def discard_key_of_retired_session!
        current = Onetime::Customer.load(cust.objid)
        return unless current

        watermark = current.last_password_update.to_i
        return unless watermark.positive? && @sess['authenticated_at'].to_i <= watermark

        current.discard_apitoken!
        @apitoken     = nil
        @greenlighted = false
        Onetime.auth_logger.warn '[generate-api-token] Removed an API key written by a session that a password change had retired',
          customer_id: cust.extid
        raise_form_error('Session authentication required', field: :session, error_type: :authentication_required)
      end

      # The data returned from this method is passed back to the client.
      def success_data
        { record: { apitoken: apitoken, active: true } }
      end
    end
  end
end
