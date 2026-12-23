# lib/onetime/models/customer/features/unverified_expiration.rb
#
# frozen_string_literal: true

module Onetime::Customer::Features
  # UnverifiedExpiration - a new account that never verifies its address is
  # removed after a configured period instead of being kept forever.
  #
  # Spam complaints on the verification email (Lettermint case, Dec 2026)
  # come from people who never signed up: someone else typed their address.
  # Such an account is never verified, and nothing else removes it.
  #
  # How it works:
  #
  #   - At creation, an unverified customer gets a deadline
  #     (#expire_unless_verified!): an entry in the class-level sorted set
  #     Customer.unverified_expirations, objid scored by the epoch second
  #     it is due. Simple mode: CreateAccount. Full mode: the
  #     after_create_account hook, after the invite branch has had its
  #     chance to verify the record.
  #   - Any verification removes the deadline
  #     (#clear_unverified_expiration!), from SetCustomerVerification
  #     (Rodauth's after_verify_account, the redeemed link in simple mode,
  #     the colonel API, `bin/ots customers verify`) and from the invite
  #     signup that verifies in place.
  #   - Auth::Operations::Customers::ExpireUnverified, run by the scheduler
  #     (Onetime::Jobs::Scheduled::UnverifiedExpiryJob), removes each
  #     account whose deadline has passed through Customers::Purge. The
  #     purge deletes everything the account owns together: the customer
  #     record and its indexes, the default workspace and membership, and
  #     in full auth mode the SQL account row with its verification key.
  #   - A removal that does not complete is tried again later. The time of
  #     the next attempt is kept apart from the deadline, in
  #     Customer.unverified_expiration_retries, and the deadline stays where
  #     it was. In full auth mode the verify-account route refuses the
  #     emailed key from the deadline on (Auth::Config::Hooks::Account), so
  #     a deadline that moved ahead with each retry would make the key work
  #     again until the next attempt.
  #
  # The deadline is a registry entry and not a key TTL. A key TTL removes
  # the customer hash alone: the email index entry, the workspace and the
  # SQL row stay behind and name a record that no longer exists.
  #
  # An install without a scheduler process (`bin/ots scheduler`) runs
  # `bin/ots customers expire-unverified --confirm` from cron instead, which
  # is the same operation. With neither, an unverified account is kept.
  #
  # Only the creation paths above set a deadline. A customer that becomes
  # unverified later (an email change, an un-verify by an operator) keeps its
  # record: SetCustomerVerification, and ChangeEmail where it clears the
  # verification itself, cancel a deadline that is still there when they
  # un-verify an account.
  #
  # Release 0.27.0 used a key TTL. A record created by it still carries
  # one; #adopt_key_expiration! replaces it with a deadline, and
  # #clear_unverified_expiration! removes it on verification.
  #
  # The period comes from site.authentication.unverified_signups.account_ttl
  # (AUTH_UNVERIFIED_ACCOUNT_TTL), seven days by default. 0 turns expiry off.
  # A value that is not a non-negative integer falls back to the default.
  module UnverifiedExpiration
    # Default: seven days.
    DEFAULT_TTL = 7 * 24 * 60 * 60

    CONFIG_PATH = %w[site authentication unverified_signups account_ttl].freeze

    # Attempts of #destroy_unless_verified! when the record changes between
    # its read and its deletion.
    DESTROY_ATTEMPTS = 5

    def self.included(base)
      OT.ld "[features] #{base}: #{name}"

      # objid => epoch second the unverified account is due for removal.
      # Read and written with plain commands (see ClassMethods), so a member
      # is always the bare objid.
      base.class_sorted_set :unverified_expirations

      # objid => epoch second of the next removal attempt, for an account
      # past its deadline whose removal did not complete. Plain commands
      # again. An entry here never outlives the one above: every method that
      # removes or replaces a deadline removes it.
      base.class_sorted_set :unverified_expiration_retries

      # The epoch second the last completed scan for 0.27.0 key TTLs began
      # (ExpireUnverified). Plain commands again: the value is the bare
      # number.
      base.class_string :unverified_adoption_scan

      base.extend ClassMethods
      base.include InstanceMethods
    end

    module ClassMethods
      # The configured period in seconds for an unverified customer; 0 means
      # no expiry.
      #
      # @return [Integer]
      def unverified_account_ttl
        value = Integer(OT.conf&.get(CONFIG_PATH, nil), exception: false)
        value.nil? || value.negative? ? DEFAULT_TTL : value
      end

      # The objids to remove now, earliest deadline first: the deadline has
      # passed, and no later attempt is being waited for
      # (#defer_unverified_expiration).
      #
      # Read in pages of +limit+, so entries that are waiting do not use up
      # the limit and hold back the ones behind them.
      #
      # @param now [Integer] epoch seconds
      # @param limit [Integer] most entries to return
      # @return [Array<String>]
      def unverified_expirations_due(now: Familia.now.to_i, limit: 100)
        now    = now.to_i
        limit  = limit.to_i
        due    = []
        offset = 0

        while due.size < limit
          page = dbclient.zrangebyscore(unverified_expirations.dbkey, '-inf', now, limit: [offset, limit])
          break if page.empty?

          retry_ats = dbclient.pipelined do |pipe|
            page.each { |objid| pipe.zscore(unverified_expiration_retries.dbkey, objid) }
          end
          page.zip(retry_ats) { |objid, retry_at| due << objid unless retry_at.to_f > now }

          break if page.size < limit

          offset += page.size
        end

        due.first(limit)
      end

      # Set the deadline for +objid+, replacing any earlier one. A replaced
      # deadline starts over: a wait for a next removal attempt goes with
      # the old one.
      #
      # @param objid [String]
      # @param due_at [Integer] epoch seconds
      # @param only_if_missing [Boolean] leave an existing deadline as it is
      def schedule_unverified_expiration(objid, due_at, only_if_missing: false)
        dbclient.zadd(unverified_expirations.dbkey, due_at.to_i, objid.to_s, nx: only_if_missing)
        dbclient.zrem(unverified_expiration_retries.dbkey, objid.to_s) unless only_if_missing
      end

      # Wait until +retry_at+ before the next attempt to remove +objid+. The
      # deadline is left as it is.
      #
      # The deadline is read after the write and the write taken back when
      # there is none, so a deadline cancelled at the same moment (the owner
      # verified) leaves no entry behind in either order.
      #
      # @param objid [String]
      # @param retry_at [Integer] epoch seconds
      # @return [Boolean] false when +objid+ has no deadline; nothing is kept
      def defer_unverified_expiration(objid, retry_at)
        dbclient.zadd(unverified_expiration_retries.dbkey, retry_at.to_i, objid.to_s)
        return true if dbclient.zscore(unverified_expirations.dbkey, objid.to_s)

        dbclient.zrem(unverified_expiration_retries.dbkey, objid.to_s)
        false
      end

      # @return [Integer, nil] epoch second of the next removal attempt for
      #   +objid+; nil when none is being waited for
      def unverified_expiration_retry_at(objid)
        dbclient.zscore(unverified_expiration_retries.dbkey, objid.to_s)&.to_i
      end

      # Remove the deadline of +objid+, and with it any wait for a next
      # removal attempt. The deadline goes first (see
      # #defer_unverified_expiration).
      #
      # @return [Boolean] true when +objid+ had a deadline
      def cancel_unverified_expiration(objid)
        cancelled = dbclient.zrem(unverified_expirations.dbkey, objid.to_s) ? true : false
        dbclient.zrem(unverified_expiration_retries.dbkey, objid.to_s)
        cancelled
      end

      # @return [Integer, nil] epoch second the last completed scan for
      #   0.27.0 key TTLs began; nil before the first
      def unverified_adoption_scanned_at
        Integer(dbclient.get(unverified_adoption_scan.dbkey), exception: false)
      end

      # @param began_at [Integer] epoch second the completed scan began
      def record_unverified_adoption_scan(began_at)
        dbclient.set(unverified_adoption_scan.dbkey, began_at.to_i)
      end
    end

    module InstanceMethods
      # Give this customer the unverified deadline, unless it is verified or
      # expiry is turned off.
      #
      # @param ttl [Integer] seconds from +now+; defaults to the configured value
      # @param now [Integer] epoch seconds
      # @return [Boolean] true when a deadline was set
      def expire_unless_verified!(ttl = self.class.unverified_account_ttl, now: Familia.now.to_i)
        return false if account_verified?
        return false unless ttl.to_i.positive?

        self.class.schedule_unverified_expiration(objid, now.to_i + ttl.to_i)
        true
      end

      # @return [Integer, nil] epoch second this customer is due for removal;
      #   nil when it has no deadline. A removal that was put off does not
      #   change it.
      def unverified_expiration_at
        self.class.dbclient.zscore(self.class.unverified_expirations.dbkey, objid)&.to_i
      end

      # Remove the unverified deadline from this customer, and the key TTL a
      # record created by 0.27.0 carries. Safe to call on a record that has
      # neither.
      #
      # @return [Boolean] true when a deadline or a key TTL was removed
      def clear_unverified_expiration!
        cancelled = self.class.cancel_unverified_expiration(objid)
        persisted = remove_key_expiration!
        cancelled || persisted
      end

      # Replace the key TTL a record created by 0.27.0 carries with a
      # deadline for the same moment, so the account is removed whole
      # instead of losing its customer hash alone. A verified record only
      # loses the TTL: it was left on by a verification path that did not
      # clear it, and the record must not expire.
      #
      # The deadline is written before the TTL is removed, so a stop between
      # the two leaves the record with both and the next call finishes it.
      #
      # The record of an account its owner deleted (#destroy_requested!,
      # role user_deleted_self) is left as it is. It is unverified and
      # carries a key TTL too, the 365 days that end its retention period,
      # and it is not a sign-up waiting for verification.
      #
      # @param now [Integer] epoch seconds
      # @return [Boolean] true when the record had a key TTL from 0.27.0
      def adopt_key_expiration!(now: Familia.now.to_i)
        return false if user_deleted_self?

        remaining = dbclient.ttl(dbkey).to_i
        return false unless remaining.positive?

        unless account_verified?
          self.class.schedule_unverified_expiration(objid, now.to_i + remaining, only_if_missing: true)
        end
        remove_key_expiration!
      end

      # Destroy this customer unless the stored record is verified, as one
      # atomic step (review finding G04-V1-4). In simple auth mode the record
      # is the whole account, so a verification that arrived between a check
      # and a separate #destroy! was deleted with it.
      #
      # The flag is read after WATCH on the record, and all of #destroy! runs
      # in one MULTI: the extid, objid and role index entries as well, which
      # it otherwise removes before its own transaction opens. When the record
      # changes after the read, Redis discards the EXEC and nothing is
      # removed; the flag is then read again.
      #
      # @return [Boolean] false when the stored record is verified, or kept
      #   changing for DESTROY_ATTEMPTS attempts; nothing was removed
      def destroy_unless_verified!
        Onetime.with_pinned_dbclient do
          DESTROY_ATTEMPTS.times do
            dbclient.watch(dbkey)
            begin
              return false if stored_verified?

              @index_scopes_before_destroy = read_instance_index_scopes
              return true if transaction { destroy! }.successful?
            ensure
              @index_scopes_before_destroy = nil
              # No-op after EXEC; otherwise clears a WATCH that would follow
              # the connection back into the pool.
              dbclient.unwatch
            end
          end
        end
        false
      end

      # Familia's #destroy! reads this before its own MULTI. Inside the one
      # #destroy_unless_verified! opens, a read only returns a future, so it
      # gets what was read before.
      def read_instance_index_scopes
        @index_scopes_before_destroy || super
      end

      private

      # Remove the key TTL from the customer hash and from the related keys
      # that inherited it. Related keys with their own default_expiration
      # (reset_secret, pending_email_change and the other 24-hour pointers)
      # keep their TTL, which Familia's persist! would clear.
      #
      # @return [Boolean] true when the customer hash had a TTL
      def remove_key_expiration!
        if self.class.relations?
          self.class.related_fields_snapshot.each do |name, definition|
            next if definition.opts[:no_expiration]
            next if definition.opts[:default_expiration]

            send(name).persist
          end
        end

        dbclient.persist(dbkey) ? true : false
      end
    end

    Familia::Base.add_feature self, :unverified_expiration
  end
end
