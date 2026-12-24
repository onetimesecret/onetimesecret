# apps/web/auth/operations/customers/clear_pending_passwords.rb
#
# frozen_string_literal: true

# Loaded from the CLI (outside the auth app's autoloader), so every
# dependency is required explicitly.
require 'auth/account_statuses'
require 'auth/database'
require 'auth/lib/logging'

module Auth
  module Operations
    module Customers
      # Delete the password hashes of unverified accounts.
      #
      # Release 0.27.0 stored the password at sign-up. Since 0.27.1 the owner
      # chooses it with the emailed link, and any earlier password is replaced
      # or removed at that moment. So the hashes of accounts that are still
      # unverified have no use to their owners, and this removes them all at
      # once. It is an operator's choice and not part of the upgrade.
      #
      # ## Which rows
      #
      # Every hash of an account whose status is Unverified. That includes an
      # account an operator un-verified, whose hash cannot be told apart from
      # one of a sign-up: after an operator verifies it again, its owner needs
      # the password reset.
      #
      # The password on the customer record is not touched. An account made by
      # `bin/ots customers create --no-verified` has it there as well, and
      # signs in with it once an operator verifies the account.
      #
      # ## How
      #
      # The dry run (the default) lists the accounts and writes nothing. A live
      # run makes the same list, then handles each account in a transaction of
      # its own: the accounts row is locked and its status read again before the
      # hash is deleted. The site can be in use during the run. Someone who
      # verifies in the meantime has just chosen a password, and keeps it.
      class ClearPendingPasswords
        # @!attribute dry_run [r]
        #   @return [Boolean]
        # @!attribute results [r]
        #   @return [Array<Hash>] {account_id:, extid:, email:, created_at:,
        #     status:} per account, the email obscured, with :reason on one that
        #     was left alone. Statuses: :due (dry run), :cleared, :kept (it
        #     changed after the list was made: :gone, :not_unverified or
        #     :no_password)
        Result = Data.define(:dry_run, :results) do
          def count(status)
            results.count { |result| result[:status] == status }
          end
        end

        # @param dry_run [Boolean] list only (default). `false` deletes.
        # @param db [Sequel::Database, nil] defaults to Auth::Database.connection
        def initialize(dry_run: true, db: nil)
          @dry_run = dry_run ? true : false
          @db      = db || Auth::Database.connection
          raise Onetime::Problem, 'Auth database unavailable (simple auth mode?)' unless @db
        end

        # @return [Result]
        # @raise [Sequel::Error] the database did not answer; the run stops,
        #   and hashes deleted before that stay deleted
        def call
          results = pending.map { |row| @dry_run ? entry(row, :due) : clear(row) }
          result  = Result.new(dry_run: @dry_run, results: results)

          Auth::Logging.log_operation(
            :clear_pending_passwords,
            dry_run: @dry_run,
            found: results.size,
            cleared: result.count(:cleared),
          )

          result
        end

        private

        def pending
          @db[:accounts]
            .where(status_id: Auth::AccountStatuses::UNVERIFIED)
            .where(id: @db[:account_password_hashes].select(:id))
            .order(:id)
            .select(:id, :email, :external_id, :created_at)
            .all
        end

        def clear(row)
          status, reason = @db.transaction { clear_locked(row[:id]) }
          entry(row, status, reason)
        end

        def clear_locked(id)
          row = @db[:accounts].where(id: id).for_update.first
          return [:kept, :gone] unless row
          return [:kept, :not_unverified] unless row[:status_id] == Auth::AccountStatuses::UNVERIFIED
          return [:kept, :no_password] if @db[:account_password_hashes].where(id: id).delete.zero?

          [:cleared]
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
