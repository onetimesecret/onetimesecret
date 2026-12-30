# apps/web/auth/operations/remove_unproven_access.rb
#
# frozen_string_literal: true

require 'onetime/jobs/publisher'
require 'auth/lib/logging'
require 'auth/operations/discard_unproven_credentials'
require 'auth/operations/remove_authentication_data'
require 'auth/unproven_address'

module Auth
  module Operations
    # Removes every sign-in method an account had before the owner of its
    # address first used a link that was mailed there, and tells the owner.
    #
    # Only for an account that an SSO sign-in opened while the provider withheld
    # the verification of the address (Customer#verification_hold). Such an
    # account is open before anything is proven, so whoever opened it could add
    # an SSO identity, a passkey, a second factor or an API key. Nothing on the
    # account says whether that was the owner of the mailbox. So all of it goes,
    # also when it was the owner, who can set it up again.
    #
    # Called by each link that is mailed to an open account and gives access:
    #   - the password reset (after_reset_password, config/hooks/account.rb)
    #   - the emailed sign-in link (before_login, config/hooks/login.rb)
    #   - the emailed SSO link (ConfirmSsoLink)
    # The link that verifies a sign-up is not one of them: an account with a
    # hold has no such link. The link that unlocks an account signs nobody in
    # and sets nothing.
    #
    # It does not verify the account. The hold stays, and with it all that
    # depends on it (Hooks::OmniAuth.unproven_address_hold): that takes an
    # operator. What is recorded is only that this was done for the address
    # (Customer#unproven_access_removed_for?), so that the next link leaves
    # alone what the owner has set up since. It is written after the commit. If
    # that write fails, the next link removes the sign-in methods again.
    #
    # A request that was already under way can have read a credential, or a
    # session, that is gone by the time it writes. Each write that would give
    # access asks refuse_overtaken! first: a sign-in (before_login), a second
    # factor, a new identity, passkey, authenticator or password, and an OAuth
    # grant. An API key is checked by what makes it (AccountAPI
    # GenerateAPIToken).
    #
    # Everything up to the commit raises on failure and rolls back, and the
    # caller gives no access then. The Redis writes do not roll back, which
    # leaves an account without its API key.
    class RemoveUnprovenAccess
      # What goes, besides the password, the API key, a waiting email change and
      # the sessions (DiscardUnprovenCredentials). The key is the word for it in
      # the log and in the notice (email.sign_in_methods_removed.*).
      #
      # OAuth clients that the account registered stay: they give no access to
      # the account without a grant.
      TABLES = {
        sso: [:account_identities],
        passkeys: [:account_webauthn_keys, :account_webauthn_user_ids],
        two_factor: [:account_otp_keys, :account_otp_unlocks, :account_recovery_codes, :account_sms_codes],
        connected_apps: [:oauth_grants, :account_jwt_refresh_keys],
      }.freeze

      REQUEST_START = 'onetime.auth.request_started_at'

      # Customer#unproven_access_removal while a removal is under way. It expires
      # with the key when the process dies in between; until then the sign-ins
      # of this account that no mailed link makes are refused.
      REMOVING = 'removing'

      def self.call(**) = new(**).call

      # @param env [Hash] the Rack env, at the start of the request
      def self.note_request_start!(env)
        env[REQUEST_START] = Familia.now.to_i
      end

      # Refuse a request that began before a removal had ended. What such a
      # request read, a credential or a session, may be gone.
      #
      # Customer#unproven_access_removal reads REMOVING from before the first
      # delete until after the commit, and then has the time of that. So there is
      # no moment at which a request can still read what is being deleted and is
      # not refused later. Whole seconds: one that begins in the same second is
      # refused as well.
      #
      # Call it inside the transaction that writes. The update locks the row
      # until the commit, on SQLite too: either #call sees what is written after
      # this and removes it, or this sees its mark.
      #
      # @raise [Onetime::TemporarilyUnavailable] and the transaction rolls back
      def self.refuse_overtaken!(db:, account_id:, env:)
        started = env[REQUEST_START]
        account = db[:accounts].where(id: account_id).first
        return unless started && account

        customer = Auth::UnprovenAddress.customer_of(account)
        return if customer.nil? || Auth::UnprovenAddress.hold(account, customer).nil?

        db[:accounts].where(id: account_id).update(status_id: Sequel[:status_id])
        mark = customer.unproven_access_removal.value.to_s
        return if mark.empty? || (mark != REMOVING && mark.to_i < started)

        Auth::Logging.log_auth_event(:unproven_access_overtaken, level: :warn, account_id: account_id)
        raise Onetime::TemporarilyUnavailable.new('Please try again shortly.', reason: :concurrent_write)
      end

      # @param db [Sequel::Database] the auth database
      # @param account_id [Integer]
      # @param link [String] the link that was used, for the log
      # @param except_session_id [String, nil] the session that is signing in
      # @param keep_password [Boolean] true when the owner has just chosen it
      def initialize(db:, account_id:, link:, except_session_id: nil, keep_password: false)
        @db                = db
        @account_id        = account_id
        @link              = link
        @except_session_id = except_session_id
        @keep_password     = keep_password
      end

      # @return [Boolean] whether the account was one of these
      def call
        @db.transaction do
          # Locked, so that of two links used at once the second one waits.
          account = @db[:accounts].where(id: @account_id).for_update.first
          next false unless account

          customer = Auth::UnprovenAddress.customer_of(account)
          hold     = Auth::UnprovenAddress.hold(account, customer)
          next false if hold.nil? || customer&.unproven_access_removed_for?(account[:email])

          mark_as_removing(customer)
          removed = remove(account, customer)
          Auth::Logging.log_auth_event(
            :unproven_access_removed,
            level: :warn,
            log_metric: true,
            account_id: @account_id,
            external_id: account[:external_id],
            recorded_hold: hold,
            link: @link,
            removed: removed,
          )
          @db.after_commit { after_commit(account, customer, removed) }
          true
        end
      end

      private

      def mark_as_removing(customer)
        return unless customer

        customer.unproven_access_removal.value = REMOVING
        customer.unproven_access_removal.update_expiration
        @db.after_rollback { customer.unproven_access_removal.delete! }
      end

      # @return [Array<Symbol>] what there was
      def remove(account, customer)
        removed = credentials(account, customer)

        present = RemoveAuthenticationData.existing_dependent_tables(@db)
        TABLES.each do |name, tables|
          rows = (tables & present).sum do |table|
            @db[table].where(RemoveAuthenticationData.fk_column_for(table) => @account_id).delete
          end
          removed << name if rows.positive?
        end

        DiscardUnprovenCredentials.call(
          db: @db,
          account: account,
          customer: customer,
          except_session_id: @except_session_id,
          keep_password: @keep_password,
        )
        removed
      end

      # Read before they are removed. A password the owner has just chosen is
      # not one of them.
      def credentials(account, customer)
        password = !@keep_password &&
                   (@db[:account_password_hashes].where(id: account[:id]).any? || customer&.has_passphrase?)
        [
          (:password if password),
          (:api_key unless customer&.apitoken.to_s.empty?),
        ].compact
      end

      # The account has changed by now, so no failure may reach the caller.
      def after_commit(account, customer, removed)
        Onetime::ErrorHandler.safe_execute('unproven_access_removal_ended', account_id: @account_id) do
          customer&.unproven_access_removal&.value = Familia.now.to_i
        end
        Onetime::ErrorHandler.safe_execute('record_unproven_access_removed', account_id: @account_id) do
          customer&.record_unproven_access_removed!(account[:email])
        end
        return if removed.empty?

        Onetime::ErrorHandler.safe_execute('sign_in_methods_removed_email', account_id: @account_id) do
          # Customers default locale to "", which `||` would let pass.
          locale = customer&.locale
          locale = OT.default_locale if locale.to_s.strip.empty?
          Onetime::Jobs::Publisher.enqueue_email(
            :sign_in_methods_removed,
            {
              email_address: account[:email],
              removed: removed.map(&:to_s),
              removed_at: Time.now.utc.iso8601,
              locale: locale,
            },
            fallback: :async_thread,
          )
        end
      end
    end
  end
end
