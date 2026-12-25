# apps/web/auth/operations/customers/unproven_passwords.rb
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
      # List the open accounts whose password may have been chosen by someone
      # who never proved the address. Reads only: it changes no account, no
      # password and no customer record.
      #
      # ## The problem
      #
      # Release 0.27.0 and earlier stored the password at sign-up and kept it
      # when something other than the emailed link opened the account. Whoever
      # signed up with another person's address could then still sign in after
      # the owner had started to use the account. Since 0.27.1 an SSO sign-in
      # that opens the account removes it, and so does an operator who opens a
      # pending sign-up of full auth mode (DiscardUnprovenPassword). A sign-up
      # from simple auth mode keeps its password when an operator verifies it.
      # The API no longer returns invitation tokens. An account that was open
      # already keeps the password it has, and ClearPendingPasswords leaves it
      # alone too.
      #
      # ## Which accounts
      #
      # Those that are Verified, have a password, and show at least one of
      # these (:reasons):
      #
      #   :sso         an SSO identity
      #   :former_sso  no SSO identity, but the customer record says that SSO
      #                verified the account
      #   :invite      a sign-up with an invitation, which is open at once.
      #                0.27.0 also returned the token to whoever sent it
      #   :autoverify  a sign-up in simple auth mode that asked for no
      #                verification, as the customer record says
      #   :operator    a verification key. Only a sign-up makes one, and every
      #                opening except that by an operator deletes it
      #   :other       none of these, but the audit log has the sign-up and not
      #                the emailed link. An install that asks for no
      #                verification opens accounts so, and an SSO identity can
      #                be gone again. The log is trimmed from its old end, so it
      #                does not lose the link and keep the sign-up
      #
      # The other values of verified_by are no reason. "cli_provision" and
      # "colonel_admin" can be on an account whose password an operator chose
      # with `customers create`. The password of a "stripe_payment" sign-up was
      # a random one from the server. "legacy" says that it is not known how the
      # account was verified.
      #
      # Left out, and counted (:left_out), are those whose audit log has one of
      # these:
      #
      #   :password_reset  the password was replaced through the emailed reset
      #   :emailed_link    the emailed link opened the account, and not one of
      #                    the ways above
      #
      # Only a row that is there counts. The log can have been trimmed, and it
      # has nothing from simple auth mode, so an account without rows stays on
      # the list. "Password changed" is no proof: it asks for the current
      # password, which the person who signed up knows. It is reported as
      # :password_changed_at. A verified_by of "email" is no proof either: it
      # can replace another value, and the password stays.
      #
      # ## Counted, not listed
      #
      # Two groups are not on the list and have no proof. Each account is in one
      # at most:
      #
      #   :without_customer  no customer record, so what the record says
      #                      (:invite, :autoverify, :former_sso, a password
      #                      from simple auth mode) cannot be checked. A run
      #                      against the wrong Redis database must not look
      #                      like a clean one
      #   :without_evidence  a password and a customer record, but no sign-up,
      #                      emailed link or reset in the log. Accounts from
      #                      simple auth mode are normally so, and `customers
      #                      create` makes them so. A sign-up from simple auth
      #                      mode that an operator verified looks the same
      #
      # So a verified account with a password that is in no list and no count
      # has proof in the log, and none of the reasons.
      #
      # ## What it cannot tell
      #
      # Who chose the password. An owner who signed up with one and used SSO
      # later looks the same as a stranger, so the result is a list to review.
      #
      # It does not find the owner who followed the emailed link of a sign-up
      # that was not theirs. Release 0.27.0 kept the password then too, and
      # nothing sets such an account apart from any other.
      #
      # A reason can be gone. verified_by has the last value only, so an operator
      # who verifies an :autoverify account replaces it. Without a row in the log
      # such an account is counted (:without_evidence) and not listed.
      class UnprovenPasswords
        BATCH = 500

        # Messages of the audit log (config/features/audit_logging.rb).
        SIGN_UP         = 'Account created'
        EMAILED_LINK    = 'Account verified'
        PASSWORD_RESET  = 'Password reset completed'
        PASSWORD_CHANGE = 'Password changed'

        # @!attribute accounts [r]
        #   @return [Array<Hash>] by account id: {account_id:, extid:, email:
        #     (obscured), created_at:, reasons:, providers:, verified_by:,
        #     password_in:, password_stored_at:, password_changed_at:,
        #     sign_up_logged:}.
        #     password_in is :auth_database, or :customer_record for one from
        #     simple auth mode that the next sign-in moves. password_stored_at
        #     is when the account first had a password in the auth database; a
        #     later password keeps that date. sign_up_logged is whether the
        #     audit log reaches back to the sign-up: when false, a reset or a
        #     change can be missing from it.
        # @!attribute left_out [r]
        #   @return [Hash{Symbol => Integer}] :password_reset, :emailed_link
        # @!attribute without_customer [r]
        #   @return [Integer] not listed, without proof, and without a record
        # @!attribute without_evidence [r]
        #   @return [Integer] with a password and a record, but without a reason
        #     and without proof
        Result = Data.define(:accounts, :left_out, :without_customer, :without_evidence)

        # @param db [Sequel::Database, nil] defaults to Auth::Database.connection
        def initialize(db: nil)
          @db = db || Auth::Database.connection
          raise Onetime::Problem, 'Auth database unavailable (simple auth mode?)' unless @db
        end

        # @return [Result]
        # @raise [Sequel::Error, Redis::BaseError] a store did not answer
        def call
          accounts         = []
          left_out         = { password_reset: 0, emailed_link: 0 }
          without_customer = 0
          without_evidence = 0

          verified_accounts.each_slice(BATCH) do |rows|
            each_account(rows) do |entry, proof, customer|
              listed = entry[:reasons].any? && entry[:password_in]

              if listed && proof
                left_out[proof] += 1
              elsif listed
                accounts << entry
              elsif proof.nil? && customer.nil?
                without_customer += 1
              elsif proof.nil? && entry[:password_in]
                without_evidence += 1
              end
            end
          end

          Auth::Logging.log_operation(
            :unproven_passwords,
            found: accounts.size,
            **left_out,
            without_customer: without_customer,
            without_evidence: without_evidence,
          )
          Result.new(
            accounts: accounts,
            left_out: left_out,
            without_customer: without_customer,
            without_evidence: without_evidence,
          )
        end

        private

        def verified_accounts
          @db[:accounts]
            .where(status_id: AccountStatuses::VERIFIED)
            .order(:id)
            .select(:id, :email, :external_id, :created_at)
            .all
        end

        # Reads what a batch needs in one query per table, and yields for each
        # account its entry, the proof in the log and its customer record.
        def each_account(rows)
          ids       = rows.map { |row| row[:id] }
          stored    = @db[:account_password_hashes].where(id: ids).select_hash(:id, :created_at)
          keys      = @db[:account_verification_keys].where(id: ids).select_map(:id)
          providers = @db[:account_identities].where(account_id: ids).order(:id).select_hash_groups(:account_id, :provider)
          events    = audit_events(ids)
          customers = customers_of(rows)

          rows.each do |row|
            id                 = row[:id]
            linked, by_address = customers[id]
            seen               = events.fetch(id, {})
            proof              = proof_in(seen)
            tag                = linked&.verified_by.to_s
            reasons            = []
            reasons << :sso if providers.key?(id)
            reasons << :former_sso if tag == 'sso' && !providers.key?(id)
            reasons << :invite if invited?(linked)
            reasons << :autoverify if tag == 'autoverify'
            reasons << :operator if keys.include?(id)
            reasons << :other if reasons.empty? && seen.key?(SIGN_UP) && !seen.key?(EMAILED_LINK)

            entry = {
              account_id: id,
              extid: row[:external_id],
              email: OT::Utils.obscure_email(row[:email]),
              created_at: time(row[:created_at]),
              reasons: reasons,
              providers: providers.fetch(id, []).uniq,
              verified_by: (tag unless tag.empty?),
              password_in: password_store(stored.key?(id), by_address),
              password_stored_at: time(stored[id]),
              password_changed_at: time(seen[PASSWORD_CHANGE]),
              sign_up_logged: seen.key?(SIGN_UP),
            }
            yield entry, proof, linked
          end
        end

        # The login route accepts the passphrase of the customer it finds by
        # address when the accounts row has no hash (MigratePasswordFromRedis).
        def password_store(hashed, by_address)
          return :auth_database if hashed

          :customer_record if by_address&.has_passphrase?
        end

        # verified_by is replaced by a later proof of the mailbox, which leaves
        # the password as it is; the origin of the record stays.
        def invited?(customer)
          return false unless customer

          customer.provisioning_origin.to_s == 'invite' || customer.verified_by.to_s == 'invite_token'
        end

        def proof_in(events)
          return :password_reset if events.key?(PASSWORD_RESET)

          :emailed_link if events.key?(EMAILED_LINK)
        end

        # @return [Hash{Integer => Hash{String => Time}}] the last time of each
        #   message, by account
        def audit_events(ids)
          @db[:account_authentication_audit_logs]
            .where(account_id: ids, message: [SIGN_UP, EMAILED_LINK, PASSWORD_RESET, PASSWORD_CHANGE])
            .order(:at)
            .select_map([:account_id, :message, :at])
            .each_with_object({}) { |(id, message, at), events| (events[id] ||= {})[message] = at }
        end

        # The customer record an account is linked to, and the one that has its
        # address. They are the same record unless something went wrong.
        #
        # @return [Hash{Integer => Array(Onetime::Customer, Onetime::Customer)}]
        def customers_of(rows)
          by_extid = identifiers(Onetime::Customer.extid_lookup, rows.map { |row| row[:external_id] })
          by_email = identifiers(Onetime::Customer.email_index, rows.map { |row| row[:email] })
          objids   = (by_extid.values + by_email.values).uniq
          records  = objids.zip(Onetime::Customer.load_multi(objids)).to_h

          rows.to_h do |row|
            by_address = records[by_email[row[:email]]]
            [row[:id], [records[by_extid[row[:external_id]]] || by_address, by_address]]
          end
        end

        # One read of an index for a batch, in place of a find_by_* per account.
        # Not HashKey#values_at: it drops the missing entries, and the others
        # would then belong to the wrong account.
        def identifiers(index, values)
          values = values.compact
          return {} if values.empty?

          values.zip(index.dbclient.hmget(index.dbkey, *values)).to_h.compact
            .transform_values { |raw| index.deserialize_value(raw).to_s }
        end

        def time(value)
          Auth::DatabaseConnection.timestamp(@db, value)&.utc
        end
      end
    end
  end
end
