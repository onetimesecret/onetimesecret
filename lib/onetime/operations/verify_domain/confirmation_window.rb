# lib/onetime/operations/verify_domain/confirmation_window.rb
#
# frozen_string_literal: true

module Onetime
  module Operations
    class VerifyDomain
      # Bounds how long an indeterminate TXT check may hold ownership_verified.
      #
      # An indeterminate check ("could not tell") leaves ownership_verified alone, so
      # a transient resolver failure never demotes a correctly-configured
      # domain. Left unbounded, that also means a domain whose checks never
      # settle again stays verified forever. This puts a limit on it: once a
      # verified domain has gone MAX_AGE with every check indeterminate, the
      # next indeterminate check withdraws ownership_verified.
      #
      # Three fields on CustomDomain carry the state:
      #
      #   verified_confirmed_at       epoch of the last passing TXT check.
      #                               Written only for a strategy that checks
      #                               the record (proves_ownership?); a pass
      #                               from Passthrough is not one.
      #   verified_unconfirmed_since  epoch of the first indeterminate check
      #                               since then; nil while there is none
      #   unconfirmed_lookup_at       when that check's lookup started, in
      #                               CustomDomain.datastore_microseconds
      #
      # Of two checks that overlap, a pass that is saved last can come from the
      # earlier lookup. It says nothing about the time since, so it leaves a
      # window that a later lookup started.
      #
      # The window is measured from verified_unconfirmed_since, not from the
      # last passing check. Deployments that do not run the refresh job may
      # check a domain once in months; measured from the last pass, a single
      # resolver failure on that one check would demote it. Measured from the
      # first indeterminate check, a demotion always takes two indeterminate
      # checks at least MAX_AGE apart with no passing check in between.
      #
      # It follows that a domain with no clock yet (every domain at deploy)
      # starts one on its first indeterminate check and is never demoted by
      # that check.
      #
      # Exempt, exactly as for a definitive failure: a domain held by an
      # operator override. Unverified domains have nothing to withdraw.
      class ConfirmationWindow
        MAX_AGE = 7 * 86_400 # seconds

        # The fields of a window that ended.
        ENDED = { verified_unconfirmed_since: nil, unconfirmed_lookup_at: nil }.freeze

        attr_reader :unconfirmed_since, :last_confirmed_at, :max_age

        # State is read here, so expired? keeps its answer after VerifyDomain
        # changes the domain. The methods below return the fields to store and
        # change nothing themselves.
        #
        # @param domain [Onetime::CustomDomain]
        # @param dns_result [Hash] BaseStrategy#validate_ownership result
        # @param now [Integer] epoch seconds
        # @param max_age [Integer] seconds
        # @param looked_up_at [Integer, nil] CustomDomain.datastore_microseconds
        #   before this check's lookup
        def initialize(domain, dns_result, now: OT.now.to_i, max_age: MAX_AGE, looked_up_at: nil)
          @now                   = now
          @max_age               = max_age
          @looked_up_at          = looked_up_at
          @unconfirmed_since     = domain.verified_unconfirmed_since
          @unconfirmed_lookup_at = domain.unconfirmed_lookup_at
          @last_confirmed_at     = domain.verified_confirmed_at
          @verified_before_check = domain.ownership_verified == true
          @applicable            = dns_result[:indeterminate] == true &&
                                   @verified_before_check &&
                                   domain.verified_by_override != true
        end

        # The check was indeterminate and the domain has been unconfirmed for
        # longer than max_age.
        def expired?
          @applicable && !unconfirmed_since.nil? && (@now - unconfirmed_since) > max_age
        end

        # For a definitive outcome: either answer ends the unconfirmed run, a
        # pass only one that no later lookup started. A pass is the new last
        # confirmation only when it came from a check of the TXT record
        # (proven). verified_confirmed_at is read as evidence of such a check
        # (CaddyOnDemandStrategy#never_confirmed?), so a strategy that passes
        # every domain must not write it.
        #
        # @param validated [Boolean]
        # @param proven [Boolean] the strategy checks the TXT record
        #   (BaseStrategy#proves_ownership?)
        # @return [Hash{Symbol => Object}]
        def settled(validated, proven:)
          return ENDED unless validated
          return ended_by_pass unless proven == true

          { verified_confirmed_at: @now, **ended_by_pass }
        end

        # Ownership validation is disabled by policy. End an unconfirmed run as
        # a pass does, without manufacturing a TXT confirmation. When
        # Passthrough promotes an unverified domain, discard confirmation from
        # its earlier verified lineage: the demotion that ended that lineage
        # made the old proof ineligible to hold this unproven promotion through
        # a later indeterminate check. A domain that stayed verified across the
        # strategy change keeps its still-current confirmation.
        #
        # @return [Hash{Symbol => Object}]
        def skipped
          return ended_by_pass if @verified_before_check

          { verified_confirmed_at: nil, **ended_by_pass }
        end

        # For a check with no definitive outcome. Withdraws ownership_verified
        # when the window has expired, starts the clock when there is none, and
        # otherwise changes nothing.
        #
        # @return [Hash{Symbol => Object}]
        def unsettled
          return {} unless @applicable
          return { ownership_verified: false, **ENDED } if expired?

          unconfirmed_since.nil? ? { verified_unconfirmed_since: @now, unconfirmed_lookup_at: @looked_up_at } : {}
        end

        private

        def ended_by_pass
          Onetime::CustomDomain.stored_since?(@unconfirmed_lookup_at, @looked_up_at) ? {} : ENDED
        end
      end
    end
  end
end
