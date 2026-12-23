# lib/onetime/operations/verify_domain/txt_result.rb
#
# frozen_string_literal: true

require_relative 'confirmation_window'

module Onetime
  module Operations
    class VerifyDomain
      # What one check of the TXT record found, and what that changes on the
      # stored record.
      #
      # Two checks of one domain can overlap, and the one that saves last need
      # not be the one that looked up last. The lookup's time goes with the
      # result, and CustomDomain::IdentityGuard#store_check_result compares it
      # with the time stored with the current result: of two results, the one
      # from the later lookup is kept, a pass as well as a fail. A pass does
      # not end a confirmation window that a later lookup started
      # (ConfirmationWindow).
      #
      # The time is taken before the lookup starts, from the datastore's
      # clock, so checks on different hosts can be compared.
      class TxtResult
        attr_reader :dns_result, :looked_up_at

        # @param dns_result [Hash] BaseStrategy#validate_ownership result
        # @param proven [Boolean] the strategy checks the TXT record
        #   (BaseStrategy#proves_ownership?)
        # @param looked_up_at [Integer, nil]
        #   CustomDomain.datastore_microseconds before the lookup; nil in a run
        #   that stores nothing
        # @param now [Integer] epoch seconds
        def initialize(dns_result, proven:, looked_up_at: nil, now: OT.now.to_i)
          @dns_result   = dns_result
          @proven       = proven == true
          @looked_up_at = looked_up_at
          @now          = now
        end

        # Whether this result has a place in the order of lookups. A strategy
        # that checks no TXT record (Passthrough) looks nothing up: its answer
        # is the operator's policy, stored whatever the last lookup found.
        def ordered? = @proven && !looked_up_at.nil?

        # The strategy answered yes or no. Any other result says nothing about
        # the TXT record.
        def definitive?
          (dns_result[:data] || dns_result[:mode]) && !dns_result[:validated].nil? ? true : false
        end

        def passed? = definitive? && dns_result[:validated] == true

        # A pass that puts the TXT record in the place of an operator's
        # override: the domain stays verified, and the next failed lookup
        # withdraws that.
        #
        # @param stored [Onetime::CustomDomain] the record as stored
        def replaces_override?(stored)
          passed? && stored.verified_by_override == true && changes(stored)[:verified_by_override] == false
        end

        def failed? = definitive? && dns_result[:validated] == false

        # @param domain [Onetime::CustomDomain] the copy the window is read from
        # @return [ConfirmationWindow]
        def window(domain) = ConfirmationWindow.new(domain, dns_result, now: @now, looked_up_at: looked_up_at)

        # The ownership fields this result changes on +stored+.
        #
        # A definitive result of a lookup is stored with the lookup's time,
        # also when an operator override keeps the domain verified through a
        # fail: an earlier pass that is saved later must not clear the
        # override. An indeterminate result has no time to store, because it
        # decides nothing a later one would have to replace. The answer of a
        # strategy that looks nothing up clears the time: no lookup is behind
        # what is stored then, and the time of the one it replaced would keep
        # that answer over a fail of an older lookup still running.
        #
        # @param stored [Onetime::CustomDomain] the record as stored
        # @return [Hash{Symbol => Object}]
        def changes(stored)
          return window(stored).unsettled unless definitive?

          held = failed? && stored.verified_by_override == true
          (held ? {} : settled(stored)).merge(ownership_lookup_at: ordered? ? looked_up_at : nil)
        end

        # Whether +stored+ already says what this result would store about
        # ownership. True for the earlier of two lookups that agree.
        #
        # @param stored [Onetime::CustomDomain] the record as stored
        def agrees_with?(stored)
          changes(stored).slice(:ownership_verified, :verified_by_override).all? do |name, value|
            (stored.public_send(name) == true) == value
          end
        end

        private

        def settled(stored)
          verified = dns_result[:validated]
          # Passthrough is an operator policy, not a TXT ownership result. End
          # any stale unconfirmed run without inventing confirmation metadata
          # or replacing an explicit operator override.
          if dns_result[:mode] == 'passthrough'
            return { ownership_verified: verified }.merge(window(stored).skipped)
          end

          fields                        = { ownership_verified: verified }.merge(window(stored).settled(verified, proven: @proven))
          # DNS has now proven ownership itself; the operator's assertion is no
          # longer what holds the flag, so later failures demote normally.
          fields[:verified_by_override] = false if verified
          fields
        end
      end
    end
  end
end
