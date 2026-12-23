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

    # Resend: mails a new key instead of the stored one. The key is replaced by
    # renew_verify_account_key at the moment the email is sent
    # (send_verify_account_email), so a resend that sends nothing leaves the
    # link of the last email working. One transaction, so an email that cannot
    # be handed over keeps the old key as well.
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

      @renew_verify_account_key = true
      transaction { super }
    end

    # Replace the stored key when this request is a resend, once.
    def renew_verify_account_key
      return unless @renew_verify_account_key

      @renew_verify_account_key = false
      generate_verify_account_key_value
      verify_account_ds.update(
        verify_account_key_column => verify_account_key_value,
        requested_at: Sequel::CURRENT_TIMESTAMP,
      )
    end
  end
end
