# try/migrations/remove_feedback_data_try.rb
#
# frozen_string_literal: true

# Tests for migrations/2026-11-29/20261129_01_remove_feedback_data.rb
#
# Real-Valkey coverage (no mocks) for the cleanup of the removed feedback
# feature's keys:
#   - feedback:instances and the feedback rate limit keys are seeded raw, as
#     an install that ran the feedback feature has them
#   - the pre-Oct-2025 key onetime:feedback is seeded in the default database
#     and in DB 11 (the historical redis.dbs.feedback), as older installs
#     have it
#   - a dry run changes nothing and counts what it would delete
#   - the run deletes every seeded key and leaves unrelated keys alone
#   - after the run the migration is no longer needed
#
# Run: tests/lanes/run unit --only try/migrations/remove_feedback_data_try.rb

require_relative '../support/test_models'
require 'familia/migration'
require_relative '../../migrations/2026-11-29/20261129_01_remove_feedback_data'

OT.boot! :test

Familia.dbclient.flushdb
OT.info 'Cleaned Redis for remove feedback data migration test run'

MIG = Onetime::Migrations::RemoveFeedbackData

@client    = Familia.dbclient
@legacy    = Familia.dbclient(MIG::LEGACY_DB)
# flushdb above only clears the default database; clear our keys in DB 11.
@legacy.del(*MIG::MESSAGE_KEYS)
@now       = Time.now.to_i
@unrelated = 'invite_attempts:198.51.100.7'

def migration(run:)
  m = MIG.new(run: run)
  m.prepare
  m
end

## Setup: nothing to do on an empty database
migration(run: false).migration_needed?
#=> false

## The legacy key and DB are the ones older releases used
[MIG::LEGACY_KEY, MIG::LEGACY_DB, MIG::MESSAGE_KEYS]
#=> ['onetime:feedback', 11, ['feedback:instances', 'onetime:feedback']]

## migration_needed? is true for a legacy onetime:feedback set in DB 11 alone
@legacy.zadd(MIG::LEGACY_KEY, @now - 20, 'legacy db11 message one')
@legacy.zadd(MIG::LEGACY_KEY, @now - 30, 'legacy db11 message two')
[migration(run: false).migration_needed?, @client.exists?(MIG::LEGACY_KEY), @legacy.zcard(MIG::LEGACY_KEY)]
#=> [true, false, 2]

## Setup: seed the feedback set, rate limit keys and an unrelated key
@client.zadd(MIG::INSTANCES_KEY, @now, 'first message')
@client.zadd(MIG::INSTANCES_KEY, @now + 1, 'second message')
@client.setex('feedback:submissions:198.51.100.7', 600, '2')
@client.setex('feedback:submissions:no-client-ip', 600, '1')
@client.setex('feedback:locked:203.0.113.9', 600, '1')
@client.setex(@unrelated, 600, '1')
[@client.zcard(MIG::INSTANCES_KEY), @client.exists?('feedback:locked:203.0.113.9')]
#=> [2, true]

## migration_needed? is true while feedback keys exist
migration(run: false).migration_needed?
#=> true

## Setup: seed the legacy onetime:feedback set in the default DB too
@client.zadd(MIG::LEGACY_KEY, @now - 10, 'legacy default-db message')
@legacy.setex(@unrelated, 600, '1')
[@client.zcard(MIG::LEGACY_KEY), @legacy.zcard(MIG::LEGACY_KEY)]
#=> [1, 2]

# --- Dry run ---

## Dry run completes and counts the messages (both keys, both DBs) and rate limit keys
@dry = migration(run: false)
[@dry.migrate, @dry.stats[:would_delete_messages], @dry.stats[:would_delete_message_keys], @dry.stats[:would_delete_rate_limit_keys]]
#=> [true, 5, 3, 3]

## Dry run changes nothing
[@client.zcard(MIG::INSTANCES_KEY), @client.exists?('feedback:submissions:198.51.100.7'), @client.exists?('feedback:locked:203.0.113.9')]
#=> [2, true, true]

## Dry run leaves the legacy sets alone
[@client.zcard(MIG::LEGACY_KEY), @legacy.zcard(MIG::LEGACY_KEY)]
#=> [1, 2]

# --- Actual run ---

## The run deletes the messages and every rate limit key
@run = migration(run: true)
[@run.migrate, @run.stats[:deleted_messages], @run.stats[:deleted_message_keys], @run.stats[:deleted_rate_limit_keys]]
#=> [true, 5, 3, 3]

## No feedback keys remain
[@client.exists?(MIG::INSTANCES_KEY), @client.scan_each(match: 'feedback:*').to_a]
#=> [false, []]

## The legacy onetime:feedback set is gone from the default DB and DB 11
[@client.exists?(MIG::LEGACY_KEY), @legacy.exists?(MIG::LEGACY_KEY), @legacy.exists?(MIG::INSTANCES_KEY)]
#=> [false, false, false]

## Unrelated keys are left alone, in both databases
[@client.exists?(@unrelated), @legacy.exists?(@unrelated)]
#=> [true, true]

## The migration is no longer needed
migration(run: false).migration_needed?
#=> false

## A rerun is a no-op
@again = migration(run: true)
[@again.migrate, @again.stats[:deleted_messages], @again.stats[:deleted_rate_limit_keys]]
#=> [true, 0, 0]

## Teardown
@client.del(@unrelated)
@legacy.del(@unrelated)
[@client.exists?(@unrelated), @legacy.exists?(@unrelated)]
#=> [false, false]
