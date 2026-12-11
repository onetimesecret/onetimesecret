# tools/datacheck/test/test_helper.rb
#
# frozen_string_literal: true

require 'minitest/autorun'
require 'json'
require 'fileutils'
require 'open3'
require 'redis'
require 'rbconfig'
require 'socket'
require 'tmpdir'

require_relative 'support/fixtures'

module Datacheck
  PACKAGE_ROOT = File.expand_path('..', __dir__)
  REPO_ROOT    = File.expand_path('../..', PACKAGE_ROOT)
  EXE          = File.join(PACKAGE_ROOT, 'exe', 'datacheck')
  BIN          = File.join(REPO_ROOT, 'bin', 'datacheck')

  # The database numbers the suite seeds. A check reads database 0 unless
  # --redis-db says otherwise, so the clean dataset is also the --redis-db
  # test.
  DIRTY_DB = 0
  CLEAN_DB = 1

  # A redis-server of the suite's own, on a free port on 127.0.0.1, with no
  # persistence, in a temporary directory that goes away with it. The suite
  # never reads a Redis URL from the environment, and every check it starts
  # gets this server's URL and nothing else (see Datacheck::TestCase#run_check).
  class ScratchServer
    attr_reader :port

    def self.instance
      @instance ||= new.tap(&:start)
    end

    def url(db = nil)
      db ? "redis://127.0.0.1:#{port}/#{db}" : "redis://127.0.0.1:#{port}"
    end

    def client(db = DIRTY_DB)
      Redis.new(url: url(db))
    end

    def start
      binary = %w[redis-server valkey-server].find { |name| executable?(name) }
      raise 'datacheck tests need redis-server (or valkey-server) on PATH' unless binary

      @dir = Dir.mktmpdir('datacheck-redis-')
      3.times do
        @port = free_port
        # No persistence (--save "", --appendonly no); files stay in @dir.
        args  = %W[--bind 127.0.0.1 --port #{@port} --appendonly no --dir #{@dir} --logfile #{@dir}/redis.log]
        @pid  = Process.spawn(binary, *args, '--save', '', out: File::NULL, err: File::NULL)
        return self if ready?

        stop_process
      end
      raise "redis-server did not start; see #{File.join(@dir, 'redis.log')}"
    end

    def stop
      stop_process
      FileUtils.remove_entry(@dir) if @dir && Dir.exist?(@dir)
    end

    private

    def executable?(name)
      ENV.fetch('PATH', '').split(File::PATH_SEPARATOR).any? do |dir|
        File.executable?(File.join(dir, name))
      end
    end

    def free_port
      server = TCPServer.new('127.0.0.1', 0)
      server.addr[1]
    ensure
      server&.close
    end

    def ready?
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
      while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        return false if Process.waitpid(@pid, Process::WNOHANG)

        begin
          redis = Redis.new(url: url, timeout: 1)
          return true if redis.ping == 'PONG'
        rescue Redis::BaseConnectionError
          sleep 0.05
        ensure
          redis&.close
        end
      end
      false
    end

    def stop_process
      return unless @pid

      Process.kill('TERM', @pid)
      Process.wait(@pid)
    rescue Errno::ESRCH, Errno::ECHILD
      nil
    ensure
      @pid = nil
    end
  end

  # Seeds both datasets once per run. The checks only read, and
  # read_only_test.rb proves it, so every test can share them.
  module Seed
    def self.ensure!
      return if @seeded

      server  = ScratchServer.instance
      [[DIRTY_DB, :seed_dirty], [CLEAN_DB, :seed_clean]].each do |db, seeder|
        redis = server.client(db)
        redis.flushdb
        Fixtures.public_send(seeder, redis)
      ensure
        redis&.close
      end
      @seeded = true
    end
  end

  Minitest.after_run { ScratchServer.instance.stop }

  class TestCase < Minitest::Test
    Result = Struct.new(:stdout, :stderr, :status) do
      def json
        JSON.parse(stdout)
      end
    end

    # The variables the checks read a default URL from. Each check run
    # starts with them unset, so a URL in the caller's environment, such as
    # a production one, never reaches a check the suite starts.
    URL_VARIABLES = %w[VALKEY_URL REDIS_URL].freeze

    def setup
      Seed.ensure!
    end

    def server
      ScratchServer.instance
    end

    # Runs a check as operators do, in its own process. `via: :bin` goes
    # through bin/datacheck; the default starts exe/datacheck with this
    # process's Ruby and bundle, which is quicker and otherwise the same.
    def run_check(*, env: {}, via: :exe)
      command                = via == :bin ? [BIN] : [RbConfig.ruby, EXE]
      child_env              = URL_VARIABLES.to_h { |name| [name, nil] }.merge(env)
      stdout, stderr, status = Open3.capture3(child_env, *command, *)
      Result.new(stdout, stderr, status.exitstatus)
    end

    def dirty(command, *, **)
      run_check(command, "--redis-url=#{server.url}", *, **)
    end

    def clean(command, *, **)
      run_check(command, "--redis-url=#{server.url}", "--redis-db=#{CLEAN_DB}", *, **)
    end

    # The objids (or another field) of one category's examples, sorted:
    # SCAN order is not part of the contract.
    def ids(report, category, field = 'objid')
      report.fetch(category).fetch('examples').map { |e| e.fetch(field) }.sort
    end
  end
end
