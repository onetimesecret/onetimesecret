# lib/onetime/cli/customers/verify_command.rb
#
# frozen_string_literal: true

# Mark an existing customer as verified.
#
# Use when a customer self-registered but never completed email
# confirmation, and you want to verify them manually (e.g., after
# out-of-band identity check). For new customers, use `customers create`
# with `--verified` instead.
#
# Also the MAILBOX-proof path for an account that is already verified on an
# IdP's say-so (SSO JIT, verified_by: 'sso', #4735): system roles and
# federated-subscription claims require mailbox proof, which 'sso' is not.
# Re-running verify on such an account rewrites the provenance to
# 'cli_provision' (one of Onetime::Customer::MAILBOX_VERIFIED_BY) and claims
# any deferred federated subscription. Confirm the address with its owner
# first — this command is the operator vouching for it.
#
# On an account that already carries mailbox proof ('email' from the Rodauth
# hook, say) the stored provenance is kept: the run reports "already verified"
# and only retries a deferred federated claim that failed (#4754 review, F2).
#
# In full auth mode a sign-up has no password until its owner follows the
# emailed link and chooses one. A password that release 0.27.0 stored at
# sign-up is removed here, because whoever chose it had not proven the address,
# and the command says so. Verifying a pending sign-up can therefore leave it
# open with nothing to sign in with; the command says that too, and what is
# missing given the methods the install accepts (full.restrict_to in
# auth.yaml). Where passwords are accepted the owner then chooses one through
# the password reset on the sign-in page. In demo mode that link reaches only an
# address the mail policy permits, and the command says when this one is not.
#
# Usage:
#   bin/ots customers verify user@example.com      # Lookup by email
#   bin/ots customers verify ur1234567890abcdef    # Lookup by extid
#   bin/ots customers verify 123                   # Lookup by Rodauth account ID (full mode)

# The auth app's operations autoloader (apps/web/auth/operations.rb)
# only runs when the auth Rack app boots for HTTP serving; CLI runs
# don't go through that path. Load the op explicitly so the call site
# resolves at runtime. The admin wrapper reuses SetCustomerVerification
# and adds the ColonelAuditEvent for this operator-initiated change.
#
# Auth::Database has to be required alongside it: SetCustomerVerification
# reaches for `Auth::Database.connection` at call time WITHOUT requiring it
# (set_customer_verification.rb:95). Under the autoloader that resolves; from
# the CLI it raised `uninitialized constant Auth::Database` and this command
# could never verify anyone. The unverify path only hit it when there was an
# actual state change, which is why it looked like it worked.
require 'auth/database'
require 'auth/operations/customers/set_verification'

# Customers::Shared must exist before `include Customers::Shared` below.
# Required here (not only from the lib/onetime/cli.rb manifest) so this file
# cannot be loaded in a broken order.
require_relative 'shared'

module Onetime
  module CLI
    class CustomersVerifyCommand < Command
      include Customers::Shared

      # By Customers::SetVerification#missing_sign_in_method.
      NO_SIGN_IN_METHOD = {
        any: 'This account has no password, passkey or linked SSO identity yet.',
        password: 'This account has no password, and this install accepts only passwords.',
        webauthn: 'This account has no passkey, and this install accepts only passkeys. Its owner cannot sign in yet.',
        sso: 'This account has no linked SSO identity, and this install accepts only SSO. Its owner cannot sign in yet.',
      }.freeze

      desc 'Mark an existing customer account as verified'

      argument :identifier,
        type: :string,
        required: true,
        desc: 'Email, extid, or Rodauth account ID of the customer'

      def call(identifier:, **)
        boot_application!

        if identifier.to_s.strip.empty?
          puts 'Error: Identifier is required'
          exit 1
        end

        customer = resolve_customer(identifier)
        unless customer
          puts "Error: Customer not found: #{identifier}"
          exit 1
        end

        if customer.anonymous?
          puts 'Error: Cannot verify anonymous customer'
          exit 1
        end

        obscured = OT::Utils.obscure_email(customer.email)

        op     = Auth::Operations::Customers::SetVerification.new(
          customer: customer,
          verified: true,
          actor: Customers::Shared::CLI_ACTOR,
          verified_by: 'cli_provision',
        )
        result = op.call

        case result
        when :no_change
          puts "#{obscured} is already verified"
        when :success
          puts "Verified: #{obscured}"
        end

        # A verification that leaves the account mailbox-proven is also the
        # retry for a stranded federated subscription claim (#4735), so a
        # :no_change run can still deliver a plan. Report it rather than leaving
        # "already verified" as the whole story.
        if op.federation_claimed?
          puts "Applied the pending federated subscription to #{obscured}'s default workspace"
        end

        # Also said when the account can still sign in another way, which the
        # notice below is silent about.
        if op.sign_up_password_removed?
          puts 'Removed the password the account had before this verification.'
        end

        return unless op.no_sign_in_method?

        puts
        puts NO_SIGN_IN_METHOD.fetch(op.missing_sign_in_method)
        # The password reset is not served where passwords are not accepted.
        return unless [:any, :password].include?(op.missing_sign_in_method)

        puts 'Its owner chooses a password through the password reset on the sign-in page.'
        if Onetime.demo_mode.permits_mail_to?(customer.email)
          puts "The reset link is emailed to #{obscured}."
        else
          # The policy also refuses some characters before the @, so an address
          # on a listed domain can end up here.
          puts "In demo mode no mail is sent to #{obscured}."
          puts 'Mail goes only to plain ASCII addresses on a domain in MAIL_ALLOWED_DOMAINS.'
          puts 'If the domain is not listed, add it and restart every process before the owner requests the reset.'
        end
      rescue Auth::Operations::SetCustomerVerification::NoAuthDatabase => ex
        puts "Error: #{ex.message}. Check AUTH_DATABASE_URL."
        exit 1
      rescue Auth::Operations::SetCustomerVerification::AccountNotFound => ex
        puts "Error: #{ex.message}. " \
             'Run `bin/ots customers sync-auth-accounts` to reconcile.'
        exit 1
      rescue Auth::Operations::SetCustomerVerification::AccountClosed => ex
        puts "Error: #{ex.message}"
        exit 1
      end
    end

    register 'customers verify', CustomersVerifyCommand
  end
end
