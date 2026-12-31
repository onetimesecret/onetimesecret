# apps/api/v2/logic/secrets/list_secret_status.rb
#
# frozen_string_literal: true

module V2::Logic
  module Secrets
    using Familia::Refinements::TimeLiterals

    # List Secret Status
    #
    # @api Retrieves the status of multiple secrets in a single request.
    #   Accepts a comma-separated list of secret identifiers and returns
    #   each secret's current state and metadata. Does not consume or
    #   reveal any secret values.
    class ListSecretStatus < V2::Logic::Base
      include Onetime::Logic::GuestRouteGating

      SCHEMAS = { response: 'secretList' }.freeze

      # Most identifiers one request may ask about. The route needs no
      # credentials (noauth), so the batch is bounded before any record is
      # loaded.
      MAX_IDENTIFIERS = 50

      attr_reader :identifiers, :secrets

      # Parse only. Records are loaded in #process, after raise_concerns has
      # passed, so a refused request reads nothing from the datastore.
      def process_params
        @identifiers = params['identifiers'].to_s.strip.split(',')
          .map { |id| sanitize_identifier(id) }
          .compact
          .reject(&:empty?)
      end

      def raise_concerns
        # Each record is the secret view without the value, so a guest needs
        # the same toggle for the batch.
        require_guest_route_enabled!(:show)
        require_entitlement!('api_access')

        return if identifiers.size <= MAX_IDENTIFIERS

        raise_form_error "Too many identifiers (at most #{MAX_IDENTIFIERS})",
          field: :identifiers,
          error_type: :invalid
      end

      def process
        # We don't get the actual TTL value for batches of secrets
        # since that would double the calls to the database.
        @secrets = Onetime::Secret.load_multi(identifiers).compact.map(&:safe_dump)

        success_data
      end

      def success_data
        if secrets.nil?
          { records: [], count: 0 }
        else
          { records: secrets, count: secrets.length }
        end
      end
    end
  end
end
