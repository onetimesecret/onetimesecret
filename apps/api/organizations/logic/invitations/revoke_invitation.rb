# apps/api/organizations/logic/invitations/revoke_invitation.rb
#
# frozen_string_literal: true

module OrganizationAPI::Logic
  module Invitations
    # Revoke (cancel) a pending invitation
    #
    # DELETE /api/org/:extid/invitations/:id
    #
    # Requires the manage_members capability in the target organization.
    #
    class RevokeInvitation < OrganizationAPI::Logic::Base
      attr_reader :organization, :invitation

      def process_params
        @extid         = sanitize_identifier(params['extid'])
        @invitation_id = sanitize_identifier(params['id'])
      end

      def raise_concerns
        verify_authenticated!

        @organization = load_organization(@extid)
        require_capability_in!(@organization, 'manage_members')

        # Domain-scoped members cannot perform member operations
        actor_membership = membership_in(@organization)
        if actor_membership&.domain_scoped?
          raise_form_error(error_key: 'api.organizations.errors.domain_scoped_forbidden', error_type: :forbidden)
        end

        # Management uses the record id, never the emailed bearer token.
        @invitation = Onetime::OrganizationMembership.load(@invitation_id)
        if @invitation.nil?
          raise_not_found(error_key: 'api.organizations.invitations.errors.invitation_not_found')
        end

        # Verify invitation belongs to this organization
        if @invitation.organization_objid != @organization.objid
          raise_not_found(error_key: 'api.organizations.invitations.errors.invitation_not_found')
        end

        # Can only revoke pending invitations
        refuse_not_pending unless @invitation.pending?
      end

      def process
        OT.ld "[RevokeInvitation] Revoking invitation #{@invitation.objid}"

        email = @invitation.invited_email

        # Accepted, or revoked by another request, since raise_concerns.
        refuse_not_pending unless @invitation.revoke!

        OT.info "[RevokeInvitation] Revoked invitation for #{OT::Utils.obscure_email(email)}"

        success_data
      end

      def success_data
        {
          user_id: cust.extid,
          organization_id: @organization.extid,
          revoked: true,
        }
      end

      private

      def refuse_not_pending
        raise_form_error(error_key: 'api.organizations.invitations.errors.revoke_only_pending', field: :id, error_type: :invalid)
      end
    end
  end
end
