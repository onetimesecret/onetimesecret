# try/migrations/remove_feedback_data_try.rb
#
# frozen_string_literal: true

# Tests for migrations/2026-11-29/20261129_01_remove_feedback_data.rb
#
# Real-Valkey coverage (no mocks) for the cleanup of the removed feedback
# feature's keys:
#   - feedback:instances and the feedback rate limit keys are seeded raw, as
#     an install that ran the feedback feature has them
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

# --- Dry run ---

## Dry run completes and counts the messages and rate limit keys
@dry = migration(run: false)
[@dry.migrate, @dry.stats[:would_delete_messages], @dry.stats[:would_delete_rate_limit_keys]]
#=> [true, 2, 3]

## Dry run changes nothing
[@client.zcard(MIG::INSTANCES_KEY), @client.exists?('feedback:submissions:198.51.100.7'), @client.exists?('feedback:locked:203.0.113.9')]
#=> [2, true, true]

# --- Actual run ---

## The run deletes the messages and every rate limit key
@run = migration(run: true)
[@run.migrate, @run.stats[:deleted_messages], @run.stats[:deleted_rate_limit_keys]]
#=> [true, 2, 3]

## No feedback keys remain
[@client.exists?(MIG::INSTANCES_KEY), @client.scan_each(match: 'feedback:*').to_a]
#=> [false, []]

## Unrelated keys are left alone
@client.exists?(@unrelated)
#=> true

## The migration is no longer needed
migration(run: false).migration_needed?
#=> false

## A rerun is a no-op
@again = migration(run: true)
[@again.migrate, @again.stats[:deleted_messages], @again.stats[:deleted_rate_limit_keys]]
#=> [true, 0, 0]

## Teardown
@client.del(@unrelated)
@client.exists?(@unrelated)
#=> false
