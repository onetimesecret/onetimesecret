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
      # Two fields on CustomDomain carry the state:
      #
      #   verified_confirmed_at       epoch of the last passing TXT check.
      #                               Written only for a strategy that checks
      #                               the record (proves_ownership?); a pass
      #                               from Passthrough is not one.
      #   verified_unconfirmed_since  epoch of the first indeterminate check
      #                               since then; nil while there is none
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

        attr_reader :unconfirmed_since, :last_confirmed_at, :max_age

        # State is read here, so expired? keeps its answer after VerifyDomain
        # changes the domain. The methods below return the fields to store and
        # change nothing themselves.
        #
        # @param domain [Onetime::CustomDomain]
        # @param dns_result [Hash] BaseStrategy#validate_ownership result
        # @param now [Integer] epoch seconds
        # @param max_age [Integer] seconds
        def initialize(domain, dns_result, now: OT.now.to_i, max_age: MAX_AGE)
          @now                   = now
          @max_age               = max_age
          @unconfirmed_since     = domain.verified_unconfirmed_since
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

        # For a definitive outcome: either answer ends the unconfirmed
        # run. A pass is the new last confirmation only when it came from a
        # check of the TXT record (proven). verified_confirmed_at is read as
        # evidence of such a check (CaddyOnDemandStrategy#never_confirmed?),
        # so a strategy that passes every domain must not write it.
        #
        # @param validated [Boolean]
        # @param proven [Boolean] the strategy checks the TXT record
        #   (BaseStrategy#proves_ownership?)
        # @return [Hash{Symbol => Object}]
        def settled(validated, proven:)
          return { verified_unconfirmed_since: nil } unless validated && proven == true

          { verified_confirmed_at: @now, verified_unconfirmed_since: nil }
        end

        # Ownership validation is disabled by policy. End any unconfirmed run
        # without manufacturing a TXT confirmation. When Passthrough promotes
        # an unverified domain, discard confirmation from its earlier verified
        # lineage: the demotion that ended that lineage made the old proof
        # ineligible to hold this unproven promotion through a later
        # indeterminate check. A domain that stayed verified across the strategy
        # change keeps its still-current confirmation.
        #
        # @return [Hash{Symbol => Object}]
        def skipped
          return { verified_unconfirmed_since: nil } if @verified_before_check

          { verified_confirmed_at: nil, verified_unconfirmed_since: nil }
        end

        # For a check with no definitive outcome. Withdraws ownership_verified
        # when the window has expired, starts the clock when there is none, and
        # otherwise changes nothing.
        #
        # @return [Hash{Symbol => Object}]
        def unsettled
          return {} unless @applicable
          return { ownership_verified: false, verified_unconfirmed_since: nil } if expired?

          unconfirmed_since.nil? ? { verified_unconfirmed_since: @now } : {}
        end
      end
    end
  end
end
