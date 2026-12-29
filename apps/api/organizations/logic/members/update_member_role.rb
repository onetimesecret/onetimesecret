# apps/api/organizations/logic/members/update_member_role.rb
#
# frozen_string_literal: true

module OrganizationAPI::Logic
  module Members
    # Update Member Role
    #
    # @api Changes a member's role within an organization. Only organization
    #   owners can change roles. Valid target roles are "member" and "admin".
    #   Returns the updated member record with both the new and previous role.
    #
    # PATCH /api/organizations/:extid/members/:member_extid/role
    #
    # Role Hierarchy: owner > admin > member
    #
    # Authorization Rules:
    #   - Only owners can promote to/demote from admin
    #   - Cannot change owner's role (must transfer ownership)
    #   - Cannot demote the last owner
    #   - Admins cannot change roles (only owners can)
    #
    # Params:
    #   - role (required): New role ('member' or 'admin')
    #
    class UpdateMemberRole < OrganizationAPI::Logic::Base
      SCHEMAS = { response: 'member' }.freeze

      VALID_ROLES = %w[member admin].freeze

      ROLE_CHANGE_ATTEMPTS = 3

      attr_reader :organization, :target_member, :target_membership, :new_role, :old_role

      def process_params
        @extid        = sanitize_identifier(params['extid'])
        @member_extid = sanitize_identifier(params['member_extid'])
        @new_role     = sanitize_plain_text(params['role']).downcase
      end

      def raise_concerns
        verify_authenticated!

        @organization = load_organization(@extid)

        # Only users with manage_org capability can change roles
        require_capability_in!(@organization, 'manage_org')

        # Domain-scoped members cannot perform member operations
        actor_membership = membership_in(@organization)
        if actor_membership&.domain_scoped?
          raise_form_error(error_key: 'api.organizations.errors.domain_scoped_forbidden', error_type: :forbidden)
        end

        # Load target member
        @target_member     = load_member(@member_extid)
        @target_membership = load_membership(@organization, @target_member)

        # Validate role
        validate_role_change!

        require_operator_step_up!(@organization, 'manage_org')
      end

      def process
        change_target_role!

        # Audit log for role changes
        OT.info "[AUDIT] action=role_change actor=#{cust.extid} target=#{@target_member.extid} " \
                "old_role=#{@old_role} new_role=#{@new_role} colonel_override=#{has_system_role?('colonel')} " \
                "org=#{@organization.extid} timestamp=#{Time.now.utc.iso8601}"

        notify_role_changed

        success_data
      end

      def success_data
        {
          user_id: cust.extid,
          organization_id: @organization.extid,
          record: {
            extid: @target_member.extid,
            email: @target_member.email,
            role: @target_membership.role,
            joined_at: @target_membership.joined_at,
            is_owner: @target_membership.owner?,
            is_current_user: @target_member.objid == cust.objid,
            previous_role: @old_role,
          },
        }
      end

      def form_fields
        { role: @new_role }
      end

      protected

      # Change the role of the membership that raise_concerns checked. When
      # another request removed the member or changed the role since then,
      # nothing is written: load the membership and check it again, so the
      # answer is the one for what is stored now.
      def change_target_role!
        attempts = 0
        begin
          attempts += 1
          # Capture old role BEFORE updating (for audit log and response)
          @old_role = @target_membership.role

          OT.ld "[UpdateMemberRole] Changing role for #{@target_member.extid} from #{@old_role} to #{@new_role}"

          @target_membership.change_role!(@new_role)
        rescue Onetime::OrganizationMembership::RoleChanged, Onetime::RecordNotFound
          raise if attempts >= ROLE_CHANGE_ATTEMPTS

          @target_membership = load_membership(@organization, @target_member)
          validate_role_change!
          retry
        end
      end

      # Best-effort security notification to the member whose role changed.
      # Queued via RabbitMQ; a delivery failure must never fail the role change.
      def notify_role_changed
        # Blank ("") locales are truthy and slip past a bare `||`; treat as missing.
        email_locale = @target_member.locale
        email_locale = OT.default_locale if email_locale.to_s.strip.empty?
        Onetime::Jobs::Publisher.enqueue_email(
          :role_changed,
          {
            email_address: @target_member.email,
            organization_name: @organization.display_name,
            old_role: @old_role,
            new_role: @new_role,
            changed_by: cust.email,
            changed_at: Time.now.utc.iso8601,
            locale: email_locale,
          },
          fallback: :async_thread,
        )
      rescue StandardError => ex
        OT.le "[UpdateMemberRole] Failed to send role_changed email: #{ex.message}"
      end

      # Load member by external ID
      def load_member(extid)
        member = Onetime::Customer.find_by_extid(extid)
        if member.nil?
          raise_not_found(
            error_key: 'api.organizations.members.errors.member_not_found',
            args: { extid: extid },
          )
        end
        member
      end

      # Load membership record for org + member
      def load_membership(organization, member)
        membership = Onetime::OrganizationMembership.find_by_org_customer(
          organization.objid,
          member.objid,
        )
        if membership.nil?
          raise_not_found(error_key: 'api.organizations.members.errors.member_not_in_organization')
        end
        unless membership.active?
          raise_form_error(error_key: 'api.organizations.members.errors.member_not_active', error_type: :invalid)
        end
        membership
      end

      # Validate the requested role change
      def validate_role_change!
        # Validate role value
        unless VALID_ROLES.include?(@new_role)
          raise_form_error(
            error_key: 'api.organizations.members.errors.invalid_role_value',
            args: { roles: VALID_ROLES.join(', ') },
            field: :role,
            error_type: :invalid,
          )
        end

        # Cannot change owner's role via this endpoint
        if @target_membership.owner?
          raise_form_error(
            error_key: 'api.organizations.members.errors.cannot_change_owner_role',
            field: :role,
            error_type: :forbidden,
          )
        end

        # No-op check: already has this role
        if @target_membership.role == @new_role
          raise_form_error(
            error_key: 'api.organizations.members.errors.member_already_has_role',
            args: { role: @new_role },
            field: :role,
            error_type: :conflict,
          )
        end

        # Cannot set role to owner via this endpoint
        return unless @new_role == 'owner'

        raise_form_error(
          error_key: 'api.organizations.members.errors.cannot_promote_to_owner',
          field: :role,
          error_type: :forbidden,
        )
      end
    end
  end
end
