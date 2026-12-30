# apps/web/auth/unproven_address.rb
#
# frozen_string_literal: true

require 'auth/account_statuses'

module Auth
  # An account that an SSO sign-in opened while the provider withheld the
  # verification of its address, and whose address nobody has proven since. A
  # plain module, so that an operation can ask without the Rodauth
  # configuration; Auth::Config::Hooks::OmniAuth documents both questions.
  module UnprovenAddress
    extend self

    # A present external_id is authoritative (Hooks::Account.resolve_customer).
    #
    # @param account [Hash] the accounts row
    # @return [Onetime::Customer, nil]
    def customer_of(account)
      extid = account[:external_id].to_s
      return Onetime::Customer.find_by_extid(extid) unless extid.empty?

      Onetime::Customer.find_by_email(account[:email])
    end

    # @return [String, nil] the recorded reason
    def recorded_hold(account, customer)
      [account[:email_verification_hold], customer&.verification_hold].map(&:to_s).find { |reason| !reason.empty? }
    end

    # @return [String, nil] the recorded reason, when nobody has proven the
    #   address since
    def hold(account, customer)
      return if account[:status_id] == AccountStatuses::UNVERIFIED

      hold = recorded_hold(account, customer)
      return if hold.nil? || account[:email_verified_at]
      return if customer&.mailbox_verified? &&
                OT::Utils.same_mailbox?(customer.email, account.fetch(:email, customer.email))

      hold
    end
  end
end
