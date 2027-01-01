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
#                                 scored by submission time). Written since
#                                 Oct 2025, in the default Familia database.
#   - onetime:feedback            the same messages under the pre-Oct-2025
#                                 key (`class_sorted_set :values, dbkey
#                                 'onetime:feedback'`, and before that the
#                                 Onetime::Feedback module's sorted set).
#   - feedback:submissions:{ip}   rate limit counters (short TTL)
#   - feedback:locked:{ip}        rate limit lockout flags (short TTL)
#
# Use only the configured Familia database. Other logical databases on
# the same server may belong to different applications or installations.
#
# The v0.27.0 version of this migration also reported on DB 11, where
# releases up to v0.23 kept the messages unless REDIS_DBS_FEEDBACK named a
# different number. That report was not a real check: it read the default
# database twice, so "(db 11): absent" was printed even when messages were
# there. If this installation ran v0.23 or earlier, look for them yourself.
# Set OLD_DB to 11, or to the number that REDIS_DBS_FEEDBACK had:
#
#   valkey-cli -n "${OLD_DB:?}" EXISTS feedback:instances onetime:feedback
#
# Before you delete a key there, make sure that no other application or
# installation uses that database.
#
# Deletion is irreversible. To keep the messages, export both sorted sets
# first. Connect valkey-cli to the same server as the application and set
# APP_DB to its configured database number before running these commands.
#
#   valkey-cli -n "${APP_DB:?}" ZRANGE feedback:instances 0 -1 WITHSCORES > feedback-export.txt
#   valkey-cli -n "${APP_DB:?}" ZRANGE onetime:feedback 0 -1 WITHSCORES > feedback-legacy-export.txt
#
# Preview first. Use --run only after reviewing the preview and exports.
#   bin/ots migrate migrations/2026-11-29/20261129_01_remove_feedback_data.rb
#   bin/ots migrate migrations/2026-11-29/20261129_01_remove_feedback_data.rb --run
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
      # Familia's default `instances` collection). Oct 2025 onward.
      INSTANCES_KEY = 'feedback:instances'

      # Pre-Oct-2025 key of the same messages (`class_sorted_set :values,
      # dbkey 'onetime:feedback'`, and the older Onetime::Feedback module).
      LEGACY_KEY = 'onetime:feedback'

      MESSAGE_KEYS = [INSTANCES_KEY, LEGACY_KEY].freeze

      # Key patterns written by Onetime::Security::FeedbackRateLimiter.
      RATE_LIMIT_PATTERNS = %w[feedback:submissions:* feedback:locked:*].freeze

      SCAN_BATCH   = 500
      DELETE_BATCH = 500

      def prepare
        @client = Familia.dbclient
      end

      def migration_needed?
        return true if MESSAGE_KEYS.any? { |key| @client.exists?(key) }

        RATE_LIMIT_PATTERNS.any? do |pattern|
          @client.scan_each(match: pattern, count: SCAN_BATCH).first
        end
      end

      def migrate
        run_mode_banner

        MESSAGE_KEYS.each { |key| remove_messages(key) }
        RATE_LIMIT_PATTERNS.each { |pattern| remove_pattern(pattern) }

        print_summary do |mode|
          @stats.each { |key, value| info "  #{key}: #{value}" }
          info ''
          info(mode == :dry_run ? 'Re-run with --run to delete these keys.' : 'Feedback data removed.')
        end

        true
      end

      private

      def remove_messages(key)
        unless @client.exists?(key)
          info "#{key} (default db): absent, nothing to delete"
          return
        end

        # The sets are sorted sets; a stray value of another type under the
        # legacy name still goes, counted as zero messages.
        entries = @client.type(key) == 'zset' ? @client.zcard(key) : 0
        if dry_run?
          info "[DRY RUN] would DEL #{key} (default db, #{entries} feedback messages)"
          track_stat(:would_delete_messages, entries)
          track_stat(:would_delete_message_keys, 1)
          return
        end

        @client.del(key)
        info "Deleted #{key} (default db, #{entries} feedback messages)"
        track_stat(:deleted_messages, entries)
        track_stat(:deleted_message_keys, 1)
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
