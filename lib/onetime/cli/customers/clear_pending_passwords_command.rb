# lib/onetime/cli/customers/clear_pending_passwords_command.rb
#
# frozen_string_literal: true

# Delete the password hashes of unverified accounts, in full auth mode.
#
# Release 0.27.0 stored the password at sign-up. Since 0.27.1 the owner chooses
# it with the emailed link. Upgrading leaves the earlier hashes in place; this
# command removes them when the operator decides to.
#
# Usage:
#   bin/ots customers clear-pending-passwords             # Dry run (default)
#   bin/ots customers clear-pending-passwords --confirm   # Delete
#   bin/ots customers clear-pending-passwords --json      # Machine-readable
#
# The selection and the deletion are owned by
# Auth::Operations::Customers::ClearPendingPasswords. This command owns only
# CLI concerns: flags, rendering, exit codes.

require 'json'
require 'sequel'

# The CLI runs outside the auth app's autoloader, so the op is required
# explicitly (its own requires cover the auth DB).
require 'auth/operations/customers/clear_pending_passwords'

module Onetime
  module CLI
    class CustomersClearPendingPasswordsCommand < Command
      desc 'Delete the password hashes of unverified accounts'

      option :confirm,
        type: :boolean,
        default: false,
        desc: 'Delete the hashes (WITHOUT this flag the run is forced dry-run)'

      option :json,
        type: :boolean,
        default: false,
        desc: 'JSON output: {dry_run, results} and nothing else'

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
          puts JSON.pretty_generate(dry_run: result.dry_run, results: result.results)
        else
          print_report(result)
        end
      end

      private

      # Rendered as a JSON error document under --json, otherwise a line on
      # stderr; exit 1 either way.
      def run_operation(dry_run, json)
        Auth::Operations::Customers::ClearPendingPasswords.new(dry_run: dry_run).call
      rescue Onetime::Problem, Sequel::Error => ex
        message = "Cannot clear pending passwords: #{ex.message}"
        json ? puts(JSON.generate(error: message)) : warn(message)
        exit 1
      end

      def print_report(result)
        puts "\nPasswords Of Unverified Accounts"
        puts '=' * 60
        puts "  Mode: #{result.dry_run ? 'DRY RUN (re-run with --confirm to delete)' : 'LIVE'}"
        puts

        if result.results.empty?
          puts 'Nothing to clear: no unverified account has a password hash.'
          return
        end

        result.results.each { |entry| puts line_for(entry) }
        puts

        if result.dry_run
          puts "#{result.results.size} password hash(es) would be deleted. Review the list above, then run:"
          puts '  bin/ots customers clear-pending-passwords --confirm'
        else
          puts "Deleted #{result.count(:cleared)} of #{result.results.size} password hash(es)."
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

          Passwords Of Unverified Accounts

          Usage:
            bin/ots customers clear-pending-passwords [options]

          Description:
            Release 0.27.0 stored the password at sign-up. Since 0.27.1 the
            owner chooses it with the emailed link, and an earlier password is
            replaced or removed at that moment. Upgrading leaves the earlier
            password hashes of unverified accounts in the auth database.

            This command deletes them. The accounts and their emailed links
            stay as they are. Run it after the last 0.27.0 process has
            stopped: one that still runs stores a password for each new
            sign-up. Re-running is safe.

            An account that an operator un-verified is unverified as well, and
            loses its hash. After you verify it again, its owner needs the
            password reset.

            A password on the customer record is not touched. An account made
            by `bin/ots customers create --no-verified` has one there, and
            signs in with it once an operator verifies the account.

          Options:
            --confirm               Delete the hashes (default is dry-run)
            --json                  JSON output: {dry_run, results}
            --help, -h              Show this help message

          Examples:
            # Preview (dry run): lists the accounts, writes nothing
            bin/ots customers clear-pending-passwords

            # Delete
            bin/ots customers clear-pending-passwords --confirm

          Safety:
            - Default mode is dry-run and writes nothing
            - The deletion cannot be undone
            - Each account is locked and its status read again before its hash
              is deleted, so a person who verifies during the run keeps the
              password they chose
            - Exits 1 when the auth database does not answer

        USAGE
        true
      end
    end

    register 'customers clear-pending-passwords', CustomersClearPendingPasswordsCommand
  end
end
