# lib/onetime/operations/demo_status.rb
#
# frozen_string_literal: true

require_relative '../jobs/scheduled/demo_purge_job'
require_relative '../mail'

module Onetime
  module Operations
    # Operator-only. The public notice needs just the configured interval.
    module DemoStatus
      def self.call
        mode = Onetime.demo_mode
        return { enabled: false } unless mode.enabled?

        scheduler    = Jobs::JobRun.scheduler
        run          = Jobs::JobRun.read('demo_purge')
        last_success = Familia.dbclient.get(Jobs::Scheduled::DemoPurgeJob::LAST_SUCCESS)
        {
          enabled: true,
          purge_interval: mode.purge_interval,
          scheduler_alive: scheduler['alive'],
          schedule: Jobs::JobRun.state_for(run, scheduler),
          last_success_at: last_success&.to_i,
          mail_transport: Onetime::Mail::Mailer.backend_provider,
          mail_allowed_domains: mode.mail_allowed_domains,
          billing_enabled: Onetime.billing_config.enabled?,
        }
      end
    end
  end
end
