# apps/api/organizations/logic/invitations/resend_invitation.rb
#
# frozen_string_literal: true

require 'onetime/security/invitation_create_rate_limiter'

module OrganizationAPI::Logic
  module Invitations
    # Resend an invitation email
    #
    # POST /api/org/:extid/invitations/:id/resend
    #
    # Requires the manage_members capability in the target organization.
    # Generates a new token and resets the expiration timer
    #
    class ResendInvitation < OrganizationAPI::Logic::Base
      include Onetime::Security::InvitationCreateRateLimiter

      MAX_RESENDS = 3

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

        # The admin API addresses the invitation by its opaque record id. The
        # email token must never be returned to an administrator.
        @invitation = Onetime::OrganizationMembership.load(@invitation_id)
        if @invitation.nil?
          raise_not_found(error_key: 'api.organizations.invitations.errors.invitation_not_found')
        end

        # Verify invitation belongs to this organization
        if @invitation.organization_objid != @organization.objid
          raise_not_found(error_key: 'api.organizations.invitations.errors.invitation_not_found')
        end

        # Can only resend pending invitations
        unless @invitation.pending?
          raise_form_error(error_key: 'api.organizations.invitations.errors.resend_only_pending', field: :id, error_type: :invalid)
        end

        # Rate limit resends
        if @invitation.resend_count.to_i >= MAX_RESENDS
          raise_form_error(
            error_key: 'api.organizations.invitations.errors.resend_limit_reached',
            args: { max: MAX_RESENDS },
            field: :id,
            error_type: :rate_limited,
          )
        end

        # A resend is another invitation email; it shares the creation budget.
        enforce_invitation_create_rate_limit!(cust.extid)
      end

      def process
        OT.ld "[ResendInvitation] Resending invitation #{@invitation.objid}"

        # Save old token for index update
        old_token = @invitation.token

        # Generate new token and reset timestamp
        @invitation.generate_token!
        @invitation.invited_at   = Familia.now.to_f
        @invitation.resend_count = (@invitation.resend_count.to_i + 1)
        @invitation.save

        # Update token index: remove old, add new (save only adds new)
        @invitation.update_in_class_token_lookup(old_token)

        # Queue invitation email via RabbitMQ
        # Use inviter's locale since they initiated the action.
        # Blank ("") locales are truthy and slip past a bare `||`; treat as missing.
        email_locale = locale
        email_locale = cust.locale if email_locale.to_s.strip.empty?
        email_locale = OT.default_locale if email_locale.to_s.strip.empty?
        Onetime::Jobs::Publisher.enqueue_email(
          :organization_invitation,
          {
            invited_email: @invitation.invited_email,
            organization_name: @organization.display_name,
            inviter_email: cust.email,
            role: @invitation.role,
            invite_token: @invitation.token,
            locale: email_locale,
          },
          fallback: :sync,
        )

        OT.info "[ResendInvitation] Resent invitation #{@invitation.objid} (count: #{@invitation.resend_count})"

        success_data
      end

      def success_data
        {
          user_id: cust.extid,
          record: @invitation.safe_dump,
        }
      end
    end
  end
end
