# lib/onetime/cli/customers/sync_auth_accounts_command.rb
#
# frozen_string_literal: true

#
# Synchronizes customer records from Redis to Auth application SQL database.
# Primary use case: Switching from auth mode=simple to mode=full.
#
# This command creates account records in the Rodauth database for existing
# customers in Redis, linking them via external_id for future synchronization.
#
# PREREQUISITE: Familia v1→v2 migration must be complete
#
# This command expects customers to be in Redis DB 0 with populated indexes
# (Familia v2 layout). If you're running Familia v1 (customers in DB 6),
# you must first run the data migration:
#
#   cd migrations/2026-01-28
#   bundle exec ruby jobs/pipeline.rb      # Transform data
#   bundle exec ruby jobs/06_load.rb       # Load to DB 0
#
# The command uses Customer.instances (a sorted set index) to enumerate all
# customers. This index is only populated in Familia v2 when customers are
# saved with the :object_identifier feature enabled.
#
# A customer record whose account closure started and did not finish
# (Customer#closing?) is skipped: its auth account was deleted on purpose,
# and a closure deletes the accounts row outright (#4819), so nothing in
# the auth database says so any more. Re-creating the row would reopen the
# account through a password reset. Finish such closures with
# `bin/ots customers finish-closures` instead.
#
# An accounts row that has the address of a customer and does not name it is
# linked only when nothing says that it may belong to somebody else, because
# everybody who can sign in to the row gets the customer record. A row with an
# SSO identity, or one that names another customer, is reported and left alone.
# That includes a customer that is gone: it was removed while the row stayed,
# and the customer that has the address now can be somebody else. An operator
# who has looked at the row links it with --link-account. The rest (an empty
# external_id) is what the next sign-in with the account's own credential or
# mailbox repairs as well (Auth::Operations::SyncSession).
#
# An accounts row that names its customer and has another address gets the
# customer's: an address changed in simple mode is changed in Redis alone, and
# the old mailbox could otherwise still reset the password in full mode
# (Auth::Operations::Customers::AlignAccountEmail).

# The CLI runs outside the auth app's autoloader.
require 'auth/operations/sync_session'
require 'auth/operations/customers/align_account_email'
require 'onetime/models/colonel_audit_event'
require_relative 'shared'

