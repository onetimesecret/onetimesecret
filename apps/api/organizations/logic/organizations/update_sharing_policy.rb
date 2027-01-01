# apps/api/organizations/logic/organizations/update_sharing_policy.rb
#
# frozen_string_literal: true

module OrganizationAPI::Logic
  module Organizations
    # @api Updates the organization's sharing controls. Supply base_sharing_policy
    #   to preserve unrelated edits since loading the form, or null to repair
    #   an unreadable policy. Omitting it replaces the complete policy.
    #   Requires an active owner with organization-wide management access.
    class UpdateSharingPolicy < OrganizationAPI::Logic::Base
      SCHEMAS = { response: 'organization' }.freeze

      def process_params
        @extid = sanitize_identifier(params['extid'])
      end

      def raise_concerns
        verify_authenticated!
        @organization = load_organization(@extid)
        require_org_wide_capability!(@organization, 'manage_org')
        membership    = membership_in(@organization)
        return if membership&.active? && membership.owner?

        raise Onetime::Forbidden.new(
          'Only the organization owner can change sharing controls',
          error_key: 'api.organizations.errors.organization_owner_required',
        )
      end

      def process
        if params.key?('base_sharing_policy')
          @organization.update_sharing_policy!(params['sharing_policy'], base: params['base_sharing_policy'])
        else
          @organization.replace_sharing_policy!(params['sharing_policy'])
        end
        { user_id: cust.extid, record: serialize_organization(@organization) }
      rescue Onetime::Organization::SharingPolicy::Conflict
        raise_form_error(
          error_key: 'api.organizations.errors.sharing_policy_changed',
          field: 'sharing_policy',
          error_type: :conflict,
        )
      rescue Onetime::Organization::SharingPolicy::Invalid => ex
        raise_form_error(
          error_key: 'api.organizations.errors.invalid_sharing_policy',
          field: ex.field,
          error_type: :invalid,
        )
      end
    end
  end
end
