# lib/onetime/security/domain_verify_rate_limiter.rb
#
# frozen_string_literal: true

require 'onetime/security/per_customer_rate_limit'

module Onetime
  module Security
    # DomainVerifyRateLimiter - per-customer cap (kind `domain_verify`)
    #
    # POST /api/domains/:extid/verify (DomainsAPI::Logic::Domains::VerifyDomain)
    # runs the validation strategy synchronously in the request: a DNS TXT
    # lookup and, under the approximated strategy, calls to the Approximated
    # API, on every call. What this bounds is one customer's volume of those
    # upstream calls, whatever domain they point it at. Sixty per hour covers
    # a customer re-checking while DNS propagates.
    #
    # Mechanics are {PerCustomerRateLimit}'s: atomic check-and-record, the
    # cap-reaching request allowed, fail-closed on Redis errors, one
    # security-trail event per cap-hit. Charge it from the END of
    # raise_concerns, after the session, organization and capability guards,
    # so a refused request costs nothing.
    #
    # Clearing a stuck lockout: `bin/ots ratelimit keys domain_verify <extid>`
    # or POST /api/colonel/ratelimit/reset with kind=domain_verify.
    #
    # Config (features.organizations.domain_verify_rate_limit): enabled,
    # max_per_customer, window, lockout. Absent config -> enabled with the
    # defaults below.
    module DomainVerifyRateLimiter
      DEFAULT_MAX_PER_CUSTOMER = 60
      DEFAULT_WINDOW           = 3600
      DEFAULT_LOCKOUT          = 900

      # Keep `kind` byte-identical with the 'domain_verify' row of
      # Onetime::Operations::RateLimit::Registry::LIMITERS.
      POLICY = PerCustomerRateLimit::Policy.new(
        kind: 'domain_verify',
        config_key: 'domain_verify_rate_limit',
        default_max_per_customer: DEFAULT_MAX_PER_CUSTOMER,
        default_window: DEFAULT_WINDOW,
        default_lockout: DEFAULT_LOCKOUT,
        audit_verb: 'domain.verify_throttled',
        message: 'Too many verification checks. Please try again later.',
        log_tag: 'DomainVerifyRateLimiter',
        action_noun: 'checks',
      )

      # @param customer_extid [String] The acting customer's public id.
      # @raise [Onetime::LimitExceeded] If the limit is exceeded.
      def enforce_domain_verify_rate_limit!(customer_extid)
        PerCustomerRateLimit.enforce!(POLICY, customer_extid)
      end
    end
  end
end
