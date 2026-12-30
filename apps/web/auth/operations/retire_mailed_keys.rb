# apps/web/auth/operations/retire_mailed_keys.rb
#
# frozen_string_literal: true

# Also loaded outside the auth app's autoloader (CLI, colonel API).
require 'securerandom'

module Auth
  module Operations
    # Ends the emailed links of an account whose address changes.
    #
    # A link proves the mailbox it was sent to. None of the key tables records
    # an address, so a key that stays would let the old mailbox reset the
    # password or sign in.
    #
    # Keys for a password reset, a sign-in and an address change are deleted.
    # Those for verification and for an unlock are replaced, because the row
    # that has the key means something of its own: a sign-up that is not
    # finished, and a lockout. A resend for such a row mails a new link to the
    # new address.
    #
    # Call it inside the transaction that writes the address, after that write:
    # the write locks the row, which an email that is about to go out waits for
    # (Auth::Config::Email::Delivery).
    module RetireMailedKeys
      # Nothing else depends on these rows.
      DELETED_KEY_TABLES = [
        :account_password_reset_keys,
        :account_email_auth_keys,
        :account_login_change_keys,
      ].freeze

      # These rows have a meaning without the link.
      REPLACED_KEY_TABLES = [
        :account_verification_keys,
        :account_lockouts,
      ].freeze

      # @param db [Sequel::Database] the auth database
      # @param account_id [Integer]
      def self.call(db:, account_id:)
        DELETED_KEY_TABLES.each { |table| db[table].where(id: account_id).delete }
        REPLACED_KEY_TABLES.each do |table|
          # The form of Rodauth's random_key.
          db[table].where(id: account_id).update(key: SecureRandom.urlsafe_base64(32))
        end
      end
    end
  end
end
