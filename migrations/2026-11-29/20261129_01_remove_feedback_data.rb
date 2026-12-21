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
#                                 Older releases kept it in DB 11 (the
#                                 historical redis.dbs.feedback default, see
#                                 commit 08136920c4) or in the default
#                                 database, so both are checked.
#   - feedback:submissions:{ip}   rate limit counters (short TTL)
#   - feedback:locked:{ip}        rate limit lockout flags (short TTL)
#
# The message sets are checked in the default database and in DB 11; the
# rate limit keys only ever lived in the default database. The rate limit
# keys expire on their own within the hour; deleting them is a courtesy so
# the keyspace is clean right away. When the default database is DB 11 it
# is checked once.
#
# The deleted feedback messages cannot be restored, so the migration is not
# reversible. Export them first if you want to keep them:
#
#   valkey-cli ZRANGE feedback:instances 0 -1 WITHSCORES > feedback-export.txt
#   valkey-cli ZRANGE onetime:feedback 0 -1 WITHSCORES > feedback-legacy-export.txt
#   valkey-cli -n 11 ZRANGE feedback:instances 0 -1 WITHSCORES > feedback-db11-export.txt
#   valkey-cli -n 11 ZRANGE onetime:feedback 0 -1 WITHSCORES > feedback-legacy-db11-export.txt
#
# If a previous --run recorded this migration as applied or skipped, it
# may have missed DB 11. Preview it by file path (below) to check.
# The runner will not repeat a recorded write. Leave the registry intact.
# After confirming the database and exporting any messages you need,
# use only the DB 11 cleanup command below for leftover feedback there.
#
# Equivalent manual cleanup, for installs that prefer not to run migrations
# (add -n <db> if your default database is not 0):
#
#   valkey-cli DEL feedback:instances onetime:feedback
#   valkey-cli -n 11 DEL feedback:instances onetime:feedback
#   valkey-cli --scan --pattern 'feedback:submissions:*' | xargs -r valkey-cli DEL
#   valkey-cli --scan --pattern 'feedback:locked:*' | xargs -r valkey-cli DEL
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

      # Every key that held feedback messages, checked in each database below.
      MESSAGE_KEYS = [INSTANCES_KEY, LEGACY_KEY].freeze

      # Database the feedback set used in older releases (the historical
      # redis.dbs.feedback default). Checked besides the default database.
      LEGACY_DB = 11

      # Key patterns written by Onetime::Security::FeedbackRateLimiter.
      RATE_LIMIT_PATTERNS = %w[feedback:submissions:* feedback:locked:*].freeze

      SCAN_BATCH   = 500
      DELETE_BATCH = 500

      def prepare
        @client = Familia.dbclient
      end

      def migration_needed?
        each_message_target do |client, _label, key|
          return true if client.exists?(key)
        end

        RATE_LIMIT_PATTERNS.any? do |pattern|
          @client.scan_each(match: pattern, count: SCAN_BATCH).first
        end
      end

      def migrate
        run_mode_banner

        each_message_target { |client, label, key| remove_messages(client, label, key) }
        RATE_LIMIT_PATTERNS.each { |pattern| remove_pattern(pattern) }

        print_summary do |mode|
          @stats.each { |key, value| info "  #{key}: #{value}" }
          info ''
          info(mode == :dry_run ? 'Re-run with --run to delete these keys.' : 'Feedback data removed.')
        end

        true
      end

      private

      # The app's connection provider always returns a default-DB client,
      # even for Familia.dbclient(11). Use a separate connection so we never
      # SELECT on a pooled client. Check DB 11 before changing the default DB.
      def each_message_target
        unless Integer(@client.connection.fetch(:db)) == LEGACY_DB
          with_legacy_client do |legacy|
            MESSAGE_KEYS.each { |key| yield legacy, "db #{LEGACY_DB}", key }
          end
        end

        MESSAGE_KEYS.each { |key| yield @client, 'default db', key }
      end

      # Familia's isolated client changes the URI path, but a ?db= query
      # overrides that path. Set the database after resolving all URI options.
      def with_legacy_client
        legacy = Redis.new(Familia.uri.conf.merge(db: LEGACY_DB))
        yield legacy
      ensure
        legacy&.close
      end

      def remove_messages(client, label, key)
        unless client.exists?(key)
          info "#{key} (#{label}): absent, nothing to delete"
          return
        end

        # The sets are sorted sets; a stray value of another type under the
        # legacy name still goes, counted as zero messages.
        entries = client.type(key) == 'zset' ? client.zcard(key) : 0
        if dry_run?
          info "[DRY RUN] would DEL #{key} (#{label}, #{entries} feedback messages)"
          track_stat(:would_delete_messages, entries)
          track_stat(:would_delete_message_keys, 1)
          return
        end

        client.del(key)
        info "Deleted #{key} (#{label}, #{entries} feedback messages)"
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
