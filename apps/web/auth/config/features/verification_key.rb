# apps/web/auth/config/features/verification_key.rb
#
# frozen_string_literal: true

module Auth::Config::Features
  # The deadline of the emailed verification key, and a new key on resend
  # (review finding G06-V1-1).
  #
  # Rodauth's verify_account key has no deadline, and its resend mails the
  # same key again, so the first link worked for as long as the account was
  # unverified. The account's unverified deadline ended it for a new sign-up
  # (Onetime::Customer::Features::UnverifiedExpiration), but not for an account
  # that has no such deadline: expiry turned off, one an operator created or
  # un-verified later.
  #
  # The deadline is requested_at plus .lifetime. The database compares it with
  # its own clock, so neither the time zone of the connection nor Ruby's clock
  # matters. Where the account has an unverified deadline too, the earlier of
  # the two ends the key (Auth::Config::Hooks::Account asks for both), so a
  # resend never makes an account last longer.
  #
  # Included in the Rodauth auth class by Features::AccountManagement, after
  # verify_account is enabled, so `super` below is Rodauth's own method.
  module VerificationKey
    # Seconds a key works after it was issued: the period an unverified account
    # is kept (AUTH_UNVERIFIED_ACCOUNT_TTL), or that setting's default when it
    # is 0 and accounts are kept without end.
    #
    # @return [Integer]
    def self.lifetime
      ttl = Onetime::Customer.unverified_account_ttl
      ttl.positive? ? ttl : Onetime::Customer::Features::UnverifiedExpiration::DEFAULT_TTL
    end

    # Whether the key of an account is past its deadline. False when the
    # account has no key. Takes the id: the verify-account route asks before it
    # has set `account`.
    def verify_account_key_expired?(id)
      issued_before = Sequel.date_sub(
        Sequel::CURRENT_TIMESTAMP, seconds: Auth::Config::Features::VerificationKey.lifetime
      )
      !verify_account_ds(id).where(Sequel[:requested_at] <= issued_before).empty?
    end

    # Resend: mails a new key instead of the stored one. The new key is made
    # when the email is (deliver_verification_email) and stored once the email
    # is handed over, so a resend that sends nothing, or whose email cannot be
    # handed over, leaves the link of the last email working.
    #
    # No transaction is open while the email goes out, and no connection is in
    # use: without a job queue that is a conversation with a mail server
    # (Auth::Config::Email::Delivery).
    #
    # Nothing is sent for an account past its unverified deadline: the key
    # would be refused. The route answers as after a send, and the internal
    # request (POST /api/account/resend-verification-email) raises as it does
    # for any resend that sends nothing.
    def verify_account_email_resend
      if Auth::Config::Hooks::Account.unverified_deadline_passed?(account)
        Auth::Logging.log_auth_event(
          :verify_account_resend_expired_account,
          level: :info,
          account_id: account_id,
          external_id: account[:external_id],
        )
        return current_route == :verify_account_resend
      end

      @resending_verify_account_email = true
      super.tap { |sent| store_resent_verify_account_key if sent }
    rescue Onetime::Mail::DeliveryError => ex
      report_resend_delivery_failure(ex)
      # The account API handles internal request errors itself. Give the
      # public route its usual response. The new key was not stored.
      raise unless current_route == :verify_account_resend

      true
    ensure
      @resending_verify_account_email = false
    end

    # Sends the verification email through the given block, at most once per
    # address per window.
    #
    # A sign-up sends it after its transaction is committed. A sign-up that is
    # undone (its customer record could not be written, hooks/account.rb) then
    # mails no link to an account that does not exist, and does not use up the
    # address's email for the window.
    #
    # A resend mails a new key, which verify_account_email_resend stores after
    # this returns. For a suppressed address the old key stays: delivery skips
    # the email, and a new link would reach nobody (review finding G26-V5-3).
    def deliver_verification_email
      unless @resending_verify_account_email
        db.after_commit { yield if verification_email_window_claimed? }
        return
      end

      return unless verification_email_window_claimed? && customer_record_for_resend?

      renew_verify_account_key unless recipient_suppressed?
      yield
    end

    # Rodauth reads the stored key and then calls this, both before the email. A
    # resend keeps the value that Rodauth read and writes the time together with
    # the new key, after the email (store_resent_verify_account_key).
    def set_verify_account_email_last_sent
      return super unless @resending_verify_account_email

      @stored_verify_account_key = verify_account_key_value
    end

    private

    # Both routes answer as after a send, so the operator is told here. The
    # publisher does it for the deliveries whose failure it keeps to itself
    # (Onetime::Jobs::Publisher#report_delivery_failure), not for this one,
    # which it raises.
    def report_resend_delivery_failure(ex)
      Auth::Logging.log_error(:verify_account_resend_delivery_failed, exception: ex, account_id: account_id)
      return unless defined?(Sentry) && Sentry.initialized?

      Sentry.capture_exception(ex) do |scope|
        scope.set_tags(component: 'auth.verify_account_resend')
        scope.set_context('email_delivery', { account_id: account_id })
      end
    end

    # Whether the account has a customer record, which the link is refused
    # without (review finding G05-V3-1). Release 0.27.0 left accounts rows
    # whose record had expired. A resend gives such an account a new record,
    # unverified and with the deadline of a sign-up, so that the link it sends
    # works. A record that cannot be created sends nothing: the caller answers
    # as after a send, and the failure is logged.
    def customer_record_for_resend?
      return true if Auth::Config::Hooks::Account.resolve_customer(account)
      return false if names_removed_customer?

      customer = Onetime::ErrorHandler.safe_execute('create_customer_for_resend', account_id: account_id) do
        Auth::Operations::EnsureCustomerForAccount.new(
          account_id: account_id,
          account: account,
          db: db,
          provisioning_origin: Auth::Operations::SyncSession::RECOVERY_PROVISIONING_ORIGIN,
        ).call.tap { |record| record.expire_unless_verified! unless record.account_verified? }
      end
      return false unless customer.is_a?(Onetime::Customer)

      account[:external_id] = customer.extid
      Auth::Logging.log_auth_event(
        :verify_account_resend_customer_created,
        level: :warn,
        account_id: account_id,
        external_id: customer.extid,
      )
      true
    end

    # Whether the account names a customer record that is gone while another
    # customer has its address. The account can be somebody else's, so it is not
    # given that record, and a link would be refused. The caller answers as
    # after a send. An operator links the row (hooks/login.rb).
    def names_removed_customer?
      customer = Auth::Operations::SyncSession.other_customer_at_address(account)
      return false if customer.nil?

      Auth::Logging.log_auth_event(
        :verify_account_resend_blocked_account_of_removed_customer,
        level: :warn,
        account_id: account_id,
        external_id: customer.extid,
      )
      true
    end

    # Whether delivery is going to skip the email, in this request or in the
    # job worker, because the address is on the suppression list. The email is
    # handed over all the same, so that the skip is logged and counted where
    # every other one is. A list that cannot be read stops no email there, so
    # here it reads as no.
    def recipient_suppressed?
      suppressed = Onetime::ErrorHandler.safe_execute('resend_suppression_check', account_id: account_id) do
        Onetime::EmailSuppression.suppressed?(account[:email])
      end
      suppressed == true
    end

    # Makes the key that the email carries, once per request.
    def renew_verify_account_key
      return if @verify_account_key_renewed

      @verify_account_key_renewed = true
      generate_verify_account_key_value
    end

    # Writes what a resend did: the time, and the new key if one was mailed.
    # Only over the key that was read before the email went out. A key that was
    # replaced or removed meanwhile (the account was verified or closed, or its
    # password changed) was taken back on purpose, and the link just mailed must
    # not undo that.
    #
    # The email is out by now, so a database that refuses the write changes the
    # answer to nobody: the link just mailed does not work, the earlier one does,
    # and the operator is told.
    def store_resent_verify_account_key
      values = { verify_account_email_last_sent_column => Sequel::CURRENT_TIMESTAMP }
      if @verify_account_key_renewed
        values[verify_account_key_column] = verify_account_key_value
        values[:requested_at]             = Sequel::CURRENT_TIMESTAMP
      end
      verify_account_ds.where(verify_account_key_column => @stored_verify_account_key).update(values)
    rescue Sequel::Error => ex
      Auth::Logging.log_error(:verify_account_resend_key_not_stored, exception: ex, account_id: account_id)
    end
  end
end
