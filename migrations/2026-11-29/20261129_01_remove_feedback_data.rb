# migrations/2026-11-29/20261129_01_remove_feedback_data.rb
#
# frozen_string_literal: true

#
# Delete the stored data of the removed end-user feedback feature.
#
# The feedback feature (POST /api/v3/feedback, the /feedback page, the
# Onetime::Feedback model and Onetime::Security::FeedbackRateLimiter) was
# removed. Nothing reads or writes its keys anymore, so they only take up
# memory. This migration deletes them:
#
#   - feedback:instances          the class-level sorted set of submitted
#                                 messages (Onetime::Feedback.instances,
#                                 scored by submission time)
#   - feedback:submissions:{ip}   rate limit counters (short TTL)
#   - feedback:locked:{ip}        rate limit lockout flags (short TTL)
#
# The rate limit keys expire on their own within the hour; deleting them is
# a courtesy so the keyspace is clean right away. All three lived in the
# default Familia database (the model set no logical_database, and
# redis.dbs.feedback was informational only).
#
# The deleted feedback messages cannot be restored, so the migration is not
# reversible. Export feedback:instances first if you want to keep them:
#
#   valkey-cli ZRANGE feedback:instances 0 -1 WITHSCORES > feedback-export.txt
#
# Equivalent manual cleanup, for installs that prefer not to run migrations:
#
#   valkey-cli DEL feedback:instances
#   valkey-cli --scan --pattern 'feedback:submissions:*' | xargs -r valkey-cli DEL
#   valkey-cli --scan --pattern 'feedback:locked:*' | xargs -r valkey-cli DEL
#
# Usage:
#   bin/ots migrate 20261129_01_remove_feedback_data           # Preview
#   bin/ots migrate --run 20261129_01_remove_feedback_data     # Execute
#
require 'familia/migration'

module Onetime
  module Migrations
    # Delete the keys left behind by the removed feedback feature.
    class RemoveFeedbackData < Familia::Migration::Base
      self.migration_id = '20261129_01_remove_feedback_data'
      self.description  = 'Delete stored feedback messages and feedback rate limit keys'
      self.dependencies = []

      # Class-level sorted set of Onetime::Feedback (prefix "feedback",
      # Familia's default `instances` collection).
      INSTANCES_KEY = 'feedback:instances'

      # Key patterns written by Onetime::Security::FeedbackRateLimiter.
      RATE_LIMIT_PATTERNS = %w[feedback:submissions:* feedback:locked:*].freeze

      SCAN_BATCH   = 500
      DELETE_BATCH = 500

      def prepare
        @client = Familia.dbclient
      end

      def migration_needed?
        return true if @client.exists?(INSTANCES_KEY)

        RATE_LIMIT_PATTERNS.any? do |pattern|
          @client.scan_each(match: pattern, count: SCAN_BATCH).first
        end
      end

      def migrate
        run_mode_banner

        remove_instances
        RATE_LIMIT_PATTERNS.each { |pattern| remove_pattern(pattern) }

        print_summary do |mode|
          @stats.each { |key, value| info "  #{key}: #{value}" }
          info ''
          info(mode == :dry_run ? 'Re-run with --run to delete these keys.' : 'Feedback data removed.')
        end

        true
      end

      private

      def remove_instances
        unless @client.exists?(INSTANCES_KEY)
          info "#{INSTANCES_KEY}: absent, nothing to delete"
          return
        end

        entries = @client.zcard(INSTANCES_KEY)
        if dry_run?
          info "[DRY RUN] would DEL #{INSTANCES_KEY} (#{entries} feedback messages)"
          track_stat(:would_delete_messages, entries)
          return
        end

        @client.del(INSTANCES_KEY)
        info "Deleted #{INSTANCES_KEY} (#{entries} feedback messages)"
        track_stat(:deleted_messages, entries)
      end

      # Collect first, then delete: deleting during SCAN is safe in Valkey,
      # but collecting keeps the dry-run and run paths counting the same keys.
      def remove_pattern(pattern)
        keys = []
        @client.scan_each(match: pattern, count: SCAN_BATCH) { |key| keys << key }
        keys.uniq!

        if keys.empty?
          info "#{pattern}: no keys"
          return
        end

        if dry_run?
          info "[DRY RUN] would DEL #{keys.size} key(s) matching #{pattern}"
          track_stat(:would_delete_rate_limit_keys, keys.size)
          return
        end

        keys.each_slice(DELETE_BATCH) { |batch| @client.del(*batch) }
        info "Deleted #{keys.size} key(s) matching #{pattern}"
        track_stat(:deleted_rate_limit_keys, keys.size)
      end
    end
  end
end
