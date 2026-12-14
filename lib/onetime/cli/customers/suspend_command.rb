# lib/onetime/cli/customers/suspend_command.rb
#
# frozen_string_literal: true

# Suspend a customer account — the trust & safety "pause button".
#
# Usage:
#   bin/ots customers suspend user@example.com                    # confirm, then suspend
#   bin/ots customers suspend ur1234567890abcdef --reason "spam"  # with a reason
#   bin/ots customers suspend 123 --yes                           # skip confirmation
#   bin/ots customers suspend user@example.com --json             # machine output
#
# The actual mutation + session sweep + OAuth grant revocation (full mode) +
# admin audit event is performed by the shared
# Auth::Operations::Customers::SetSuspension op (the single
# implementation; the colonel SuspendUser Logic class is the other adapter).
# This command owns only CLI concerns (identifier parsing, confirmation prompt,
# output). The CLI runs outside the auth app's autoloader, so require the op
# explicitly.
require 'json'
require 'auth/operations/customers/set_suspension'

# Customers::Shared must exist before `include Customers::Shared` below.
# Required here (not only from the lib/onetime/cli.rb manifest) so this file
# cannot be loaded in a broken order.
require_relative 'shared'

module Onetime
  module CLI
    class CustomersSuspendCommand < Command
      include Customers::Shared

      # bin/ots resolves simple auth mode whenever AUTHENTICATION_MODE is not
      # exported into its shell (Onetime::AuthConfig#simple_by_default?). A
      # suspend in that state flags the account but revokes none of the OAuth
      # grants it gave (SetSuspension#revoke_oauth_grants is full mode only),
      # and a repeat suspend, the documented retry for a failed revocation,
      # prints "already suspended" and exits 0. As the destructive customer
      # commands do (Customers::Shared#auth_mode_refusal), suspend refuses
      # until the shell says which mode the install runs.
      AUTH_MODE_MESSAGE =
        'AUTHENTICATION_MODE is not set in this shell, so simple auth mode was resolved by default. ' \
        'In that mode a suspend revokes none of the OAuth grants the account gave. Run this command ' \
        "in the server's environment (the same AUTHENTICATION_MODE and AUTH_DATABASE_URL), or export " \
        'AUTHENTICATION_MODE=simple if that is what this install runs, and re-run.'

      # Printed when the grant sweep found no auth account for the customer
      # (SetSuspension::Result#auth_account_missing), so its 0 checked
      # nothing. A customer with no auth account has no grants, but a shell
      # whose AUTH_DATABASE_URL is not the server's (bin/ots then falls back
      # to sqlite://data/auth.db) sees no account for every customer. The
      # command cannot tell the two apart, so it exits non-zero, as it does
      # when the revocation fails.
      NO_AUTH_ACCOUNT_MESSAGE =
        'No auth account matches this customer in the auth database this shell uses, so its OAuth ' \
        "grants were not checked. If it has one, run this command in the server's environment (the " \
        'same AUTH_DATABASE_URL). A customer with no auth account has no OAuth grants.'

      desc 'Suspend a customer account (trust & safety pause)'

      argument :identifier,
        type: :string,
        required: true,
        desc: 'Email, extid, or Rodauth account ID of the customer'

      option :reason,
        type: :string,
        default: nil,
        desc: 'Operator-supplied reason (stored on the customer and audit event)'
      option :yes,
        type: :boolean,
        default: false,
        aliases: ['-y', '-f'],
        desc: 'Skip confirmation prompt'
      option :json,
        type: :boolean,
        default: false,
        desc: 'Output as JSON'

      def call(identifier:, reason: nil, yes: false, json: false, **)
        boot_application!

        # Before anything is resolved: see AUTH_MODE_MESSAGE.
        error_exit(AUTH_MODE_MESSAGE, json: json) if Onetime.auth_config.simple_by_default?

        customer = resolve_target(identifier, json: json)
        obscured = customer.obscure_email

        unless yes
          if json
            error_exit('Refusing to suspend without --yes in --json mode', json: true)
          end

          reason_note = reason.to_s.strip.empty? ? '' : " (reason: #{reason})"
          print "Suspend #{obscured}#{reason_note}? [y/N] "
          response    = $stdin.gets&.strip&.downcase
          unless response == 'y'
            puts 'Aborted.'
            return
          end
        end

        result = Auth::Operations::Customers::SetSuspension.new(
          customer: customer,
          suspended: true,
          actor: Customers::Shared::CLI_ACTOR,
          reason: reason,
        ).call

        OT.info "[cli-customers-suspend] #{obscured} status=#{result.status} " \
                "sessions_revoked=#{result.sessions_revoked} oauth_grants_revoked=#{result.oauth_grants_revoked.inspect}"

        if json
          output_json(result)
        else
          output_text(result, obscured)
        end
        exit 1 if result.auth_account_missing
        return unless result.oauth_grants_revoked == 'failed'

        warn 'Revoking the OAuth grants failed; they stay usable. Run this command again.'
        exit 1
      rescue Auth::Operations::Customers::SetSuspension::PrivilegedAccount => ex
        error_exit(ex.message, json: json)
      end

      private

      def output_text(result, obscured)
        if result.status == :no_change
          puts "#{obscured} is already suspended"
        else
          puts "Suspended: #{obscured}"
          puts "  sessions revoked: #{result.sessions_revoked}"
        end
        if result.auth_account_missing
          puts NO_AUTH_ACCOUNT_MESSAGE
        elsif !result.oauth_grants_revoked.nil?
          puts "  oauth grants revoked: #{result.oauth_grants_revoked}"
        end
      end

      def output_json(result)
        puts JSON.pretty_generate(
          status: result.status,
          extid: result.customer.extid,
          email: result.customer.obscure_email,
          suspended: result.suspended,
          sessions_revoked: result.sessions_revoked,
          oauth_grants_revoked: result.oauth_grants_revoked,
          auth_account_missing: result.auth_account_missing,
        )
      end

      # Resolve to a mutable, non-anonymous Customer or exit non-zero with a
      # json-aware error. resolve_customer is the shared identifier resolver
      # (email / extid / numeric Rodauth account id).
      def resolve_target(identifier, json:)
        error_exit('Identifier is required', json: json) if identifier.to_s.strip.empty?

        customer = resolve_customer(identifier)
        error_exit("Customer not found: #{identifier}", json: json) unless customer
        error_exit('Cannot suspend anonymous customer', json: json) if customer.anonymous?

        customer
      end

      def error_exit(message, json:)
        if json
          puts JSON.generate({ error: message })
        else
          puts "Error: #{message}"
        end
        exit 1
      end
    end

    register 'customers suspend', CustomersSuspendCommand
  end
end
