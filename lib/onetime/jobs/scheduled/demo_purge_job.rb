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

        def self.perform
          return { skipped: true } unless Onetime.demo_mode.enabled?

          cutoff = Familia.now.to_f
          count  = 0
          prefix = "#{Onetime::Receipt.prefix}:"
          Onetime::Receipt.dbclient.scan_each(match: "#{prefix}*:object", count: 100) do |key|
            id      = key.delete_prefix(prefix).delete_suffix(':object')
            receipt = Onetime::Receipt.load(id)
            next unless receipt && receipt.demo_ttl.to_i.positive? && receipt.created.to_f < cutoff
            next unless receipt.identifier == id && purge_secret(receipt)

            purge_receipt(receipt)
            count += 1
          end

          Familia.dbclient.set(LAST_SUCCESS, Familia.now.to_i)
          scheduler_logger.info "[DemoPurgeJob] Removed #{count} demo receipts"
          { removed: count }
        end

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
