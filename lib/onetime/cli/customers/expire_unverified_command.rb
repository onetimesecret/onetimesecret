# lib/onetime/cli/customers/expire_unverified_command.rb
#
# frozen_string_literal: true

# Remove the accounts that were never verified and are past their deadline,
# once (review finding R3-04).
#
# The scheduler does this every hour (jobs.unverified_expiry). An install
# without a scheduler process kept such accounts for good; cron can run this
# command there.
#
# Usage:
#   bin/ots customers expire-unverified                      # Dry run (default)
#   bin/ots customers expire-unverified --confirm            # Remove them
#   bin/ots customers expire-unverified --confirm --limit 500
#   bin/ots customers expire-unverified --json               # Machine-readable
#
# The selection and the removal are owned by
# Auth::Operations::Customers::ExpireUnverified, which the scheduled job runs
# as well. This command owns only CLI concerns: flags, rendering, exit codes.

require 'json'
require 'sequel'

# The CLI runs outside the auth app's autoloader, so the op is required
# explicitly (its own requires cover the auth DB and Purge).
require 'auth/operations/customers/expire_unverified'

module Onetime
  module CLI
    class CustomersExpireUnverifiedCommand < Command
      desc 'Remove the accounts that were never verified and are past their deadline'

      option :confirm,
        type: :boolean,
        default: false,
        desc: 'Remove the accounts (WITHOUT this flag the run is forced dry-run)'

      option :limit,
        type: :integer,
        default: Auth::Operations::Customers::ExpireUnverified::DEFAULT_LIMIT,
        desc: 'Most accounts to go through in this run'

      option :json,
        type: :boolean,
        default: false,
        desc: 'JSON output: {dry_run, period, adopted, results} and nothing else'

      option :help,
        type: :boolean,
        default: false,
        aliases: ['h'],
        desc: 'Show help message'

      def call(confirm: false, limit: Auth::Operations::Customers::ExpireUnverified::DEFAULT_LIMIT,
               json: false, help: false, **)
        return show_usage_help if help

        fail_with('--limit must be 1 or more', json) unless limit.positive?

        boot_application!

        period = Onetime::Customer.unverified_account_ttl
        result = run_operation(!confirm, limit, period, json)

        if json
          output_json(result, period)
        else
          print_report(result, period, limit)
        end

        exit 1 if result.count(:deferred).positive?
      end

      private

      # A period of 0 turns expiry off, here as for the scheduled job. The op
      # raises before it removes anything when the auth database does not
      # answer, and when a live run resolved simple auth mode by default
      # (AuthModeError; its class comment has why).
      def run_operation(dry_run, limit, period, json)
        operation = Auth::Operations::Customers::ExpireUnverified
        return operation::Result.new(dry_run: dry_run, adopted: 0, results: []) if period.zero?

        operation.new(dry_run: dry_run, limit: limit).call
      rescue Auth::Operations::Customers::ExpireUnverified::AuthModeError, Sequel::Error, Redis::BaseError => ex
        fail_with("Cannot expire unverified accounts: #{ex.message}", json)
      end

      # A JSON error document under --json, otherwise a line on stderr; exit 1
      # either way.
      def fail_with(message, json)
        json ? puts(JSON.generate(error: message)) : warn(message)
        exit 1
      end

      def print_report(result, period, limit)
        puts "\nUnverified Account Expiry"
        puts '=' * 60
        puts "  Mode: #{result.dry_run ? 'DRY RUN (re-run with --confirm to remove)' : 'LIVE'}"
        if Onetime.auth_config.simple_by_default?
          puts '  Auth: AUTHENTICATION_MODE is not set, so no auth account was checked. --confirm is refused'
          puts '        until it is exported: =full on a full-mode install, =simple on a simple-mode one.'
        end
        puts

        if period.zero?
          puts 'Nothing to do: unverified accounts do not expire here (AUTH_UNVERIFIED_ACCOUNT_TTL is 0).'
          return
        end

        if result.adopted.positive?
          puts "Gave #{result.adopted} account(s) from release 0.27.0 a deadline in place of their key TTL."
          puts
        end
        if result.results.empty?
          puts 'Nothing to do: no unverified account is past its deadline.'
          return
        end

        result.results.each { |entry| print_entry(entry) }
        puts
        print_summary(result, limit)
      end

      # An entry of an account that no longer exists has no external id.
      def print_entry(entry)
        line  = format('  %-28s', entry[:extid] || '(no customer record)')
        line += "  -> #{entry[:status]}" unless entry[:status] == :due
        puts line
        return unless entry[:status] == :deferred

        puts "      stage: #{entry[:stage] || 'none'}"
        Array(entry[:blockers]).each { |blocker| puts "      blocker: #{JSON.generate(blocker)}" }
      end

      def print_summary(result, limit)
        if result.dry_run
          puts "#{result.count(:due)} account(s) would be removed. Review the list above, then run:"
          puts '  bin/ots customers expire-unverified --confirm'
          return
        end

        puts "Removed #{result.count(:expired)} of #{result.results.size} account(s)."
        if result.count(:deferred).positive?
          puts 'A deferred account stays, and is tried again a day later at the earliest.'
        end
        puts "The limit of #{limit} was reached. Run it again for the rest." if result.results.size >= limit
      end

      def output_json(result, period)
        puts JSON.pretty_generate(
          dry_run: result.dry_run,
          period: period,
          adopted: result.adopted,
          results: result.results.map { |entry| entry.except(:objid) },
        )
      end

      def show_usage_help
        puts <<~USAGE

          Unverified Account Expiry

          Usage:
            bin/ots customers expire-unverified [options]

          Description:
            Removes the accounts that were never verified and are past their
            deadline (AUTH_UNVERIFIED_ACCOUNT_TTL after sign-up, seven days
            by default; 0 turns expiry off). The customer record, its default
            workspace and, in full auth mode, the SQL account row go
            together. An account that was verified in the meantime is kept.

            The scheduler does the same every hour. Use this command on an
            install that does not run `bin/ots scheduler`: from cron, once an
            hour or once a day. One run goes through up to --limit accounts.
            Running it beside a scheduler does no harm.

            A dry run lists the accounts and writes nothing. It does not list
            an account that still has the key TTL of release 0.27.0: the
            first live run, here or on the scheduler, gives those a deadline.

            AUTHENTICATION_MODE must be exported, as it is inside the shipped
            containers. Without it bin/ots resolves simple mode, checks no
            auth account, and refuses --confirm. cron starts with an almost
            empty environment, so set it in the crontab.

          Options:
            --confirm               Remove the accounts (default is dry-run)
            --limit N               Most accounts per run (default 100)
            --json                  JSON output: {dry_run, period, adopted, results}
            --help, -h              Show this help message

          Examples:
            # Preview (dry run): lists the accounts, writes nothing
            bin/ots customers expire-unverified

            # Remove them
            bin/ots customers expire-unverified --confirm

          Safety:
            - Default mode is dry-run and writes nothing
            - Each removal runs the purge preflight; an account with blockers
              stays and is tried again later
            - Exits 1 if a removal did not complete, or when Redis or the
              auth database does not answer

        USAGE
        true
      end
    end

    register 'customers expire-unverified', CustomersExpireUnverifiedCommand
  end
end
