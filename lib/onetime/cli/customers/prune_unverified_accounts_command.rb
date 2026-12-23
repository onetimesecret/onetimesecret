# lib/onetime/cli/customers/prune_unverified_accounts_command.rb
#
# frozen_string_literal: true

# Delete the unverified Rodauth `accounts` rows whose customer record is gone
# (review finding R3-02).
#
# Release 0.27.0 expired the customer record of an unverified account and left
# its accounts row, verification key and email index entry behind. Run this
# once after upgrading from it, in full auth mode; re-running is a no-op.
#
# Usage:
#   bin/ots customers prune-unverified-accounts             # Dry run (default)
#   bin/ots customers prune-unverified-accounts --confirm   # Delete
#   bin/ots customers prune-unverified-accounts --json      # Machine-readable
#
# The selection and the deletion are owned by
# Auth::Operations::Customers::PruneUnverifiedAccounts. This command owns only
# CLI concerns: flags, rendering, exit codes.

require 'json'
require 'sequel'

# The CLI runs outside the auth app's autoloader, so the op is required
# explicitly (its own requires cover the auth DB).
require 'auth/operations/customers/prune_unverified_accounts'

module Onetime
  module CLI
    class CustomersPruneUnverifiedAccountsCommand < Command
      desc 'Delete unverified Rodauth account rows that have no customer record'

      option :confirm,
        type: :boolean,
        default: false,
        desc: 'Delete the rows (WITHOUT this flag the run is forced dry-run)'

      option :json,
        type: :boolean,
        default: false,
        desc: 'JSON output: {dry_run, period, results} and nothing else'

      option :help,
        type: :boolean,
        default: false,
        aliases: ['h'],
        desc: 'Show help message'

      def call(confirm: false, json: false, help: false, **)
        return show_usage_help if help

        boot_application!

        result = run_operation(!confirm, json)

        if json
          puts JSON.pretty_generate(dry_run: result.dry_run, period: result.period, results: result.results)
        else
          print_report(result)
        end

        exit 1 if result.count(:blocked).positive?
      end

      private

      # Neither store may be missing: without the auth database there are no
      # rows to read, and without Redis a missing customer record cannot be told
      # from one that could not be read. Rendered as a JSON error document under
      # --json, otherwise a line on stderr; exit 1 either way.
      def run_operation(dry_run, json)
        Auth::Operations::Customers::PruneUnverifiedAccounts.new(dry_run: dry_run).call
      rescue Onetime::Problem, Sequel::Error, Redis::BaseError => ex
        message = "Cannot prune: #{ex.message}"
        json ? puts(JSON.generate(error: message)) : warn(message)
        exit 1
      end

      def print_report(result)
        puts "\nUnverified Accounts Without A Customer Record"
        puts '=' * 60
        puts "  Mode: #{result.dry_run ? 'DRY RUN (re-run with --confirm to delete)' : 'LIVE'}"
        puts

        if result.period.zero?
          puts 'Nothing to prune: unverified accounts do not expire here (AUTH_UNVERIFIED_ACCOUNT_TTL is 0).'
          return
        end
        if result.results.empty?
          puts 'Nothing to prune: every unverified account past its period has a customer record.'
          return
        end

        result.results.each { |entry| puts line_for(entry) }
        puts

        if result.dry_run
          puts "#{result.results.size} account(s) would be deleted. Review the list above, then run:"
          puts '  bin/ots customers prune-unverified-accounts --confirm'
          puts 'More rows than expected can mean that this process reads the wrong Redis database.'
        else
          puts "Deleted #{result.count(:removed)} of #{result.results.size} account(s)."
          if result.count(:blocked).positive?
            puts 'A blocked address is still in the customer email index. Clear stale entries, then re-run:'
            puts '  bin/ots customers doctor --all --repair'
          end
        end
      end

      def line_for(entry)
        created = entry[:created_at]&.strftime('%Y-%m-%d %H:%M UTC') || 'unknown'
        line    = format(
          '  %-8s %-28s %-28s created %s',
          entry[:account_id],
          entry[:extid] || '-',
          entry[:email],
          created,
        )
        return line if entry[:status] == :due

        line + "  -> #{[entry[:status], entry[:reason]].compact.join(': ')}"
      end

      def show_usage_help
        puts <<~USAGE

          Unverified Accounts Without A Customer Record

          Usage:
            bin/ots customers prune-unverified-accounts [options]

          Description:
            Release 0.27.0 expired the customer record of an account that was
            never verified and left the rest behind: the Rodauth accounts
            row, its verification key and the email index entry. The expiry
            of unverified accounts finds an account through its customer
            record, so it does not see these rows.

            This command deletes them, with every row that references them. A
            row is deleted only when it is unverified, was created longer ago
            than an unverified account is kept (AUTH_UNVERIFIED_ACCOUNT_TTL,
            seven days by default), and has no customer record under its
            external id or its address. The address can sign up again
            afterwards. Run it once after upgrading from 0.27.0. Re-running
            is a no-op.

            The default workspace such an account had is not touched:
            `bin/ots organizations doctor --all` lists it.

          Options:
            --confirm               Delete the rows (default is dry-run)
            --json                  JSON output: {dry_run, period, results}
            --help, -h              Show this help message

          Examples:
            # Preview (dry run): lists the rows, writes nothing
            bin/ots customers prune-unverified-accounts

            # Delete
            bin/ots customers prune-unverified-accounts --confirm

          Safety:
            - Default mode is dry-run and writes nothing
            - Verified and closed accounts are never deleted here
            - The customer record is looked up again before each deletion is
              committed. When Redis or the auth database does not answer, the
              run stops and exits 1
            - Exits 1 if an address could not be released; its row stays

        USAGE
        true
      end
    end

    register 'customers prune-unverified-accounts', CustomersPruneUnverifiedAccountsCommand
  end
end
