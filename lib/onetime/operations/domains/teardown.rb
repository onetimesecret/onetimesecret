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
      class Teardown
        class Busy < StandardError; end

        # Only returned after destroy! completes. Earlier failures propagate;
        # they do not imply that preceding provider calls had no side effects.
        # Commitment describes local destruction, not successful remote cleanup.
        # sender_cleanup is :kept when keep_sender_identity skipped the remote
        # deletion, otherwise the DeleteSenderDomain outcome (:deleted,
        # :absent, :skipped, or :failed).
        Result = Data.define(:removal_committed, :lease_error, :sender_cleanup)

        # @param domain [Onetime::CustomDomain]
        # @param keep_vhost [Boolean] leave the provider vhost in place. The
        #   vhost is keyed by the domain's name, not by the record, so a
        #   caller removing one of several records that share a name passes
        #   true to keep it for the record that stays
        #   (Domains::CollisionResolution). The default deletes it.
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

                if @keep_vhost
                  OT.info "[Domains::Teardown] #{@domain.display_domain} vhost kept for the record that shares the name"
                else
                  delete_vhost
                end
                lease.check!
                name_lease.check!
                unless @keep_sender_identity
                  sender_cleanup = Onetime::Operations::DeleteSenderDomain.new(mailer_config: @domain.mailer_config).call.outcome
                end
                lease.check!
                name_lease.check!
                @domain.destroy!
                removal_committed = true
              end
            end
          rescue Onetime::Operations::SenderIdentityLease::Lost => ex
            raise unless removal_committed

            # A final ownership check cannot undo destruction or bypass the
            # caller's audit/session/index finalization.
            lease_error = ex
          end

          Result.new(removal_committed: removal_committed, lease_error: lease_error, sender_cleanup: sender_cleanup)
        end

        private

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
