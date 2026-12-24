# lib/onetime/cli/customers/unproven_passwords_command.rb
#
# frozen_string_literal: true

# List the open accounts whose password may have been chosen by someone who
# never proved the address, in full auth mode. Read-only: there is no flag that
# changes anything.
#
# Usage:
#   bin/ots customers unproven-passwords          # Report
#   bin/ots customers unproven-passwords --json   # Machine-readable
#
# The selection is owned by Auth::Operations::Customers::UnprovenPasswords.
# This command owns only CLI concerns: flags, rendering, exit codes.

require 'json'
require 'sequel'

# The CLI runs outside the auth app's autoloader, so the op is required
# explicitly (its own requires cover the auth DB).
require 'auth/operations/customers/unproven_passwords'

module Onetime
  module CLI
    class CustomersUnprovenPasswordsCommand < Command
      desc 'List accounts whose password may not be from their owner (read-only)'

      option :json,
        type: :boolean,
        default: false,
        desc: 'JSON output: {accounts, left_out, without_customer}'

      option :help,
        type: :boolean,
        default: false,
        aliases: ['h'],
        desc: 'Show help message'

      REASONS = {
        invite: 'signed up with an invitation',
        operator: 'verified by an operator before the owner used the emailed link',
        other: 'opened without the emailed link, the log does not show how',
      }.freeze

      def call(json: false, help: false, **)
        return show_usage_help if help

        boot_application!

        result = run_operation(json)

        if json
          puts JSON.pretty_generate(result.to_h)
        else
          print_report(result)
        end
      end

      private

      # Rendered as a JSON error document under --json, otherwise a line on
      # stderr; exit 1 either way.
      def run_operation(json)
        Auth::Operations::Customers::UnprovenPasswords.new.call
      rescue Onetime::Problem, Sequel::Error, Redis::BaseError => ex
        message = "Cannot list unproven passwords: #{ex.message}"
        json ? puts(JSON.generate(error: message)) : warn(message)
        exit 1
      end

      def print_report(result)
        puts "\nPasswords That May Not Be From The Owner"
        puts '=' * 60
        puts '  Read-only: no account or customer data is changed'
        puts

        if result.accounts.empty?
          puts 'No account found.'
        else
          result.accounts.each { |entry| print_account(entry) }
          puts "#{result.accounts.size} account(s) to review. The list does not show who chose a password:"
          puts 'an owner who signed up with one and used SSO later is listed as well.'
        end

        print_left_out(result.left_out)
        print_without_customer(result.without_customer)
      end

      def print_account(entry)
        puts format(
          '  %-8s %-28s %-28s created %s',
          entry[:account_id],
          entry[:extid] || '-',
          entry[:email],
          time(entry[:created_at]),
        )
        puts "           why:      #{reasons(entry)}"
        puts "           verified: #{entry[:verified_by] || 'not recorded'}"
        puts "           password: #{password(entry)}"
        puts
      end

      def reasons(entry)
        entry[:reasons].map do |reason|
          reason == :sso ? "has an SSO identity (#{entry[:providers].join(', ')})" : REASONS.fetch(reason)
        end.join('; ')
      end

      def password(entry)
        facts = [
          if entry[:password_in] == :customer_record
            'from simple auth mode, on the customer record'
          else
            "first stored #{time(entry[:password_stored_at])}"
          end,
        ]
        facts << "changed #{time(entry[:password_changed_at])} by someone who knew the earlier one" if entry[:password_changed_at]
        facts << 'the audit log does not reach back to a sign-up' unless entry[:sign_up_logged]
        facts.join('; ')
      end

      def print_left_out(left_out)
        return if left_out.values.sum.zero?

        puts
        puts 'Not listed, although they match otherwise:'
        puts "  #{left_out[:password_reset]} replaced the password through the emailed reset"
        puts "  #{left_out[:emailed_link]} opened the account with the emailed link"
      end

      def print_without_customer(count)
        return if count.zero?

        puts
        puts "Not checked in full: #{count} other verified account(s) have no customer record and"
        puts 'no proof in the audit log. An invitation or a password from simple auth mode'
        puts 'cannot be seen for them. If you did not expect that, check that this command'
        puts 'reads the right Redis database.'
      end

      def time(value)
        value&.strftime('%Y-%m-%d %H:%M UTC') || 'unknown'
      end

      def show_usage_help
        puts <<~USAGE

          Passwords That May Not Be From The Owner

          Usage:
            bin/ots customers unproven-passwords [options]

          Description:
            Release 0.27.0 and earlier stored the password at sign-up, and kept
            it when something other than the emailed link opened the account.
            Someone who signed up with another person's address could then sign
            in to the account that person uses. Since 0.27.1 an SSO sign-in or
            an operator who opens the account removes that password, and the API
            no longer returns invitation tokens. Accounts opened earlier keep
            the password they have.

            This command lists the verified accounts that have a password and
            that

              - have an SSO identity,
              - signed up with an invitation,
              - were verified by an operator before the owner used the link, or
              - have their sign-up in the audit log, but not the emailed link.

            It is read-only: it changes no account or customer data, and has no
            option that does. The owner replaces a password through the password
            reset. Like every bin/ots command, its start stores the check value
            of SECRET if Redis has none, so run it with the install's own SECRET.

          Reading the list:
            - It does not show who chose a password. An owner who signed up with
              one and used SSO later is listed as well.
            - Invitation sign-ups made after the upgrade are listed too. Compare
              the creation date with the date of the upgrade.
            - Where sign-ups need no verification (AUTH_VERIFY_ACCOUNT_ENABLED
              is false), each one in the audit log is listed: no address was
              proven.
            - A changed password stays on the list: the change asks for the
              earlier password, which the person who signed up knows.
            - Accounts are left out, and counted, when the audit log shows a
              completed password reset or that the emailed link opened them. If
              the log was trimmed, or does not reach back to the sign-up, they
              are listed.
            - Verified accounts without a customer record are counted when
              nothing else lists them, because they cannot be checked in full.

          Not found by this command:
            - An owner who followed the emailed link of a sign-up that was not
              theirs. 0.27.0 kept the password then too, and such an account
              looks like any other.
            - An invitation sign-up whose customer record was lost and made
              again, a sign-up without verification, or an account whose SSO
              identity was removed, when the audit log does not reach back to
              the sign-up.

          Options:
            --json                  JSON output: {accounts, left_out, without_customer}
            --help, -h              Show this help message

          Exit codes:
            0                       The report is complete, with or without accounts
            1                       The auth database or Redis did not answer

        USAGE
        true
      end
    end

    register 'customers unproven-passwords', CustomersUnprovenPasswordsCommand
  end
end
