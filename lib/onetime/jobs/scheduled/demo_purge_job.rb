# lib/onetime/jobs/scheduled/demo_purge_job.rb
#
# frozen_string_literal: true

require_relative '../scheduled_job'

module Onetime
  module Jobs
    module Scheduled
      class DemoPurgeJob < ScheduledJob
        LAST_SUCCESS = 'demo:purge:last_success'

        def self.schedule(scheduler)
          return unless Onetime.demo_mode.enabled?

          every(scheduler, "#{Onetime.demo_mode.purge_interval}s", overlap: false) { perform }
        end

        # One receipt that cannot be read or removed does not end the sweep:
        # it is logged and counted, and the run is recorded as 'partial'
        # (see partial_failure). LAST_SUCCESS is written only by a sweep that
        # left nothing behind.
        #
        # @return [Hash] {removed:, failed:}, or {skipped: true} when demo
        #   mode is off
        def self.perform
          return { skipped: true } unless Onetime.demo_mode.enabled?

          cutoff  = Familia.now.to_f
          removed = 0
          failed  = 0
          prefix  = "#{Onetime::Receipt.prefix}:"
          Onetime::Receipt.dbclient.scan_each(match: "#{prefix}*:object", count: 100) do |key|
            id       = key.delete_prefix(prefix).delete_suffix(':object')
            removed += 1 if purge(id, cutoff)
          rescue Redis::BaseConnectionError
            raise # the datastore is gone, not one record: the whole run fails
          rescue StandardError => ex
            failed += 1
            log_failure(id, ex)
          end

          Familia.dbclient.set(LAST_SUCCESS, Familia.now.to_i) if failed.zero?
          scheduler_logger.info "[DemoPurgeJob] Removed #{removed} demo receipts, #{failed} failed"
          { removed: removed, failed: failed }
        end

        # @return [Boolean] true when the receipt was a demo share and is gone
        def self.purge(id, cutoff)
          receipt = Onetime::Receipt.load(id)
          return false unless receipt && receipt.demo_ttl.to_i.positive? && receipt.created.to_f < cutoff
          return false unless receipt.identifier == id && purge_secret(receipt)

          purge_receipt(receipt)
          true
        end
        private_class_method :purge

        # A receipt identifier opens the receipt page, so the log carries the
        # short form only, also where the error message quotes the full one.
        def self.log_failure(id, error)
          short = id.to_s.slice(0, 8)
          scheduler_logger.error(
            "[DemoPurgeJob] Could not remove receipt #{short}: " \
            "#{error.class}: #{error.message.to_s.gsub(id.to_s, short)}",
          )
        end
        private_class_method :log_failure

        # Receipts the sweep could not remove (ScheduledJob.run_outcome).
        def self.partial_failure(report)
          failed = report[:failed].to_i
          failed.positive? ? "#{failed} demo receipt(s) could not be removed" : nil
        end
        private_class_method :partial_failure

        # A reveal or another scheduler may win the atomic burn. Leave that
        # receipt alone while the winning operation finishes its transition.
        def self.purge_secret(receipt)
          return true if receipt.secret_identifier.to_s.empty?

          secret = receipt.load_secret
          return true unless secret&.exists?
          return false if secret.account_mechanics? || secret.receipt_identifier != receipt.identifier

          secret.burned!(actor_context: { actor: 'system' })
        end
        private_class_method :purge_secret

        def self.purge_receipt(receipt)
          unless receipt.guest_created?
            owner = receipt.load_owner
            if owner&.exists?
              index = owner.receipts
              index.dbclient.zrem(index.dbkey, Onetime::Receipt.stored_member_forms(receipt.identifier))
            end
          end
          Onetime::Receipt.remove_from_expiration_timeline(receipt.identifier)
          receipt.destroy!
        end
        private_class_method :purge_receipt
      end
    end
  end
end
