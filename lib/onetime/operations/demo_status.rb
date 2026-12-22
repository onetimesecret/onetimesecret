# lib/onetime/operations/demo_status.rb
#
# frozen_string_literal: true

require_relative '../jobs/scheduled/demo_purge_job'
require_relative '../mail'

module Onetime
  module Operations
    # Operator-only. The public notice needs just the configured interval.
    module DemoStatus
      # A sweep runs every interval, so two intervals without a successful
      # one means sweeps are failing, leaving receipts behind, or not running.
      OVERDUE_INTERVALS = 2

      def self.call
        mode = Onetime.demo_mode
        return { enabled: false } unless mode.enabled?

        scheduler    = Jobs::JobRun.scheduler
        run          = Jobs::JobRun.read('demo_purge')
        last_success = Familia.dbclient.get(Jobs::Scheduled::DemoPurgeJob::LAST_SUCCESS)&.to_i
        {
          enabled: true,
          purge_interval: mode.purge_interval,
          scheduler_alive: scheduler['alive'],
          schedule: Jobs::JobRun.state_for(run, scheduler),
          last_success_at: last_success,
          purge_overdue: purge_overdue?(mode.purge_interval, last_success || scheduler['started_at']),
          mail_transport: Onetime::Mail::Mailer.backend_provider,
          mail_allowed_domains: mode.mail_allowed_domains,
          billing_enabled: Onetime.billing_config.enabled?,
        }
      end

      # @param since [Integer, nil] the last successful sweep, or the
      #   scheduler's start while none has succeeded; nil when there is
      #   neither, which the scheduler fields already report
      # @return [Boolean]
      def self.purge_overdue?(interval, since)
        !since.nil? && Familia.now.to_i - since.to_i > OVERDUE_INTERVALS * interval
      end
      private_class_method :purge_overdue?
    end
  end
end
