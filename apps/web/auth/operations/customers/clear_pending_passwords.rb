# apps/web/auth/operations/customers/clear_pending_passwords.rb
#
# frozen_string_literal: true

# Loaded from the CLI (outside the auth app's autoloader), so every
# dependency is required explicitly.
require 'auth/database'
require 'auth/lib/logging'
require 'auth/operations/discard_unproven_password'

module Auth
  module Operations
    module Customers
      # Delete the passwords of pending sign-ups.
      #
      # Release 0.27.0 stored the password at sign-up. Since 0.27.1 the owner
      # chooses it with the emailed link, and every way to verify a pending
      # sign-up replaces or removes an earlier one. So those passwords have no
      # use to the owners of the accounts, and this removes them all at once.
      # It is an operator's choice and not part of the upgrade.
      #
      # ## Which accounts
      #
      # The pending sign-ups that have a password hash
      # (DiscardUnprovenPassword.pending_sign_ups). An account made by
      # `bin/ots customers create --no-verified`, or un-verified after its owner
      # had verified it, is not one, and keeps its password. So does an account
      # that is verified already.
      #
      # As at a verification, the password on the customer record goes too
      # (DiscardUnprovenPassword).
      #
      # ## How
      #
      # The dry run (the default) lists the accounts and writes nothing. A live
      # run makes the same list, then handles each account in a transaction of
      # its own: the accounts row is locked and read again before the password
      # is deleted. The site can be in use during the run. Someone who
      # verifies in the meantime has just chosen a password, and keeps it.
      class ClearPendingPasswords
        # @!attribute dry_run [r]
        #   @return [Boolean]
        # @!attribute results [r]
        #   @return [Array<Hash>] {account_id:, extid:, email:, created_at:,
        #     status:} per account, the email obscured, with :reason on one that
        #     was left alone. Statuses: :due (dry run), :cleared, :kept (it
        #     changed after the list was made: :gone, :not_pending or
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
        # @raise [Sequel::Error, Redis::BaseError] a store did not answer; the
        #   run stops, and passwords deleted before that stay deleted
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
          DiscardUnprovenPassword.pending_sign_ups(@db[:accounts])
            .where(id: @db[:account_password_hashes].select(:id))
            .order(:id)
            .select(:id, :email, :external_id, :created_at)
            .all
        end

        # One log line per password, so that a run that stops part way leaves
        # a record of what it deleted.
        def clear(row)
          status, reason = @db.transaction { clear_locked(row[:id]) }
          if status == :cleared
            Auth::Logging.log_operation(
              :pending_password_cleared, account_id: row[:id], external_id: row[:external_id]
            )
          end
          entry(row, status, reason)
        end

        def clear_locked(id)
          row = @db[:accounts].where(id: id).for_update.first
          return [:kept, :gone] unless row
          return [:kept, :not_pending] if DiscardUnprovenPassword.pending_sign_ups(@db[:accounts].where(id: id)).empty?
          return [:kept, :no_password] if @db[:account_password_hashes].where(id: id).empty?

          customer = Onetime::Customer.find_by_extid(row[:external_id]) if row[:external_id]
          DiscardUnprovenPassword.call(db: @db, account: row, customer: customer)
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
