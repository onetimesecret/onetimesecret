# frozen_string_literal: true

require 'onetime/domain_validation/strategy'
require 'onetime/models/custom_domain/chores/remove_orphaned_approximated_vhosts'
require 'onetime/operations/delete_sender_domain'
require 'onetime/operations/sender_identity_lease'

module Onetime
  module Operations
    module Domains
      # Shared destructive sequence, independent of authorization, audit trails,
      # session state, and toolbox index repair. Callers finalize a returned
      # committed result before surfacing its lease_error.
      #
      # Accepted limitation for this refactor: local deletion can succeed while
      # external resources remain, with no automatic retry or reconciliation.
      # The result reports the sender cleanup outcome so callers can record
      # it; vhost deletion failures are only logged. Even a nil lease_error
      # does not confirm cleanup. This shares teardown sequencing and
      # commitment-aware lease-loss handling; it does not guarantee provider
      # cleanup or recoverable deletion.
      #
      # The local deletion starts with a write that needs the name lock
      # (#remove_record). A removal that lost the lock by then raises Lost and
      # deletes nothing locally, also when the change that took the lock has
      # moved or removed the record. One that loses it later still finishes: the
      # record was marked, and a marked record is not given another
      # organization.
      class Teardown
        class Busy < StandardError; end

        # Only returned after destroy! completes. Earlier failures propagate;
        # they do not imply that preceding provider calls had no side effects.
        # Commitment describes local destruction, not successful remote cleanup.
        # sender_cleanup is :kept when keep_sender_identity skipped the remote
        # deletion, otherwise the DeleteSenderDomain outcome (:deleted,
        # :absent, :skipped, :failed, or :kept for the identity the
        # installation sends with). vhost_kept is true when the vhost was
        # left in place for another record of the name.
        Result = Data.define(:removal_committed, :lease_error, :sender_cleanup, :vhost_kept) do
          def initialize(vhost_kept: false, **)
            super
          end
        end

        # The provider vhost is keyed by the domain's name, not by the record.
        # It is left in place while an index entry of the name leads to
        # another record (CustomDomain.other_record_for_name), and deleted
        # otherwise.
        #
        # @param domain [Onetime::CustomDomain]
        # @param keep_vhost [Boolean] leave the provider vhost in place without
        #   that lookup. Domains::CollisionResolution reads every record and
        #   passes true for a group that keeps one: the kept record may have no
        #   index entry yet.
        # @param keep_sender_identity [Boolean] skip remote sender deletion only;
        #   destroy! still removes the local domain and its mailer config.
        def initialize(domain:, keep_vhost: false, keep_sender_identity: false)
          @domain               = domain
          @keep_vhost           = keep_vhost
          @keep_sender_identity = keep_sender_identity
        end

        def call
          lock  = Onetime::CustomDomain::MailerConfig.sender_identity_lock(@domain.identifier)
          lease = Onetime::Operations::SenderIdentityLease.new(lock)
          unless lease.acquire
            raise Busy,
              "Another change to the sender configuration of #{@domain.display_domain} is in progress. Try again."
          end

          removal_committed = false
          lease_error       = nil
          sender_cleanup    = :kept
          vhost_kept        = false
          begin
            lease.protect do
              name_lock  = Onetime::CustomDomain.vhost_lock(@domain.display_domain)
              name_lease = Onetime::Operations::SenderIdentityLease.new(name_lock, label: 'Domain vhost')
              unless name_lease.acquire
                raise Busy, "Another change to #{@domain.display_domain} is in progress. Try again."
              end

              name_lease.protect do
                # A failed read raises here: it does not say the domain is gone.
                unless @domain.stored_state_for_org == :stored
                  raise Onetime::RecordNotFound, 'The custom domain moved or was removed'
                end

                vhost_kept        = keep_vhost?
                delete_vhost unless vhost_kept
                lease.check!
                name_lease.check!
                unless @keep_sender_identity
                  sender_cleanup = Onetime::Operations::DeleteSenderDomain.new(mailer_config: @domain.mailer_config).call.outcome
                end
                lease.check!
                name_lease.check!
                remove_record(name_lease)
                removal_committed = true
              end
            end
          rescue Onetime::Operations::SenderIdentityLease::Lost => ex
            raise unless removal_committed

            # A final ownership check cannot undo destruction or bypass the
            # caller's audit/session/index finalization.
            lease_error = ex
          end

          Result.new(
            removal_committed: removal_committed,
            lease_error: lease_error,
            sender_cleanup: sender_cleanup,
            vhost_kept: vhost_kept,
          )
        end

        private

        # A failed lookup raises, before anything is deleted: it does not say
        # that no other record has the name.
        def keep_vhost?
          other = Onetime::CustomDomain.other_record_for_name(@domain) unless @keep_vhost
          return false unless @keep_vhost || other

          OT.info "[Domains::Teardown] #{@domain.display_domain} vhost kept for " \
                  "#{other ? other.extid : 'the record that shares the name'}"
          true
        end

        # destroy! is a cascade of several transactions, none of which checks
        # the name lock, and the lock can expire at any point of it. The
        # record is therefore marked first, in one write that is discarded
        # when the lock is no longer this removal's
        # (CustomDomain#mark_removal_started). A repair, create or transfer
        # that takes the lock later finds the mark and is refused, so the
        # record deleted here is still the one that was checked.
        #
        # A failed destroy! takes the mark back when this call wrote it. A
        # process that stops in between leaves it; removing the domain again
        # finishes the removal, and `domains doctor` reports such a record.
        def remove_record(name_lease)
          marked = mark_removal_started(name_lease)
          begin
            @domain.destroy!
          rescue StandardError
            clear_removal_mark(name_lease) if marked
            raise
          end
        end

        def mark_removal_started(name_lease)
          @domain.mark_removal_started(lease: name_lease)
        rescue Familia::OptimisticLockError => ex
          OT.lw "[Domains::Teardown] #{@domain.display_domain}: #{ex.message}"
          raise Busy, "#{@domain.display_domain} kept changing while its removal started. Try again."
        rescue Onetime::RecordNotFound
          # The record moved or is gone since the last check. A change that
          # did that under this removal's expired lock is a lost lock, and
          # check! says so (Lost). RecordNotFound alone would tell the
          # operator that a domain another organization now has is gone.
          name_lease.check!
          raise
        end

        # Runs while destroy!'s own error is raised, which the caller must
        # get, so nothing is raised from here. Without the lock the mark
        # stays (Lost). RecordNotFound: the record is gone after all.
        def clear_removal_mark(name_lease)
          @domain.clear_removal_mark(lease: name_lease)
        rescue StandardError => ex
          OT.le "[Domains::Teardown] Could not take the removal mark back from #{@domain.display_domain} " \
                "after a failed delete: #{ex.class}: #{ex.message}"
        end

        def delete_vhost
          # A record with no name (a damaged or legacy record) has no virtual
          # host, and a provider call with an empty name asks for nothing
          # this record owns.
          return if @domain.display_domain.to_s.empty?

          strategy = Onetime::DomainValidation::Strategy.for(@domain)
          result   = strategy.delete_vhost(@domain)
          OT.info "[Domains::Teardown.delete_vhost] #{@domain.display_domain} -> #{result && result[:message]}"
          delete_leftover_approximated_vhost(strategy)
        rescue HTTParty::ResponseError, Timeout::Error, Errno::ECONNREFUSED => ex
          OT.le "[Domains::Teardown.delete_vhost error] #{@domain.display_domain} #{ex}"
        end

        # Uses the chore's own reading of the stored vhost
        # (#vhost_state?). When the chore file is removed after the move off
        # approximated is complete, remove this method with it.
        #
        # A domain moved off approximated keeps its vhost there until the
        # remove_orphaned_approximated_vhosts chore deletes it. The chore
        # finds vhosts through the domain record, so once the record is gone
        # nothing would ever delete the vhost. Delete it here instead. The
        # record is being removed, so there is no traffic left to protect.
        def delete_leftover_approximated_vhost(strategy)
          return if strategy.is_a?(Onetime::DomainValidation::ApproximatedStrategy)
          return unless Onetime::DomainValidation::Features.api_configured?
          return unless Onetime::Chores::RemoveOrphanedApproximatedVhosts.new.vhost_state?(@domain)

          result = Onetime::DomainValidation::ApproximatedStrategy.new.delete_vhost(@domain)
          OT.info "[Domains::Teardown.delete_vhost] #{@domain.display_domain} leftover Approximated vhost -> " \
                  "#{result && result[:message]}"
        rescue StandardError => ex
          # Removing a domain that no longer uses Approximated must not
          # depend on Approximated being reachable.
          OT.le "[Domains::Teardown.delete_vhost error] #{@domain.display_domain} leftover Approximated vhost: " \
                "#{ex.class}: #{ex.message}"
        end
      end
    end
  end
end
