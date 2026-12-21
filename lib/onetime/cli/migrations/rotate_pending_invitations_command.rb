# frozen_string_literal: true

# Preview first, then rotate pending links after deploying the API
# that manages invitations by membership ID.

module Onetime
  module CLI
    class RotatePendingInvitationsCommand < Command
      desc 'Rotate pending invitation links and email replacements'

      option :run,
        type: :boolean,
        default: false,
        desc: 'Rotate and email fresh links (default is dry run)'

      def call(run: false, **)
        boot_application!

        pending = Onetime::Organization.instances.each_with_object([]) do |objid, list|
          org = Onetime::Organization.load(objid)
          next unless org

          org.list_pending_invitations.each do |invitation|
            list << [org, invitation] if invitation.pending? && !invitation.expired?
          end
        end

        puts "Pending invitations: #{pending.size}"
        unless run
          puts 'Dry run. Use --run to rotate tokens and email fresh links.'
          return
        end

        rotated = 0
        failed  = 0
        pending.each do |org, invitation|
          inviter       = invitation.inviter
          inviter_email = inviter&.email || org.contact_email
          raise Onetime::Problem, 'No invitation sender address' if inviter_email.to_s.empty?

          old_token             = invitation.token
          invitation.generate_token!
          invitation.invited_at = Familia.now.to_f
          invitation.save
          invitation.update_in_class_token_lookup(old_token)

          queued_or_delivered = Onetime::Jobs::Publisher.enqueue_email(
            :organization_invitation,
            {
              invited_email: invitation.invited_email,
              organization_name: org.display_name,
              inviter_email: inviter_email,
              role: invitation.role,
              invite_token: invitation.token,
              locale: inviter&.locale.to_s.empty? ? OT.default_locale : inviter.locale,
            },
            fallback: :sync_raise,
          )
          raise Onetime::Problem, 'Replacement email was not queued or delivered' unless queued_or_delivered

          rotated += 1
        rescue StandardError => ex
          failed += 1
          warn "Invitation #{invitation.objid} in #{org.extid}: #{ex.class}: #{ex.message}"
        end

        puts "Rotated and queued/delivered: #{rotated}. Failed: #{failed}."
        warn 'Fix failed invitations and rerun; their tokens may already be rotated.' if failed.positive?
        raise Onetime::Problem, 'Invitation rotation incomplete' if failed.positive?
      end
    end

    register 'migrations rotate-pending-invitations', RotatePendingInvitationsCommand
  end
end