module Onetime
  module CLI
    class SyncAuthAccountsCommand < Command
      BATCH_SIZE = 1000

      # The audit event of --link-account. Of what the sweep does, only a
      # changed address has one (AlignAccountEmail::AUDIT_VERB).
      LINK_AUDIT_VERB = 'customer.link_auth_account'

      # A larger number is no accounts.id, and PostgreSQL refuses to compare it.
      ACCOUNT_ID = /\A\d{1,18}\z/

      desc 'Synchronize customer records from Redis to Auth SQL database'

      option :run,
        type: :boolean,
        default: false,
        desc: 'Execute synchronization (required for actual operation)'

      option :link_account,
        type: :string,
        default: nil,
        desc: 'Link only this accounts row (its id) to the customer with its address, after a review'

      option :help,
        type: :boolean,
        default: false,
        aliases: ['h'],
        desc: 'Show help message'

      option :verbose,
        type: :boolean,
        default: false,
        aliases: ['v'],
        desc: 'Show detailed progress for each customer'

      def call(run: false, link_account: nil, help: false, verbose: false, **)
        return show_usage_help if help

        boot_application!

        # Check that full mode is enabled
        unless Onetime.auth_config.full_enabled?
          puts <<~MESSAGE

            ⚠️  Full auth mode is not enabled.

            This command is only useful when switching from simple to full mode.
            Please set authentication.mode to 'full' in your config or use:

              AUTHENTICATION_MODE=full bin/ots customers sync-auth-accounts

          MESSAGE
          return
        end

        # Require database connection
        db = Auth::Database.connection
        unless db
          puts <<~MESSAGE

            ❌ Could not connect to Auth database.

            Please ensure your database configuration is correct:
            - AUTH_DATABASE_URL environment variable, or
            - authentication.database_url in config file

          MESSAGE
          return
        end

        return link_one_account(db, link_account, dry_run: !run) if link_account

        puts "\nAuth Account Synchronization Tool"
        puts '=' * 60

        # Get all customers from Redis (Familia v2 pattern)
        # The instances sorted set is populated by the :object_identifier feature
        all_customer_ids = Onetime::Customer.instances.all
        total_customers  = all_customer_ids.size

        if total_customers.zero?
          puts <<~MESSAGE

            ⚠️  No customers found in Redis DB 0.

            This command requires the Familia v1→v2 migration to be complete.
            Customer data must be in DB 0 with populated indexes.

            If customers exist in legacy databases (DB 6/7/8), run the migration first:

              cd migrations/2026-01-28
              bundle exec ruby jobs/pipeline.rb      # Transform data
              bundle exec ruby jobs/06_load.rb       # Load to DB 0

          MESSAGE
          return
        end

        puts "\nDiscovered #{total_customers} customers in Redis"

        # Check for dry-run mode
        dry_run = !run
        if dry_run
          puts "\nDRY RUN MODE - No changes will be made"
          puts "To execute synchronization, run with --run flag\n"
        end

        # Build skip set from already-synced accounts for resume capability
        existing_extids = Set.new(
          db[:accounts]
            .where(Sequel.~(external_id: nil))
            .select_map(:external_id),
        )
        puts "Found #{existing_extids.size} existing accounts (will skip)"

        # Track statistics
        stats = {
          total: 0,
          skipped_anonymous: 0,
          skipped_system: 0,
          skipped_existing: 0,
          skipped_closing: 0,
          needs_review: [],
          addresses_changed: [],
          addresses_kept: [],
          created: 0,
          linked: 0,
          errors: [],
        }

        # Verbose level (0 = none, 1 = some, 2+ = all details)
        verbose_level = verbose ? 1 : 0

        # Process customers in batches
        # NOTE: instances.all returns objids (the identifier_field for Customer)
        all_customer_ids.each_slice(BATCH_SIZE).with_index do |batch_ids, batch_idx|
          batch_start = batch_idx * BATCH_SIZE
          process_batch(db, batch_ids, batch_start, existing_extids, stats, verbose_level, total_customers, dry_run)
        end

        # Clear progress line
        print "\r" + (' ' * 80) + "\r" if verbose_level == 0

        # Report results
        puts "\n" + ('=' * 60)
        puts "Synchronization #{dry_run ? 'Preview' : 'Complete'}"
        puts '=' * 60
        puts "\nStatistics:"
        puts "  Total customers:     #{stats[:total]}"
        puts "  Skipped (anonymous): #{stats[:skipped_anonymous]}"
        puts "  Skipped (system):    #{stats[:skipped_system]}"
        puts "  Skipped (existing):  #{stats[:skipped_existing]}"
        puts "  Skipped (closing):   #{stats[:skipped_closing]}"
        puts "  Skipped (review):    #{stats[:needs_review].size}"
        puts "  Linked:              #{stats[:linked]}"
        puts "  Created:             #{stats[:created]}"
        puts "  Address updated:     #{stats[:addresses_changed].size}"
        puts "  Address kept:        #{stats[:addresses_kept].size}"

        if stats[:skipped_closing].positive?
          puts <<~MESSAGE

            #{stats[:skipped_closing]} customer record(s) belong to an account closure that did
            not finish. Their auth accounts were deleted on purpose and are not
            re-created here. Finish them with: bin/ots customers finish-closures
          MESSAGE
        end

        print_changed_addresses(stats[:addresses_changed], dry_run) if stats[:addresses_changed].any?
        print_kept_addresses(stats[:addresses_kept]) if stats[:addresses_kept].any?
        print_rows_to_review(stats[:needs_review]) if stats[:needs_review].any?

        if stats[:errors].any?
          puts "\n  Errors:              #{stats[:errors].size}"
          if verbose_level > 0
            puts "\n  Error details:"
            stats[:errors].each { |err| puts "    • #{err}" }
          end
        end

        if dry_run
          puts <<~MESSAGE

            To execute synchronization, run:
              bin/ots customers sync-auth-accounts --run

          MESSAGE
        else
          puts <<~MESSAGE

            ✅ Synchronization complete!

            Next steps:
            1. Verify accounts in database using your DB client
               Example: SELECT COUNT(*) FROM accounts;
            2. Test login with existing credentials
            3. Update authentication.mode to 'full' in config if not already set

          MESSAGE
        end
      end

      private

      def process_batch(db, batch_ids, batch_start, existing_extids, stats, verbose_level, total, dry_run)
        batch_processed_extids = []
        aligned                = []

        # Batch-load all customers in one pipelined Redis call
        customers = Onetime::Customer.load_multi(batch_ids)
        # Read after the customers (see AlignAccountEmail, :changed_recently)
        rows      = open_rows_of(db, customers)

        db.transaction do
          customers.each_with_index do |customer, idx|
            global_idx     = batch_start + idx
            stats[:total] += 1

            unless customer
              stats[:skipped_system] += 1
              next
            end

            # Skip anonymous customers (they shouldn't be in auth DB)
            if customer.anonymous?
              stats[:skipped_anonymous] += 1
              puts "  [#{global_idx+1}/#{total}] Skipping anonymous: #{customer.custid}" if verbose_level > 0
              next
            end

            # Skip system customers (GLOBAL, etc.) - check both custid and email
            # because migrated data may have GLOBAL as the email value
            if customer.global? || customer.email.to_s.upcase == 'GLOBAL'
              stats[:skipped_system] += 1
              puts "  [#{global_idx+1}/#{total}] Skipping system: #{customer.custid}" if verbose_level > 0
              next
            end

            # Skip customers without valid email format
            unless customer.email.to_s.include?('@')
              stats[:skipped_system] += 1
              puts "  [#{global_idx+1}/#{total}] Skipping invalid email: #{customer.email}" if verbose_level > 0
              next
            end

            # Skip already-synced (resume support)
            if existing_extids.include?(customer.extid)
              stats[:skipped_existing] += 1
              row                       = rows[customer.extid]
              if row && !customer.closing?
                alignment = align_address(db, customer, row, stats, dry_run)
                aligned << alignment if alignment.status == :aligned
              end
              puts "  [#{global_idx+1}/#{total}] Already synced: #{obscure_email(customer.email)}" if verbose_level > 1
              next
            end

            # Skip an interrupted closure: the auth account was deleted on
            # purpose and must not come back (see the header comment).
            if customer.closing?
              stats[:skipped_closing] += 1
              if verbose_level > 0
                puts "  [#{global_idx+1}/#{total}] Skipping interrupted closure: #{obscure_email(customer.email)}"
              end
              next
            end

            # Check if account already exists by email
            existing_account = db[:accounts]
              .where(email: customer.email)
              .where(status_id: [1, 2])  # Only active accounts
              .first

            if existing_account
              # Account exists - verify/update external_id link if needed
              if existing_account[:external_id] == customer.extid
                stats[:skipped_existing] += 1
                if verbose_level > 1
                  puts "  [#{global_idx+1}/#{total}] ✓ Already synced: #{obscure_email(customer.email)} (#{existing_account[:id]})"
                end
              elsif (reasons = reasons_to_review(db, existing_account)).any?
                stats[:needs_review] << "#{describe_row(db, existing_account, customer)}: #{reasons.join('; ')}"
              elsif dry_run
                puts "  [#{global_idx+1}/#{total}] Would link account #{existing_account[:id]} → extid #{customer.extid}"
                stats[:linked] += 1
              else
                db[:accounts]
                  .where(id: existing_account[:id])
                  .update(external_id: customer.extid, updated_at: Sequel::CURRENT_TIMESTAMP)
                stats[:linked] += 1
                if verbose_level > 0
                  puts "  [#{global_idx+1}/#{total}] ↔ Linked: #{obscure_email(customer.email)} → extid #{customer.extid}"
                end
                batch_processed_extids << customer.extid
              end
            elsif dry_run
              puts "  [#{global_idx+1}/#{total}] Would create: #{obscure_email(customer.email)}"
              stats[:created] += 1
            else
              # Determine status based on customer state
              status_id = customer.account_verified? ? 2 : 1  # 2=Verified, 1=Unverified

              # Create account using raw SQL to match Rodauth schema
              account_id = db[:accounts].insert(
                email: customer.email,
                external_id: customer.extid,
                status_id: status_id,
                created_at: Sequel::CURRENT_TIMESTAMP,
                updated_at: Sequel::CURRENT_TIMESTAMP,
              )

              stats[:created] += 1
              if verbose_level > 0
                puts "  [#{global_idx+1}/#{total}] ✓ Created: #{obscure_email(customer.email)} (#{account_id})"
              end
              batch_processed_extids << customer.extid
            end

            # Progress indicator for non-verbose mode
            if verbose_level == 0 && (stats[:total] % 100 == 0)
              print "\r  Progress: #{stats[:total]}/#{total} customers processed"
            end
          end
        end

        aligned.each do |alignment|
          Auth::Operations::Customers::AlignAccountEmail.record_audit(alignment, actor: Customers::Shared::CLI_ACTOR)
        end

        # Transaction succeeded — update skip set for subsequent batches
        existing_extids.merge(batch_processed_extids)

        # Batch progress
        batch_num     = (batch_start / BATCH_SIZE) + 1
        total_batches = (total.to_f / BATCH_SIZE).ceil
        puts "  Batch #{batch_num}/#{total_batches} committed (#{batch_processed_extids.size} records)" if verbose_level > 0
      rescue Sequel::Error => ex
        batch_num = (batch_start / BATCH_SIZE) + 1
        puts "\nBatch #{batch_num} failed at offset #{batch_start}:"
        puts "  Error: #{ex.message}"
        puts "  Last processed: #{batch_processed_extids&.last || 'none'}"
        puts "\nTo resume, re-run the command. Already-synced records will be skipped."
        raise
      end

      # The open rows that name one of these customers, by extid.
      def open_rows_of(db, customers)
        extids = customers.compact.map(&:extid)
        db[:accounts]
          .where(external_id: extids, status_id: [1, 2])
          .select(:id, :email, :external_id)
          .as_hash(:external_id)
      end

      # @return [Auth::Operations::Customers::AlignAccountEmail::Result]
      def align_address(db, customer, row, stats, dry_run)
        result = Auth::Operations::Customers::AlignAccountEmail
          .new(db: db, customer: customer, account: row, dry_run: dry_run).call
        line   = "account #{result.account_id}, customer #{result.extid}, #{result.from} → #{result.to}"

        case result.status
        when :aligned, :planned
          line                      += ' (unverified: see below)' if result.unproven
          stats[:addresses_changed] << line
        when :address_taken
          stats[:addresses_kept] << "#{line}: account #{result.holder_id} has that address"
        when :address_refused
          stats[:addresses_kept] << "#{line}: the database refused that address"
        when :changed_recently
          stats[:addresses_kept] << "#{line}: the account was changed a moment ago"
        end
        result
      end

      # Printed with and without --verbose: the person signs in with the other
      # address from now on.
      def print_changed_addresses(rows, dry_run)
        puts <<~MESSAGE

          #{rows.size} account row(s) #{dry_run ? 'would get' : 'got'} the current address of their customer:

          #{rows.map { |row| "  #{row}" }.join("\n")}
        MESSAGE
        return unless rows.any? { |row| row.end_with?('(unverified: see below)') }

        puts <<~MESSAGE

          Nobody has proven the address of an unverified customer. Where the install
          verifies accounts, it cannot sign in. When you know that the address is
          right:
            bin/ots customers verify <address>
        MESSAGE
      end

      def print_kept_addresses(rows)
        puts <<~MESSAGE

          #{rows.size} account row(s) still have a different address than their customer.
          Whoever has the mailbox of that address can reset the password:

          #{rows.map { |row| "  #{row}" }.join("\n")}

          For an account that was changed a moment ago, run this command again in
          a few minutes. For an address that another account has, see whose it is:
            bin/ots customers diagnose <external_id>
          and run this command again when that account has a different address or
          is closed. When that does not happen (two accounts have each other's
          address, or the customer of the other account is gone), correct the
          accounts table by hand.
        MESSAGE
      end

      # Why the row may belong to somebody other than the customer with its
      # address. Empty when nothing says so.
      def reasons_to_review(db, account)
        reasons = []
        reasons << 'it has an SSO identity' if sso_providers(db, account).any?
        named   = other_customer(account)
        if named
          reasons << "its external_id names another customer, #{named.extid}"
        elsif !account[:external_id].to_s.empty?
          reasons << "its external_id names a customer that is gone, #{account[:external_id]}"
        end
        reasons
      end

      def sso_providers(db, account)
        db[:account_identities].where(account_id: account[:id]).select_map(:provider).uniq.sort
      end

      # @return [Onetime::Customer, nil] the customer the row names, when it exists
      def other_customer(account)
        extid = account[:external_id].to_s
        Onetime::Customer.find_by_extid(extid) unless extid.empty?
      end

      def describe_row(db, account, customer)
        providers = sso_providers(db, account)
        "account #{account[:id]}, customer #{customer.extid}, #{obscure_email(account[:email])}, " \
          "SSO: #{providers.empty? ? 'none' : providers.join(', ')}"
      end

      # Printed with and without --run and --verbose: the customer of such a
      # row stays without an account until an operator decides.
      def print_rows_to_review(rows)
        puts <<~MESSAGE

          #{rows.size} account row(s) have the address of a customer and may belong to
          somebody else. They were not linked:

          #{rows.map { |row| "  #{row}" }.join("\n")}

          Everybody who can sign in to a row gets the customer it is linked to.
          See who that is, with the external_id of the customer:
            bin/ots customers diagnose <external_id>
          Link the row when all of its sign-in methods belong to that customer:
            bin/ots customers sync-auth-accounts --link-account <account_id> --run
        MESSAGE
      end

      # Links the one row an operator has looked at. What the sweep leaves for
      # review is no reason to refuse here: this is the answer to it.
      def link_one_account(db, id, dry_run:)
        fail_with("--link-account takes the id of a row in accounts (got #{id.inspect})") unless id.match?(ACCOUNT_ID)

        account = db[:accounts].where(id: id.to_i, status_id: [1, 2]).first
        fail_with("there is no open account #{id}") unless account

        customer = customer_at_address_of(account)
        fail_with("no customer record has the address of account #{account[:id]}") unless customer

        return puts('Nothing to do: the account names this customer already.') if account[:external_id] == customer.extid

        refuse_unlinkable_customer(db, customer)

        previous = other_customer(account)
        puts "  #{describe_row(db, account, customer)}"
        puts "  Customer #{previous.extid} loses this account and has none afterwards." if previous

        if dry_run
          puts "  Would link account #{account[:id]} → extid #{customer.extid}"
          puts "\nNothing was written. Run the same command with --run to link it."
          return
        end

        # A login the row has is the objid of the customer it named before.
        # backfill-logins gives a row without one that of its customer.
        db[:accounts].where(id: account[:id])
          .update(external_id: customer.extid, login: nil, updated_at: Sequel::CURRENT_TIMESTAMP)
        Onetime::ColonelAuditEvent.record(
          actor: Customers::Shared::CLI_ACTOR,
          verb: LINK_AUDIT_VERB,
          target: customer.extid,
          result: :success,
          detail: {
            account_id: account[:id],
            previous_external_id: account[:external_id],
            sso_providers: sso_providers(db, account),
          },
        )
        puts "  Linked account #{account[:id]} → extid #{customer.extid}"
        puts '  Next: bin/ots customers backfill-logins (it gives the account its login)'
      end

      # The lookup of a sign-in that repairs the link, and of the log line of
      # one that may not. An email index entry can name a customer that has
      # moved to another address; that one is not at this address.
      def customer_at_address_of(account)
        customer = Auth::Operations::SyncSession.customer_at_address(account[:email])
        customer if customer && OT::Utils.same_mailbox?(customer.email, account[:email])
      end

      def refuse_unlinkable_customer(db, customer)
        closing = "the closure of customer #{customer.extid} did not finish: run bin/ots customers finish-closures"
        fail_with(closing) if customer.closing?

        holder = db[:accounts].where(external_id: customer.extid).get(:id)
        fail_with("customer #{customer.extid} is linked to account #{holder} already") if holder
      end

      def fail_with(message)
        puts "Error: #{message}"
        exit 1
      end

      def obscure_email(email)
        return 'anonymous' if email.to_s.empty?

        OT::Utils.obscure_email(email)
      end

      def show_usage_help
        puts <<~USAGE

          Auth Account Synchronization Tool

          Usage:
            bin/ots customers sync-auth-accounts [options]

          Description:
            Synchronizes customer records from Redis to the Auth SQL database.
            Creates account records for existing customers, enabling migration
            from simple auth mode to full (Rodauth) auth mode.

          Options:
            --run                 Execute synchronization (required for actual operation)
            --dry-run             Show what would be synchronized without executing (default)
            --link-account ID     Link only this accounts row to the customer with its
                                  address, after a review (see Notes); needs --run too
            --verbose, -v         Show detailed progress for each customer
            --help, -h            Show this help message

          Examples:
            # Preview synchronization
            bin/ots customers sync-auth-accounts

            # Execute synchronization
            bin/ots customers sync-auth-accounts --run

            # Execute with detailed progress
            bin/ots customers sync-auth-accounts --run --verbose

            # Link one row the sweep left for review
            bin/ots customers sync-auth-accounts --link-account 42 --run

          Notes:
            - Command is idempotent (safe to run multiple times)
            - Skips anonymous customers automatically
            - Skips customers whose account closure was interrupted; a deleted
              auth account is never re-created (finish those closures with
              bin/ots customers purge ID)
            - Gives an account the address of the customer it names, when that was
              changed in simple mode. Emailed links to the old address stop
              working. Accounts it has to leave are printed under "Address kept"
            - Links an existing account that has the address of a customer and
              names no customer, through external_id
            - Leaves such an account alone when it has an SSO identity or names
              another customer, also one that is gone, and prints it under
              "Skipped (review)". Everybody who can sign in to an account gets the
              customer it is linked to: look at it with
              bin/ots customers diagnose, then link it with --link-account
            - Exits 0 when accounts were left for review
            - Creates new accounts with appropriate status (verified/unverified)
            - Requires full auth mode to be enabled

        USAGE
        true
      end
    end

    register 'customers sync-auth-accounts', SyncAuthAccountsCommand
  end
end
