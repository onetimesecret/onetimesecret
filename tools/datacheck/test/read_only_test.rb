# tools/datacheck/test/read_only_test.rb
#
# frozen_string_literal: true

require 'digest'
require_relative 'test_helper'

module Datacheck
  # Operators run these checks against production data, so they must only
  # read. Every command runs here through bin/datacheck against the seeded
  # scratch server, and three independent measurements must agree that it
  # wrote nothing:
  #
  #   1. INFO commandstats: every command the server executed is on the
  #      allowlist below, none is flagged "write" by COMMAND INFO, and KEYS
  #      never runs (the checks iterate with SCAN).
  #   2. INFO persistence: rdb_changes_since_last_save, the server's count of
  #      modifications, does not move. The server never saves (--save ""),
  #      so nothing resets it.
  #   3. A digest of every key's DUMP and PTTL in both databases is
  #      unchanged, which also catches EXPIRE and PERSIST.
  #
  # The last test runs the same measurements over one deliberate write, so a
  # broken measurement cannot pass the others vacuously.
  class ReadOnlyTest < TestCase
    COMMANDS = %w[display-domain-index org-domain-membership orphan-domain-zset-leaks phantom-receipts].freeze

    # What the checks send, plus the connection setup a client may send.
    # Adding a command to a check means adding it here, in review.
    ALLOWED = %w[
      auth hello client|setinfo ping select
      scan hscan hget exists zrange zscore smembers sismember
    ].freeze

    # The measuring itself: the suite resets the counters just before the
    # check starts.
    OWN = %w[config|resetstat].freeze

    COMMANDS.each do |command|
      [['dirty', []], ['dirty-json', ['--json']], ['clean', ["--redis-db=#{CLEAN_DB}"]]].each do |label, args|
        define_method(:"test_#{command.tr('-', '_')}_#{label.tr('-', '_')}_writes_nothing") do
          observed = measure { run_check(command, "--redis-url=#{server.url}", *args, via: :bin) }

          assert_includes [0, 1], observed[:result].status, observed[:result].stderr
          assert_read_only(observed)
        end
      end
    end

    def test_the_measurements_see_a_write
      scratch_db = 15
      observed   = measure(scratch_db) do
        redis = server.client(scratch_db)
        redis.set('datacheck:probe', '1')
        redis.close
      end

      assert_includes observed[:commands], 'set'
      assert_includes write_flagged(observed[:commands]), 'set'
      assert_operator observed[:changes_after], :>, observed[:changes_before]
      refute_equal observed[:digest_before], observed[:digest_after]
    ensure
      admin.select(scratch_db)
      admin.flushdb
      admin.select(DIRTY_DB)
    end

    private

    def admin
      @admin ||= server.client
    end

    def teardown
      @admin&.close
    end

    def measure(*dbs)
      digest_before  = digest(*dbs)
      changes_before = rdb_changes
      admin.call('CONFIG', 'RESETSTAT')

      result = yield

      {
        result: result,
        commands: commandstats - OWN,
        changes_before: changes_before,
        changes_after: rdb_changes,
        digest_before: digest_before,
        digest_after: digest(*dbs),
      }
    end

    def assert_read_only(observed)
      commands = observed[:commands]

      refute_empty commands, 'the check sent no commands, so the measurement proves nothing'
      refute_includes commands, 'keys'
      assert_empty commands - ALLOWED, "commands outside the read-only allowlist: #{commands - ALLOWED}"
      assert_empty write_flagged(commands), 'write commands were executed'
      assert_equal observed[:changes_before], observed[:changes_after], 'rdb_changes_since_last_save moved'
      assert_equal observed[:digest_before], observed[:digest_after], 'the dataset changed'
    end

    # Command names from INFO commandstats, as "name" or "name|subcommand".
    def commandstats
      admin.info('commandstats').keys.map { |key| key.delete_prefix('cmdstat_') }
    end

    # The commands COMMAND INFO flags as writes. A command the server does
    # not know counts as a write: it cannot be shown to be a read.
    def write_flagged(commands)
      commands.select do |name|
        info = admin.call('COMMAND', 'INFO', name).first
        info.nil? || info[2].to_a.include?('write')
      end
    end

    def rdb_changes
      Integer(admin.info('persistence').fetch('rdb_changes_since_last_save'))
    end

    # One digest over every key in the given databases: name, DUMP and PTTL.
    def digest(*dbs)
      dbs = [DIRTY_DB, CLEAN_DB] if dbs.empty?
      sha = Digest::SHA256.new
      dbs.each do |db|
        redis = server.client(db)
        redis.scan_each.to_a.sort.each do |key|
          sha << [db, key, redis.dump(key), redis.pttl(key)].inspect
        end
      ensure
        redis&.close
      end
      sha.hexdigest
    end
  end
end
