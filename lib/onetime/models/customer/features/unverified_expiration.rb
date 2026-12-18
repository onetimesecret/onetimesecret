# lib/onetime/models/customer/features/unverified_expiration.rb
#
# frozen_string_literal: true

module Onetime::Customer::Features
  # UnverifiedExpiration - a new customer that never verifies its address
  # expires from Redis/Valkey instead of living forever.
  #
  # Spam complaints on the verification email (Lettermint case, Dec 2026)
  # come from people who never signed up: someone else typed their address.
  # Every duplicate signup for a pending account resends the verification
  # email, so a record that never expires keeps that loop open indefinitely.
  # With a TTL the record is gone after the configured period, and the
  # signup paths stop sending to that address.
  #
  # Lifecycle:
  #
  #   - At creation, an unverified customer gets the TTL
  #     (#expire_unless_verified!). Simple mode: CreateAccount. Full mode:
  #     the after_create_account hook, after the invite branch has had its
  #     chance to verify the record.
  #   - Any verification removes it (#clear_unverified_expiration!), from
  #     SetCustomerVerification (Rodauth's after_verify_account, the redeemed
  #     link in simple mode, the colonel API, `bin/ots customers verify`) and
  #     from the invite signup that verifies in place.
  #
  # Only the creation paths above set the TTL. A customer that becomes
  # unverified later (an email change) keeps its record.
  #
  # Known gaps, accepted for now:
  #
  #   - Full mode keeps the SQL accounts row (SQLite/PostgreSQL). After the
  #     Customer expires, the account has no Customer and later attempts for
  #     that address error. That blocks the repeat emails at the cost of an
  #     error for a real person who comes back late; SQL-side expiry is a
  #     follow-up.
  #   - Class-level indexes (email_index, extid lookup, role index,
  #     instances) are not expired with the record. Customer.create! checks
  #     email_index, so a new signup for an expired address raises
  #     Familia::RecordExistsError until the index entry is cleaned up.
  #
  # The period comes from site.authentication.unverified_signups.account_ttl
  # (AUTH_UNVERIFIED_ACCOUNT_TTL), seven days by default. 0 turns expiry off.
  # A value that is not a non-negative integer falls back to the default.
  module UnverifiedExpiration
    # Default: seven days.
    DEFAULT_TTL = 7 * 24 * 60 * 60

    CONFIG_PATH = %w[site authentication unverified_signups account_ttl].freeze

    def self.included(base)
      OT.ld "[features] #{base}: #{name}"

      base.extend ClassMethods
      base.include InstanceMethods
    end

    module ClassMethods
      # The configured TTL in seconds for an unverified customer; 0 means
      # no expiry.
      #
      # @return [Integer]
      def unverified_account_ttl
        value = Integer(OT.conf&.get(CONFIG_PATH, nil), exception: false)
        value.nil? || value.negative? ? DEFAULT_TTL : value
      end
    end

    module InstanceMethods
      # Give this customer the unverified TTL, unless it is verified or
      # expiry is turned off. Cascades to the related keys that inherit the
      # parent's TTL (receipts, secrets, sessions and the rest), so nothing
      # the record owns outlives it.
      #
      # @param ttl [Integer] seconds; defaults to the configured value
      # @return [Boolean] true when a TTL was set
      def expire_unless_verified!(ttl = self.class.unverified_account_ttl)
        return false if account_verified?
        return false unless ttl.to_i.positive?

        update_expiration(expiration: ttl.to_i) ? true : false
      end

      # Remove the unverified TTL from this customer and from the related
      # keys that inherited it. Related keys with their own
      # default_expiration (reset_secret, pending_email_change and the other
      # 24-hour pointers) keep their TTL, which Familia's persist! would
      # clear. Safe to call on a record that has no TTL.
      #
      # @return [Boolean] true when the customer hash had a TTL
      def clear_unverified_expiration!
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
