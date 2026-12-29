# apps/api/organizations/logic/base.rb
#
# frozen_string_literal: true

# Organization API Logic Base Class
#
# Extends V2 logic with modern API patterns for Organization API.
#
# Key differences from v2:
# 1. Native JSON types (numbers, booleans, null) instead of string-serialized values
# 2. Pure REST semantics - no "success" field (use HTTP status codes)
# 3. Modern naming - "user_id" instead of "custid"
#
# Organization API uses same modern conventions as Account API and Team API for consistency.

require 'onetime/logic/base'

module OrganizationAPI
  module Logic
    class Base < Onetime::Logic::Base
      # Transform v2 response data to Organization API format
      #
      # Organization API changes (same as Account API and Team API):
      # - Remove "success" field (use HTTP status codes)
      # - Rename "custid" to "user_id" (modern naming)
      #
      # @return [Hash] Organization API-formatted response data
      def success_data
        # Get the v2 response data
        v2_data = super

        # Transform for Organization API
        org_data = v2_data.dup

        # Remove success field (Organization API uses HTTP status codes)
        org_data.delete(:success)
        org_data.delete('success')

        # Rename custid to user_id (modern naming)
        if org_data.key?(:custid)
          org_data[:user_id] = org_data.delete(:custid)
        elsif org_data.key?('custid')
          org_data['user_id'] = org_data.delete('custid')
        end

        org_data
      end

      protected

      def require_org_wide_capability!(organization, capability)
        require_capability_in!(organization, capability)
        return unless membership_in(organization)&.domain_scoped?

        raise Onetime::Forbidden.new(
          'Domain-scoped members cannot perform this action',
          error_key: 'api.organizations.errors.domain_scoped_forbidden',
        )
      end

      # An invitation gives its role to whoever accepts it. manage_members can
      # be granted to a single member, and that grant covers members only: a
      # person who invites an admin has to be an admin or owner themselves, as
      # `assignable_roles` in the account permissions already says. Site
      # operators pass, as they do in require_capability_in!.
      #
      # @param organization [Onetime::Organization]
      # @param role [String] the role of the invitation
      # @raise [Onetime::FormError] If the caller may not invite with this role
      def require_invitation_role!(organization, role)
        return if role == 'member'
        return if has_system_role?('colonel')
        return if membership_in(organization)&.admin?

        raise_form_error(
          error_key: 'api.organizations.invitations.errors.admin_role_required',
          field: 'role',
          error_type: :forbidden,
        )
      end

      # Serialize organization to API response format
      #
      # Uses Organization#safe_dump as the base and adds:
      # - `id` alias for `objid` (frontend convention)
      # - `created`/`updated` aliases for `created`/`updated`
      # - `current_user_role` (context-dependent, requires current user)
      #
      # @param organization [Onetime::Organization] Organization to serialize
      # @param current_user [Onetime::Customer] Current user for role calculation
      # @return [Hash] Serialized organization data
      def serialize_organization(organization, current_user = cust)
        # Start with safe_dump which includes all standard fields
        record = organization.safe_dump

        # Add frontend-expected aliases
        record[:id]      = record[:objid]

        # Convert owner_id (custid) to owner_extid (Customer#extid) for opaque identifier pattern
        # This prevents internal ID exposure in API responses
        if record[:owner_id]
          owner                = organization.owner
          record[:owner_extid] = owner&.extid
        end
        record.delete(:owner_id) # Remove internal ID from response

        # Add context-dependent fields
        record[:current_user_role]       = determine_user_role(organization, current_user)
        # Per-viewer: the raw is_default marks the OWNER's default workspace,
        # so a member sees it on someone else's organization too.
        record[:is_current_user_default] = current_user_default?(organization, current_user)

        record
      end

      # Whether `organization` is the user's default organization
      # (OrganizationLoader.default_organization). Resolved once per user per
      # logic instance: a list serializes many organizations.
      #
      # @param organization [Onetime::Organization]
      # @param user [Onetime::Customer, nil]
      # @return [Boolean]
      def current_user_default?(organization, user)
        return false if user.nil? || user.anonymous?

        @default_organization_ids ||= {}
        unless @default_organization_ids.key?(user.objid)
          @default_organization_ids[user.objid] =
            Onetime::Application::OrganizationLoader.default_organization(user)&.objid
        end

        default_id = @default_organization_ids[user.objid]
        !default_id.nil? && default_id == organization.objid
      end

      # Determine user's role in organization
      #
      # @param organization [Onetime::Organization]
      # @param user [Onetime::Customer]
      # @return [String] Role: 'owner', 'admin', or 'member'
      def determine_user_role(organization, user)
        return 'owner' if organization.owner?(user)

        membership = Onetime::OrganizationMembership.find_by_org_customer(
          organization.objid, user.objid
        )
        membership&.role || 'member'
      end

      # Organization-level authorization helpers (verify_organization_owner,
      # verify_organization_admin, verify_organization_member, organization_admin?,
      # load_organization) are inherited via Onetime::Application::AuthorizationPolicies,
      # which is included by Onetime::Logic::Base.
    end
  end
end
