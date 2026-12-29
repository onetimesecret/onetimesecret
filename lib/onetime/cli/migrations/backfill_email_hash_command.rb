# lib/onetime/cli/migrations/backfill_email_hash_command.rb
#
# frozen_string_literal: true

# Backfill email_hash for existing Organization records in Redis.
#
# The email_hash is an HMAC-SHA256 hash of the verified account email, used for
# cross-region subscription federation. This command populates the field
# for organizations created before the federation feature was added.
#
# Usage:
#   bin/ots migrations backfill-email-hash           # Dry run (default)
#   bin/ots migrations backfill-email-hash --run     # Execute backfill
#   bin/ots migrations backfill-email-hash --verbose # Show each organization
#
# @see https://github.com/onetimesecret/onetimesecret/issues/2471

require 'onetime/utils/email_hash'

module Onetime
  module CLI
    class BackfillEmailHashCommand < Command
      desc 'Backfill email_hash for existing organizations'

      option :run,
        type: :boolean,
        default: false,
        desc: 'Execute backfill (default is dry-run)'

      option :verbose,
        type: :boolean,
        default: false,
        aliases: ['v'],
        desc: 'Show detailed progress for each organization'

      option :help,
        type: :boolean,
        default: false,
        aliases: ['h'],
        desc: 'Show help message'

      def call(run: false, verbose: false, help: false, **)
        return show_usage_help if help

        boot_application!

        puts "\nOrganization Email Hash Backfill"
        puts '=' * 60

        return unless verify_federation_configured!

        all_org_ids = find_all_organizations
        return if all_org_ids.empty?

        total_orgs = all_org_ids.size
        dry_run    = !run
        print_mode_banner(dry_run)

        stats = { total: 0, updated: 0, skipped_no_email: 0, skipped_has_hash: 0, errors: [] }

        all_org_ids.each_with_index do |objid, idx|
          process_organization(objid, idx, total_orgs, stats, dry_run, verbose)
        end

        print_results(stats, dry_run, verbose)
        print_next_steps(dry_run, stats[:updated])
      end

      private

      def verify_federation_configured!
        Onetime::Utils::EmailHash.compute('test@example.com')
        true
      rescue Onetime::Problem => ex
        puts "\nConfiguration Error: #{ex.message}"
        puts "\nTo configure, set FEDERATION_SECRET in your environment"
        puts 'or add site.federation_secret to your config file.'
        false
      end

      def find_all_organizations
        all_org_ids = Onetime::Organization.instances.all

        if all_org_ids.empty?
          puts "\nNo organizations found in Redis."
        else
          puts "\nDiscovered #{all_org_ids.size} organizations"
        end

        all_org_ids
      end

      def print_mode_banner(dry_run)
        return unless dry_run

        puts "\nDRY RUN MODE - No changes will be made"
        puts "To execute backfill, run with --run flag\n"
      end

      def process_organization(objid, idx, total_orgs, stats, dry_run, verbose)
        stats[:total] += 1
        org            = Onetime::Organization.load(objid)

        unless org
          stats[:errors] << "#{objid}: Organization not found"
          return
        end

        previous = org.email_hash
        expected = Onetime::Utils::EmailHash.for_account(org.federation_owner)
        revoke   = org.subscription_federated? && (expected.nil? || previous != expected)
        if !revoke && previous.to_s == expected.to_s
          stats[expected ? :skipped_has_hash : :skipped_no_email] += 1
          return
        end

        unless dry_run
          revoke_federated_grant!(org) if revoke
          org.email_hash           = expected
          org.email_hash_synced_at = Time.now.utc.strftime('%Y-%m-%d@%H:%MZ')
          changed                  = [:email_hash, :email_hash_synced_at]
          if revoke
            # What revoke_federated_grant! clears after it saves the free plan.
            changed.push(
              :subscription_federated_at,
              :subscription_synced_at,
              :subscription_sync_version,
              :federation_notification_dismissed_at,
            )
          end
          org.persist_fields!(*changed)
        end
        puts "  [#{idx + 1}/#{total_orgs}] #{dry_run ? 'Would reconcile' : 'Reconciled'}: #{org.extid}" if verbose
        stats[:updated] += 1
        print_progress(stats[:total], total_orgs, verbose)
      rescue StandardError => ex
        record_error(org, objid, ex, idx, total_orgs, stats)
      end

      def revoke_federated_grant!(org)
        # Materialization saves the org. Keep the old identity and marker until
        # the membership cascade completes so a failed run remains retryable.
        free_plan = Billing::Plan.load_from_config(Billing::Metadata::FREE_PLAN_ID)
        raise 'Free plan configuration missing' unless free_plan

        org.planid                  = Billing::Metadata::FREE_PLAN_ID
        org.subscription_status     = 'canceled'
        org.subscription_period_end = nil
        org.complimentary           = nil
        raise 'Free tier materialization failed' unless org.materialize_entitlements_from_config(free_plan)

        cascade = org.rematerialize_all_memberships!
        raise "Membership materialization failed: #{cascade[:failed_ids]}" unless cascade[:failed].zero?

        org.clear_federated_status!
        org.subscription_synced_at               = nil
        org.subscription_sync_version            = nil
        org.federation_notification_dismissed_at = nil
      end

      def record_error(org, objid, ex, idx, total_orgs, stats)
        error_msg = "#{org&.extid || objid}: #{ex.message}"
        stats[:errors] << error_msg
        puts "  [#{idx + 1}/#{total_orgs}] Error: #{error_msg}"
        OT.le "[BackfillEmailHash] Error for #{objid}: #{ex.message}"
      end

      def print_progress(current, total, verbose)
        return if verbose
        return unless (current % 50).zero?

        print "\r  Progress: #{current}/#{total} organizations processed"
      end

      def print_results(stats, dry_run, verbose)
        print "\r" + (' ' * 80) + "\r" unless verbose

        puts "\n" + ('=' * 60)
        puts "Backfill #{dry_run ? 'Preview' : 'Complete'}"
        puts '=' * 60
        puts "\nStatistics:"
        puts "  Total organizations:        #{stats[:total]}"
        puts "  Updated:                    #{stats[:updated]}"
        puts "  Skipped (no mailbox proof): #{stats[:skipped_no_email]}"
        puts "  Skipped (already current): #{stats[:skipped_has_hash]}"

        return unless stats[:errors].any?

        puts "\n  Errors:                     #{stats[:errors].size}"
        return unless verbose

        puts "\n  Error details:"
        stats[:errors].each { |err| puts "    - #{err}" }
      end

      def print_next_steps(dry_run, updated_count)
        return unless dry_run && updated_count > 0

        puts <<~MESSAGE

          To execute backfill, run:
            bin/ots migrations backfill-email-hash --run

        MESSAGE
      end

      def show_usage_help
        puts <<~USAGE

          Organization Email Hash Backfill

          Usage:
            bin/ots migrations backfill-email-hash [options]

          Description:
            Backfills email_hash for existing Organization records in Redis.
            The email_hash is an HMAC-SHA256 hash of the verified account email, used for
            cross-region subscription federation.

          Options:
            --run                 Execute backfill (default is dry-run)
            --verbose, -v         Show detailed progress for each organization
            --help, -h            Show this help message

          Examples:
            # Preview backfill (dry run)
            bin/ots migrations backfill-email-hash

            # Execute backfill
            bin/ots migrations backfill-email-hash --run

            # Execute with verbose output
            bin/ots migrations backfill-email-hash --run --verbose

          Notes:
            - Command is idempotent (safe to run multiple times)
            - Clears stale hashes when the owner has no mailbox proof
            - Revokes federated benefits when the identity changes or is absent
            - Leaves direct subscriptions unchanged
            - Requires FEDERATION_SECRET to be configured

        USAGE
        true
      end
    end

    register 'migrations backfill-email-hash', BackfillEmailHashCommand
  end
end
