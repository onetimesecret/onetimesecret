# lib/onetime/jobs/scheduled/unverified_expiry_job.rb
#
# frozen_string_literal: true

require_relative '../scheduled_job'

module Onetime
  module Jobs
    module Scheduled
      # Removes the accounts that were never verified once their deadline
      # has passed (Onetime::Customer::Features::UnverifiedExpiration).
      #
      # The work is Auth::Operations::Customers::ExpireUnverified, which
      # removes each account through the customer purge. This job only
      # schedules it and reports the counts.
      #
      # Configuration:
      #   jobs.unverified_expiry.enabled: true
      #   jobs.unverified_expiry.check_interval: '1h'
      #   jobs.unverified_expiry.batch_size: 100
      #
      # Disabled when authentication is off or the account TTL is zero.
      class UnverifiedExpiryJob < ScheduledJob
        DEFAULT_INTERVAL   = '1h'
        DEFAULT_BATCH_SIZE = 100

        class << self
          def schedule(scheduler)
            return unless enabled?

            interval = OT.conf.get('jobs.unverified_expiry.check_interval', nil) || DEFAULT_INTERVAL
            scheduler_logger.info "[UnverifiedExpiryJob] Scheduling with interval: #{interval}"

            every(scheduler, interval, overlap: false) { perform }
          end

          # @return [Hash] {expired:, deferred:, kept:, adopted:}, or
          #   {skipped: true} when expiry is off or the auth mode is not
          #   settled
          def perform
            return { skipped: true } unless enabled?

            require 'auth/operations/customers/expire_unverified'

            result = Auth::Operations::Customers::ExpireUnverified.new(dry_run: false, limit: batch_size).call
            report = {
              expired: result.count(:expired),
              deferred: result.count(:deferred),
              kept: [:verified, :account_verified, :cancelled].sum { |status| result.count(status) },
              adopted: result.adopted,
            }
            scheduler_logger.info "[UnverifiedExpiryJob] #{report}" if report.values.any?(&:positive?)
            report
          rescue Auth::Operations::Customers::ExpireUnverified::AuthModeError => ex
            scheduler_logger.warn "[UnverifiedExpiryJob] #{ex.message}"
            { skipped: true }
          end

          private

          def enabled?
            # Disabled authentication replaces unverified_signups with false.
            OT.conf.get('site.authentication.enabled', nil) == true &&
              OT.conf.get('jobs.unverified_expiry.enabled', nil) != false &&
              Onetime::Customer.unverified_account_ttl.positive?
          end

          def batch_size
            size = OT.conf.get('jobs.unverified_expiry.batch_size', nil).to_i
            size.positive? ? size : DEFAULT_BATCH_SIZE
          end

          # A deferred record is one whose purge did not complete.
          def partial_failure(report)
            deferred = report[:deferred].to_i
            deferred.positive? ? "#{deferred} unverified account(s) could not be removed" : nil
          end
        end
      end
    end
  end
end
