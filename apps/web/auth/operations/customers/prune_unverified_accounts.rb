# apps/web/auth/operations/customers/prune_unverified_accounts.rb
#
# frozen_string_literal: true

# Loaded from the CLI (outside the auth app's autoloader), so every
# dependency is required explicitly.
require 'auth/account_statuses'
require 'auth/database'
require 'auth/lib/logging'
require 'auth/operations/remove_authentication_data'

module Auth
  module Operations
    module Customers
      # Delete the unverified `accounts` rows whose customer record is gone
      # (review finding R3-02).
      #
      # ## The problem
      #
      # Release 0.27.0 expired the customer record of an unverified account
      # with a key TTL. That removes the customer hash alone: the accounts row,
      # its verification key and the email index entry stayed behind.
      # Customers::ExpireUnverified finds an account through its customer
      # record, so it never sees these rows.
      #
      # ## Which rows
      #
      # A row is removed only when all of this is true:
      #
      #   - Its status is Unverified. A verified row is a sign-in and a closed
      #     one belongs to Customers::PruneClosedAccounts.
      #   - It was created longer ago than an unverified account is kept
      #     (Customer.unverified_account_ttl). The database compares created_at
      #     with its own clock, as it does for the verification key
      #     (Auth::Config::Features::VerificationKey). When that period is 0,
      #     unverified accounts are kept without end and no row is removed.
      #   - No customer record exists, neither under the row's external_id nor
      #     under its address. The second lookup finds the record of a sign-up
      #     that stopped before the two were linked. A lookup that fails
      #     raises: a datastore that does not answer is not a missing record,
      #     and the run stops there.
      #
      # ## How
      #
      # The dry run (the default) lists the rows and writes nothing. A live run
      # makes the same list, then removes each row in a transaction of its own:
      # the row is locked and its status read again, the row and everything
      # that references it are deleted, and the customer record is looked up
      # once more as the last step before the commit. Resend creates that
      # record for such an account (VerificationKey#customer_record_for_resend?),
      # and finding it rolls the deletion back.
      #
      # The stale email index entry is released in the same transaction
      # (Customer.release_stale_email_index). A sign-up treats an address that
      # is still in that index as taken, and Resend needs the row, so an
      # address with its index entry and no row could use neither. When the
      # entry cannot be released, the row stays and the result says so.
      #
      # ## Not on the scheduler
      #
      # Only `bin/ots customers prune-unverified-accounts` runs this. No
      # current release leaves such rows, so it is one run after an upgrade.
      # A process pointed at the wrong or an emptied datastore finds no
      # customer record for any row, and the dry run shows that before
      # anything is deleted. The default workspace such an account had is not
      # touched; `bin/ots organizations doctor --all` lists it.
      class PruneUnverifiedAccounts
        # @!attribute dry_run [r]
        #   @return [Boolean]
        # @!attribute period [r]
        #   @return [Integer] seconds an unverified account is kept; 0 when
        #     they do not expire, and nothing is listed or removed
        # @!attribute results [r]
        #   @return [Array<Hash>] {account_id:, extid:, email:, created_at:,
        #     status:} per row, the email obscured, with :reason on a row that
        #     stayed. Statuses: :due (dry run), :removed, :kept (it changed
        #     after the list was made: :gone, :not_unverified or
        #     :customer_found), :blocked (:address_not_released)
        Result = Data.define(:dry_run, :period, :results) do
          def count(status)
            results.count { |result| result[:status] == status }
          end
        end

        # Rows per page of the scan.
        PAGE_SIZE = 500

        # @param dry_run [Boolean] list only (default). `false` deletes.
        # @param db [Sequel::Database, nil] defaults to Auth::Database.connection
        def initialize(dry_run: true, db: nil)
          @dry_run = dry_run ? true : false
          @db      = db || Auth::Database.connection
          raise Onetime::Problem, 'Auth database unavailable (simple auth mode?)' unless @db

          @db.extension :date_arithmetic
          @period = Onetime::Customer.unverified_account_ttl
        end

        # @return [Result]
        # @raise [Sequel::Error, Redis::BaseError] a store did not answer; the
        #   run stops, and rows removed before that stay removed
        def call
          results = leftovers.map { |row| @dry_run ? entry(row, :due) : remove(row) }
          result  = Result.new(dry_run: @dry_run, period: @period, results: results)

          Auth::Logging.log_operation(
            :prune_unverified_accounts,
            dry_run: @dry_run,
            found: results.size,
            removed: result.count(:removed),
            blocked: result.count(:blocked),
          )

          result
        end

        private

        # Read in pages by id: most rows past the period can have a customer
        # record, and they are read again on every run.
        def leftovers
          return [] unless @period.positive?

          found   = []
          last_id = 0
          loop do
            page    = expired_rows.where { id > last_id }.order(:id).limit(PAGE_SIZE).all
            break if page.empty?

            found.concat(page.reject { |row| customer_for(row) })
            last_id = page.last[:id]
          end
          found
        end

        def expired_rows
          created_before = Sequel.date_sub(Sequel::CURRENT_TIMESTAMP, seconds: @period)
          @db[:accounts]
            .where(status_id: Auth::AccountStatuses::UNVERIFIED)
            .where(Sequel[:created_at] <= created_before)
            .select(:id, :email, :external_id, :created_at)
        end

        # @return [Onetime::Customer, nil]
        def customer_for(row)
          Onetime::Customer.find_by_extid(row[:external_id]) || Onetime::Customer.find_by_email(address(row))
        end

        def address(row)
          OT::Utils.normalize_email(row[:email])
        end

        def remove(row)
          status, reason = :removed
          @db.transaction do
            status, reason = delete_locked(row[:id])
            raise Sequel::Rollback unless status == :removed
          end

          if status == :removed
            Auth::Logging.log_auth_event(
              :unverified_account_row_removed,
              level: :info,
              account_id: row[:id],
              external_id: row[:external_id],
            )
          end
          entry(row, status, reason)
        end

        # Inside the transaction. Anything but :removed rolls it back.
        def delete_locked(id)
          row = @db[:accounts].where(id: id).for_update.first
          return [:kept, :gone] unless row
          return [:kept, :not_unverified] unless row[:status_id] == Auth::AccountStatuses::UNVERIFIED

          RemoveAuthenticationData.delete_dependent_rows(@db, id)
          @db[:accounts].where(id: id).delete

          Onetime::Customer.release_stale_email_index(address(row))
          return [:kept, :customer_found] if customer_for(row)
          return [:blocked, :address_not_released] if Onetime::Customer.email_exists?(address(row))

          [:removed]
        end

        def entry(row, status, reason = nil)
          {
            account_id: row[:id],
            extid: row[:external_id],
            email: OT::Utils.obscure_email(row[:email]),
            created_at: Auth::DatabaseConnection.timestamp(@db, row[:created_at])&.utc,
            status: status,
            reason: reason,
          }.compact
        end
      end
    end
  end
end
