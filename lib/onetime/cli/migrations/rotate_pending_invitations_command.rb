# frozen_string_literal: true

# Preview first, then rotate pending links after deploying the API
# that manages invitations by membership ID.
#
# A run that reports failures prints their ids. Rerun for those alone with
# --only: a second full run would replace the links it has just delivered
# and mail every invitee again.

module Onetime
  module CLI
    class RotatePendingInvitationsCommand < Command
      desc 'Rotate pending invitation links and email replacements'

      EMPTY_SELECTION = '--only was given without an invitation id. Nothing was changed. ' \
                        'Pass --only ID[,ID], or leave it out to select every pending invitation.'

      # Mailer transports that send nothing (EMAILER_MODE, or demo mode
      # without a mail allow list).
      MAIL_OFF_TRANSPORTS = %w[disabled none].freeze

      option :run,
        type: :boolean,
        default: false,
        desc: 'Rotate and email fresh links (default is dry run)'

      option :only,
        type: :array,
        default: nil,
        desc: 'Limit the run to these invitation ids, comma-separated (the ids a failed run prints)'

      def call(run: false, only: nil, args: [], **)
        refuse_unexpected(args)
        only = selected_ids(only)
        boot_application!

        pending = Onetime::Organization.instances.each_with_object([]) do |objid, list|
          org = Onetime::Organization.load(objid)
          next unless org

          org.list_pending_invitations.each do |invitation|
            list << [org, invitation] if invitation.pending? && !invitation.expired?
          end
        end

        if only
          pending.select! { |_, invitation| only.include?(invitation.objid) }
          unknown = only - pending.map { |_, invitation| invitation.objid }
        end

        puts "Pending invitations: #{pending.size}"
        puts "Not a pending invitation, left alone: #{unknown.join(', ')}" if unknown&.any?
        unless run
          puts 'Dry run. Use --run to rotate tokens and email fresh links.'
          return
        end

        transport = mail_transport!

        rotated = 0
        skipped = 0
        failed  = []
        pending.each do |org, listed|
          # The listing can be minutes old by now: each replacement is mailed
          # before the next invitation is touched. One that was revoked,
          # accepted or declined since then is left alone, and rotate_token!
          # checks that once more in the step that writes the new link.
          invitation = still_pending(org, listed.objid)
          unless invitation
            skipped += 1
            next
          end

          inviter       = invitation.inviter
          inviter_email = inviter&.email || org.contact_email
          raise Onetime::Problem, 'No invitation sender address' if inviter_email.to_s.empty?

          # Before the rotation: the invitee would lose a working link and
          # get no replacement for it.
          if transport != 'logger' && !Onetime.demo_mode.permits_mail_to?(invitation.invited_email)
            raise Onetime::Problem, 'The demo mail policy blocks this address. Its link was not replaced'
          end

          if Onetime::EmailSuppression.suppressed?(invitation.invited_email)
            raise Onetime::Problem, 'The address is on the suppression list. Its link was not replaced'
          end

          unless invitation.rotate_token!
            skipped += 1
            next
          end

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
          failed << listed.objid
          warn "Invitation #{listed.objid} in #{org.extid}: #{ex.class}: #{ex.message}"
        end

        puts "Rotated and queued/delivered: #{rotated}. Failed: #{failed.size}."
        puts "No longer pending, left alone: #{skipped}" if skipped.positive?
        return if failed.empty?

        warn "Failed: #{failed.join(', ')}"
        warn 'Their old links may already be invalid. Fix the cause, then rerun for these alone:'
        warn "  bin/ots migrations rotate-pending-invitations --run --only #{failed.join(',')}"
        warn 'A rerun without --only replaces every pending link again and mails each invitee a second time.'
        raise Onetime::Problem, 'Invitation rotation incomplete'
      end

      private

      # The command takes no arguments; the parser hands over in +args+ the
      # tokens it does not know. They are not dropped in silence: an id typed
      # without --only would leave the whole batch selected, and an id after
      # a space in the list (--only A, B) would be left out of the run. Like
      # an empty --only, this stops the command before anything is booted.
      def refuse_unexpected(args)
        unexpected = Array(args)
        return if unexpected.empty?

        raise Onetime::Problem,
          "Unexpected argument#{'s' if unexpected.size > 1}: #{unexpected.join(' ')}. Nothing was changed. " \
          'Invitation ids go after --only, separated by commas with no spaces: --only ID[,ID].'
      end

      # With delivery turned off the mailer skips each message without an
      # error, and so does the worker behind the queue. Every link would be
      # replaced and none mailed, so nothing is rotated.
      def mail_transport!
        # Not at the top of the file: the billing templates are defined only
        # when the mailer loads after the configuration.
        require 'onetime/mail'
        transport = Onetime::Mail::Mailer.backend_provider
        return transport unless MAIL_OFF_TRANSPORTS.include?(transport)

        raise Onetime::Problem, 'Email delivery is turned off on this installation. Nothing was changed.'
      end

      # The ids given with --only, or nil when the option was left out, which
      # selects the whole batch. An --only with no id in it (an unset shell
      # variable, a lone comma) must not be read as the whole batch, so it
      # stops the command before anything is booted.
      def selected_ids(only)
        return nil if only.nil?

        ids = Array(only).map { |id| id.to_s.strip }.reject(&:empty?).uniq
        return ids unless ids.empty?

        raise Onetime::Problem, EMPTY_SELECTION
      end

      # The invitation as stored now, or nil unless it is still a pending,
      # unexpired invitation in the organization's staging set, which revoke!
      # and accept! take it out of.
      def still_pending(org, objid)
        return nil unless org.pending_invitations.to_a.include?(objid)

        invitation = Onetime::OrganizationMembership.load(objid)
        invitation if invitation&.pending? && !invitation.expired?
      end
    end

    register 'migrations rotate-pending-invitations', RotatePendingInvitationsCommand
  end
end
