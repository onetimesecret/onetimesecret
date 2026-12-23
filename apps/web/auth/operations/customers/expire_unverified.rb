# apps/web/auth/operations/customers/expire_unverified.rb
#
# frozen_string_literal: true

# Loaded from the scheduler and the CLI (outside the auth app's autoloader),
# so every dependency is required explicitly.
require 'auth/account_statuses'
require 'auth/database'
require 'auth/lib/logging'
require 'auth/operations/customers/purge'

module Auth
  module Operations
    module Customers
      # Remove the accounts that were never verified and have reached their
      # deadline (Onetime::Customer::Features::UnverifiedExpiration).
      #
      # ## What it does
      #
      # Reads the entries of Customer.unverified_expirations whose deadline
      # has passed, earliest first, and settles each one:
      #
      #   - No customer record: the entry is dropped.
      #   - The record is verified, or in full auth mode its accounts row is:
      #     the entry is dropped and the account is kept. A verified account
      #     is never removed here, whichever store says so.
      #   - The deadline was cancelled after the entries were read: the
      #     account is kept. An un-verify does that for an account that was in
      #     use (SetCustomerVerification#release_from_expiry!), and then both
      #     stores say unverified.
      #   - Otherwise the account is removed through Customers::Purge, the
      #     lifecycle `bin/ots customers purge` runs, with the same
      #     preflight: the customer record and its indexes, the default
      #     workspace and membership, and in full mode the accounts row with
      #     its verification key go together. A purge that is refused or
      #     stops part way leaves the record, and the next attempt waits
      #     RETRY_AFTER, so one blocked record does not hold the front of
      #     the queue. Its deadline stays where it was: the verify-account
      #     route refuses the emailed key from the deadline on
      #     (Auth::Config::Hooks::Account), and a retry must not make the
      #     key work again.
      #
      # The dry run (the default) lists what is due and writes nothing.
      #
      # ## Verification during a removal
      #
      # The owner can follow the verification link after the check above and
      # before the account is gone. So the purge reads the state again
      # immediately before each thing it removes (Purge, proceed_if:), the
      # default workspace included, and stops when either store says
      # verified or the deadline is gone. The account itself is deleted only
      # while it is not verified, and that is read in the same atomic step as
      # the deletion (keep_auth_status:): in full auth mode inside the
      # deleting transaction, after the lock on the accounts row; in simple
      # mode, where the record is the account, under WATCH on the record
      # (Customer#destroy_unless_verified!). A verification that is stored
      # first keeps the account. One that comes later finds no accounts row
      # in full auth mode; in simple mode a request that had read the record
      # before the deletion saves it again, verified, so that account stays
      # too. The entry of an account kept this way is dropped like any other
      # verified one. A removal stopped after its first step has already
      # deleted the default workspace, which the next signed-in request
      # creates again, and revoked the sessions.
      #
      # ## Audit
      #
      # Each purge runs with `self_service: true`. Nobody asked for these
      # removals, and that flag is used for what it does: its events go to
      # the security trail and refusals are logged only. The number of
      # accounts expiring is set by unauthenticated sign-ups, and the
      # operator trail is capped and trimmed oldest-first, so these events
      # must not be written to it.
      #
      # ## Records created by 0.27.0
      #
      # 0.27.0 expired an unverified customer with a key TTL, which removes
      # the customer hash alone. A live run first replaces any such TTL with
      # a deadline (Customer#adopt_key_expiration!). The first one looks at
      # the records saved within ADOPTION_HORIZON, which covers every record
      # that can still carry one unless the configured period was longer
      # than that. Each later one looks at the records saved since the run
      # before it began, less ADOPTION_OVERLAP: only a 0.27.0 process gives
      # a sign-up a key TTL, and its save moves the record's score in
      # Customer.instances. The record of an account its owner deleted
      # carries a key TTL of its own and is not adopted.
      #
      # ## Simple auth mode by default
      #
      # A process whose environment lacks AUTHENTICATION_MODE resolves
      # simple mode whatever the install runs
      # (Onetime::AuthConfig#simple_by_default?). On a full-mode install it
      # would delete the customer record and leave the accounts row, so a
      # live run in that state refuses (AuthModeError), as
      # Customers::FinishClosures does.
      class ExpireUnverified
        # @!attribute adopted [r]
        #   @return [Integer] records whose 0.27.0 key TTL was replaced
        # @!attribute results [r]
        #   @return [Array<Hash>] {objid:, extid:, status:} per due entry,
        #     with :stage and :blockers on a deferred one. Statuses: :due
        #     (dry run), :expired, :gone, :verified, :account_verified,
        #     :cancelled, :deferred
        Result = Data.define(:dry_run, :adopted, :results) do
          def count(status)
            results.count { |result| result[:status] == status }
          end
        end

        # Raised by #call on a live run while the process resolves simple
        # auth mode by default (see the class comment). Nothing was removed.
        class AuthModeError < StandardError; end

        AUTH_MODE_MESSAGE = 'AUTHENTICATION_MODE is not set, so simple auth mode was resolved by default: ' \
                            'on a full-mode install the auth account would be left behind. Export ' \
                            'AUTHENTICATION_MODE=full on a full-mode install, or =simple on a simple-mode ' \
                            'one. No unverified account was removed.'

        REASON = 'the sign-up was never verified and reached its expiry'

        # Due entries settled per run.
        DEFAULT_LIMIT = 100

        # Seconds a record whose purge did not complete waits for its next
        # attempt.
        RETRY_AFTER = 24 * 60 * 60

        # How far back in Customer.instances (scored by last save) the
        # first adoption of 0.27.0 key TTLs looks.
        ADOPTION_HORIZON = 30 * 24 * 60 * 60

        # How far before the start of the run before a later adoption looks:
        # room for a host whose clock is behind the scheduler's.
        ADOPTION_OVERLAP = 60 * 60

        # Records per pipelined TTL read.
        SCAN_BATCH = 500

        # @param dry_run [Boolean] list only (default). `false` removes.
        # @param limit [Integer] most due entries to settle in this run
        # @param now [Integer] epoch seconds the deadlines are compared with
        def initialize(dry_run: true, limit: DEFAULT_LIMIT, now: Familia.now.to_i)
          @dry_run = dry_run ? true : false
          @limit   = limit.to_i.positive? ? limit.to_i : DEFAULT_LIMIT
          @now     = now.to_i
        end

        # @return [Result]
        # @raise [AuthModeError] a live run while the process resolves simple
        #   auth mode by default; nothing was removed
        # @raise [Sequel::Error] the auth database did not answer; the run
        #   stops, because a verified account cannot be ruled out without it
        def call
          raise AuthModeError, AUTH_MODE_MESSAGE if !@dry_run && Onetime.auth_config.simple_by_default?

          adopted = @dry_run ? 0 : adopt_key_expirations
          results = Onetime::Customer.unverified_expirations_due(now: @now, limit: @limit).map do |objid|
            settle(objid)
          end
          result  = Result.new(dry_run: @dry_run, adopted: adopted, results: results)

          Auth::Logging.log_operation(
            :expire_unverified,
            dry_run: @dry_run,
            adopted: adopted,
            due: results.size,
            expired: result.count(:expired),
            deferred: result.count(:deferred),
          )

          result
        end

        private

        def settle(objid)
          customer = Onetime::Customer.load(objid)
          return drop(objid, nil, :gone) unless customer
          return drop(objid, customer, :verified) if customer.account_verified?

          if account_verified?(customer)
            # The accounts row is the sign-in. Its owner proved the address
            # and the customer record was not updated to match.
            # `bin/ots customers doctor` reports that state, except when an
            # SSO sign-in verified the row of an ordinary sign-up: the row
            # then has no proof of the mailbox to compare.
            Auth::Logging.log_auth_event(
              :unverified_expiry_kept_verified_account,
              level: :warn,
              external_id: customer.extid,
            )
            return drop(objid, customer, :account_verified)
          end

          # Read after both stores. An un-verify cancels the deadline before
          # it writes them, so with its result read above, the deadline is
          # gone here (review finding G27-V2-1).
          return entry(objid, customer, :cancelled) unless customer.unverified_expiration_at

          return entry(objid, customer, :due) if @dry_run

          expire(objid, customer)
        end

        def expire(objid, customer)
          result = Purge.new(
            customer: customer,
            self_service: true,
            reason: REASON,
            # A record with a deadline was created after sessions were
            # tracked, so it has no untracked session to look for.
            sweep_untracked_sessions: false,
            # See "Verification during a removal" in the class comment.
            proceed_if: ->(stage) { removable?(customer, stage) },
            keep_auth_status: Auth::AccountStatuses::VERIFIED,
          ).call

          if [:success, :not_found].include?(result.status) && !customer.exists?
            Onetime::Customer.cancel_unverified_expiration(objid)
            Auth::Logging.log_auth_event(:unverified_account_expired, level: :info, external_id: customer.extid)
            return entry(objid, customer, :expired)
          end

          kept = reason_to_keep(customer)
          return keep(objid, customer, kept, result) if kept

          defer(objid, customer, stage: result.stage, blockers: result.blockers)
        rescue Sequel::Error
          raise
        rescue StandardError => ex
          Auth::Logging.log_error(:unverified_expiry_failed, exception: ex, external_id: customer.extid)
          defer(objid, customer, stage: :error, blockers: [{ code: :exception, error_class: ex.class.name }])
        end

        # Purge's proceed_if: nothing is removed once there is a reason to
        # keep the account. The exception is the record of a full-mode account
        # whose accounts row is already gone. That row was deleted while it was
        # not Verified, so no sign-in is left, and the record follows it.
        def removable?(customer, stage)
          return true if auth_db && stage == :customer_deletion

          reason_to_keep(customer).nil?
        end

        # Read now: :verified when the customer record says so,
        # :account_verified when the accounts row does (full mode), :cancelled
        # when the deadline is gone, nil for none of these. The deadline is
        # read last, as in #settle.
        def reason_to_keep(customer)
          return :verified if customer.stored_verified?
          return :account_verified if account_verified?(customer)

          :cancelled unless customer.unverified_expiration_at
        end

        # The purge stopped because the account was verified, or its deadline
        # cancelled, after #settle looked. It stays, and its entry goes.
        def keep(objid, customer, reason, result)
          Auth::Logging.log_auth_event(
            :unverified_expiry_stopped,
            level: :warn,
            external_id: customer.extid,
            reason: reason,
            stage: result.stage,
            completed_actions: result.actions,
            completed_stages: result.completed_stages,
          )
          drop(objid, customer, reason)
        end

        # The next attempt waits RETRY_AFTER; the deadline is not moved (see
        # "What it does" in the class comment).
        def defer(objid, customer, stage:, blockers:)
          Onetime::Customer.defer_unverified_expiration(objid, @now + RETRY_AFTER)
          Auth::Logging.log_auth_event(
            :unverified_expiry_deferred,
            level: :warn,
            external_id: customer.extid,
            stage: stage,
            blockers: blockers,
            retry_after: RETRY_AFTER,
          )
          entry(objid, customer, :deferred).merge(stage: stage, blockers: blockers)
        end

        def drop(objid, customer, status)
          Onetime::Customer.cancel_unverified_expiration(objid) unless @dry_run
          entry(objid, customer, status)
        end

        def entry(objid, customer, status)
          { objid: objid, extid: customer&.extid, status: status }
        end

        # Full mode only: the accounts row for this customer is Verified.
        def account_verified?(customer)
          return false unless auth_db

          auth_db[:accounts]
            .where(external_id: customer.extid, status_id: Auth::AccountStatuses::VERIFIED)
            .any?
        end

        # nil in simple mode, where the customer record is the whole account.
        def auth_db
          return @auth_db if defined?(@auth_db)

          @auth_db = Onetime.auth_config.full_enabled? ? Auth::Database.connection : nil
        end

        # One pipelined TTL per SCAN_BATCH recently saved records; only the
        # ones that carry a key TTL are loaded. The start of the scan is
        # recorded once all of it is done, so a scan that stops part way is
        # repeated from the same point.
        #
        # @return [Integer] records adopted
        def adopt_key_expirations
          began_at = Familia.now.to_i
          recent   = Onetime::Customer.instances.rangebyscore(adoption_scan_from, '+inf')

          adopted = recent.each_slice(SCAN_BATCH).sum do |objids|
            ttls     = Onetime::Customer.dbclient.pipelined do |pipe|
              objids.each { |objid| pipe.ttl(Onetime::Customer.dbkey(objid)) }
            end
            expiring = objids.zip(ttls).select { |_objid, ttl| ttl.to_i.positive? }.map(&:first)

            Onetime::Customer.load_multi(expiring).compact.count do |customer|
              customer.adopt_key_expiration!(now: @now)
            end
          end

          Onetime::Customer.record_unverified_adoption_scan(began_at)
          adopted
        end

        # The lowest Customer.instances score the scan reads. See "Records
        # created by 0.27.0" in the class comment.
        def adoption_scan_from
          scanned_at = Onetime::Customer.unverified_adoption_scanned_at
          scanned_at ? scanned_at - ADOPTION_OVERLAP : @now - ADOPTION_HORIZON
        end
      end
    end
  end
end
