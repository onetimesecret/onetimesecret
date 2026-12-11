# tools/datacheck/test/cli_test.rb
#
# frozen_string_literal: true

require_relative 'test_helper'

module Datacheck
  class CLITest < TestCase
    COMMANDS = %w[display-domain-index org-domain-membership orphan-domain-zset-leaks phantom-receipts].freeze

    def test_no_command_prints_usage
      result = run_check

      assert_equal 0, result.status
      assert_match(%r{\AUsage: bin/datacheck <command> \[OPTIONS\]}, result.stdout)
      COMMANDS.each { |command| assert_includes result.stdout, "  #{command}" }
    end

    def test_unknown_command_is_a_usage_error
      result = run_check('nope')

      assert_equal 64, result.status
      assert_empty result.stdout
      assert_match(%r{\AUnknown command: nope\nUsage: bin/datacheck}, result.stderr)
    end

    def test_each_command_has_help
      COMMANDS.each do |command|
        result = run_check(command, '--help')

        assert_equal 0, result.status, command
        assert result.stdout.start_with?("Usage: bin/datacheck #{command} [OPTIONS]\n"), command
        assert_includes result.stdout, "  --redis-url=URL      Redis/Valkey URL (env: VALKEY_URL or REDIS_URL)\n"
      end
    end

    def test_unknown_option_exits_one
      COMMANDS.each do |command|
        result = run_check(command, '--redis-url', 'redis://127.0.0.1:1')

        assert_equal 1, result.status, command
        assert_empty result.stdout
        assert_equal "Unknown option: --redis-url\n", result.stderr
      end
    end

    def test_no_url_raises_and_exits_one
      result = run_check('phantom-receipts')

      assert_equal 1, result.status
      assert_empty result.stdout
      assert_includes result.stderr, 'Redis URL is required (ArgumentError)'
    end

    def test_unreachable_server_exits_one
      result = run_check('display-domain-index', "--redis-url=redis://127.0.0.1:#{unused_port}")

      assert_equal 1, result.status
      assert_empty result.stdout
      assert_includes result.stderr, 'Redis::CannotConnectError'
    end

    def test_valkey_url_is_the_default_and_wins_over_redis_url
      dead   = "redis://127.0.0.1:#{unused_port}"
      result = run_check('orphan-domain-zset-leaks', '--json', env: { 'VALKEY_URL' => server.url, 'REDIS_URL' => dead })

      assert_equal 1, result.status
      assert_equal 14, result.json['summary']['domains_scanned']
    end

    def test_redis_url_is_the_fallback
      result = run_check('orphan-domain-zset-leaks', '--json', env: { 'REDIS_URL' => server.url })

      assert_equal 14, result.json['summary']['domains_scanned']
    end

    def test_flag_wins_over_environment
      dead   = "redis://127.0.0.1:#{unused_port}"
      result = run_check(
        'orphan-domain-zset-leaks',
        "--redis-url=#{server.url}",
        '--json',
        env: { 'VALKEY_URL' => dead, 'REDIS_URL' => dead },
      )

      assert_equal 14, result.json['summary']['domains_scanned']
    end

    def test_redis_db_replaces_the_database_in_the_url
      result = run_check('orphan-domain-zset-leaks', "--redis-url=#{server.url(DIRTY_DB)}", "--redis-db=#{CLEAN_DB}", '--json')

      assert_equal 0, result.status
      assert_equal 3, result.json['summary']['domains_scanned']
    end

    def test_bin_entry_point_runs_the_package
      result = run_check('--help', via: :bin)

      assert_equal 0, result.status, result.stderr
      assert_match(%r{\AUsage: bin/datacheck <command>}, result.stdout)
    end

    private

    def unused_port
      socket = TCPServer.new('127.0.0.1', 0)
      socket.addr[1]
    ensure
      socket&.close
    end
  end
end
