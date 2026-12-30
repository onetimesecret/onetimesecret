# apps/web/auth/operations/customers/align_account_email.rb
#
# frozen_string_literal: true

# Loaded from the CLI (outside the auth app's autoloader), so every
# dependency is required explicitly.
require 'onetime/models/colonel_audit_event'
require 'auth/account_statuses'
require 'auth/account_email_verification'

module Auth
  module Operations
    module Customers
      # Gives an accounts row the address of the customer it names.
      #
      # ## The problem
      #
      # An address that is changed while the install runs in simple auth mode is
      # changed on the customer record alone. The accounts row keeps the address
      # from before. In full mode the row is what a sign-in and a password reset
      # look up, so whoever has the old mailbox could still reset the password
      # and get the customer.
      #
      # ## Which address wins
      #
      # The customer's, as in the doctor's :auth_email_drift repair: every
      # index and everything a person sees is keyed on the customer record.
      #
      # ## What else changes with it
      #
      #   - The verification columns of migration 015 describe the old address,
      #     so they are cleared, as every other move does (ADR-051).
      #   - A Verified row becomes Unverified when the customer is not verified:
      #     nobody has proven the new address. A row is never opened here. An
      #     operator verifies it (`customers verify`), since the row of an
      #     account that was verified before has no key for a resend.
      #   - Emailed links that are still pending went to the old mailbox. Those
      #     for a password reset, a sign-in and an address change are deleted.
      #     The keys for verification and for an unlock are replaced, because
      #     the row that has the key means something of its own: a sign-up that
      #     is not finished, and a lockout. A resend for such a row mails a new
      #     link to the new address.
      #
      # Passwords, passkeys, SSO identities and sessions stay.
      #
      # ## What is left alone
      #
      #   :in_step          the same mailbox. A difference in case belongs to
      #                     `customers normalize-emails`
      #   :address_taken    another open row has the customer's address
      #   :address_refused  the database refused the address: another row got it
      #                     at the same moment, or it has a form that the table
      #                     does not accept
      #   :changed_recently the row was written in the last few minutes.
      #                     ChangeEmail writes the row first and the customer
      #                     second, so in between the row is the newer of the
      #                     two, and a customer read before it is out of date
      #
      # The caller runs this inside a transaction and records the audit event
      # (.record_audit) once that is committed.
      class AlignAccountEmail
        AUDIT_VERB = 'customer.align_auth_email'

        # Seconds after a write to the row in which it is left alone. An email
        # change writes both stores within moments.
        SETTLE_PERIOD = 300

        # Emailed links to the old address that nothing else depends on.
        DELETED_KEY_TABLES = [
          :account_password_reset_keys,
          :account_email_auth_keys,
          :account_login_change_keys,
        ].freeze

        # Emailed links whose row has a meaning without the link.
        REPLACED_KEY_TABLES = [
          :account_verification_keys,
          :account_lockouts,
        ].freeze

        # @!attribute status [r]
        #   @return [Symbol] :aligned, :planned (dry run), or one of those the
        #     class docs list under "What is left alone"
        # @!attribute from [r]
        #   @return [String] the address the row had, obscured
        # @!attribute holder_id [r]
        #   @return [Integer, nil] for :address_taken, the row that has it
        # @!attribute unproven [r]
        #   @return [Boolean] whether the customer is not verified, which leaves
        #     an aligned row Unverified
        Result = Data.define(:status, :account_id, :extid, :from, :to, :holder_id, :unproven)

        # @param db [Sequel::Database] the auth database
        # @param customer [Onetime::Customer] the customer the row names
        # @param account [Hash] :id and :email of that row, as read
        # @param dry_run [Boolean] report only (default)
        def initialize(db:, customer:, account:, dry_run: true)
          @db       = db
          @customer = customer
          @account  = account
          @dry_run  = dry_run
        end

        # @return [Result]
        def call
          return result(:in_step) if OT::Utils.same_mailbox?(@account[:email], @customer.email)

          holder = holder_id
          return result(:address_taken, holder) if holder
          return result(:changed_recently) if settled_row.empty?
          return result(:planned) if @dry_run

          # A savepoint: a refused address must not end the caller's transaction.
          @db.transaction(savepoint: true) do
            # The row as read, and still settled: no write since then is undone.
            next result(:changed_recently) if settled_row.update(new_values).zero?

            retire_mailed_keys
            result(:aligned)
          end
        rescue Sequel::ConstraintViolation
          result(:address_refused)
        end

        # @param result [Result] an :aligned one
        # @param actor [String] the acting operator's PUBLIC identity
        def self.record_audit(result, actor:)
          Onetime::ColonelAuditEvent.record(
            actor: actor,
            verb: AUDIT_VERB,
            target: result.extid,
            result: :success,
            detail: { account_id: result.account_id, from: result.from, to: result.to },
          )
        end

        private

        def holder_id
          @db[:accounts]
            .where(email: @customer.email, status_id: AccountStatuses::LIVE)
            .exclude(id: @account[:id])
            .get(:id)
        end

        # Compared with the database's clock, as the trigger that sets
        # updated_at reads it.
        def settled_row
          @db[:accounts]
            .where(
              id: @account[:id],
              external_id: @customer.extid,
              email: @account[:email],
              status_id: AccountStatuses::LIVE,
            )
            .where(Sequel[:updated_at] <= settled_before)
        end

        # The trigger writes UTC on SQLite, where Sequel's CURRENT_TIMESTAMP is
        # the local time of the host. On PostgreSQL both use the zone of the
        # session.
        def settled_before
          return Sequel.function(:datetime, 'now', "-#{SETTLE_PERIOD} seconds") if @db.database_type == :sqlite

          @db.extension :date_arithmetic
          Sequel.date_sub(Sequel::CURRENT_TIMESTAMP, seconds: SETTLE_PERIOD)
        end

        def new_values
          values             = { email: @customer.email, updated_at: Sequel::CURRENT_TIMESTAMP }
          values[:status_id] = AccountStatuses::UNVERIFIED unless @customer.account_verified?
          values.merge!(AccountEmailVerification::CLEARED) if AccountEmailVerification.columns?(@db)
          values
        end

        def retire_mailed_keys
          DELETED_KEY_TABLES.each { |table| @db[table].where(id: @account[:id]).delete }
          REPLACED_KEY_TABLES.each do |table|
            # The form of Rodauth's random_key.
            @db[table].where(id: @account[:id]).update(key: SecureRandom.urlsafe_base64(32))
          end
        end

        def result(status, holder = nil)
          Result.new(
            status: status,
            account_id: @account[:id],
            extid: @customer.extid,
            from: OT::Utils.obscure_email(@account[:email].to_s),
            to: OT::Utils.obscure_email(@customer.email.to_s),
            holder_id: holder,
            unproven: !@customer.account_verified?,
          )
        end
      end
    end
  end
end
