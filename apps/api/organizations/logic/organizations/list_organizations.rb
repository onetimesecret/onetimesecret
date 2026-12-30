# apps/api/organizations/logic/organizations/list_organizations.rb
#
# frozen_string_literal: true

module OrganizationAPI::Logic
  module Organizations
    # List Organizations
    #
    # @api Returns all organizations the authenticated user belongs to,
    #   including each organization's details, member count, and billing
    #   information.
    class ListOrganizations < OrganizationAPI::Logic::Base
      SCHEMAS = { response: 'organizationList' }.freeze

      attr_reader :organizations

      def process_params
        # No parameters needed - lists all organizations for current user
      end

      def raise_concerns
        # Require authenticated user
        verify_authenticated!
      end

      def process
        OT.ld "[ListOrganizations] Listing organizations for user #{cust.extid}"

        # The request's membership snapshot: the same list the auth-phase
        # organization load read (Onetime::MembershipSnapshot), not a second
        # read of Familia's reverse collection.
        @organizations = Onetime::MembershipSnapshot.for(cust).organizations.reject(&:archived?)

        # Fallback if reverse lookup not working - use org: prefix (not organization:)
        if @organizations.empty? && !cust.participations.empty?
          org_keys       = cust.participations.to_a.select { |k| k.start_with?('org:') && k.end_with?(':members') }
          org_ids        = org_keys.map { |k| k.split(':')[1] }.uniq
          @organizations = Onetime::Organization.load_multi(org_ids).compact.reject(&:archived?) if org_ids.any?
        end

        # On a custom domain the session reaches only the domain's organization.
        @organizations = @organizations.select { |org| session_scope.admits?(org) }

        OT.ld "[ListOrganizations] Found #{@organizations.size} organizations"

        success_data
      end

      def success_data
        {
          user_id: cust.extid,
          records: organizations.map { |org| serialize_organization(org) },
          count: organizations.length,
        }
      end
    end
  end
end
