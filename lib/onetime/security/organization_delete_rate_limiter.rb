# lib/onetime/security/organization_delete_rate_limiter.rb
#
# frozen_string_literal: true

require 'onetime/security/per_customer_rate_limit'

module Onetime
  module Security
    # OrganizationDeleteRateLimiter - per-customer cap (kind `organization_delete`)
    #
    # DELETE /api/organizations/:extid (DeleteOrganization) runs
    # Operations::Org::Delete, whose drift check reads the system-wide
    # CustomDomain owners hash (one HGETALL) before any guardrail can refuse.
    # A refused delete changes nothing, so an owner could repeat it without
    # bound. Ten attempts per hour per customer covers a real delete and the
    # retries after clearing a guardrail.
    #
    # Mechanics are {PerCustomerRateLimit}'s: atomic check-and-record, the
    # cap-reaching request allowed, fail-closed on Redis errors, one
    # security-trail event per cap-hit. Charge it from the END of
    # raise_concerns, after the session, organization and capability guards,
    # so a refused request costs nothing.
    #
    # Clearing a stuck lockout: `bin/ots ratelimit keys organization_delete <extid>`
    # or POST /api/colonel/ratelimit/reset with kind=organization_delete.
    #
    # Config (features.organizations.organization_delete_rate_limit): enabled,
    # max_per_customer, window, lockout. Absent config -> enabled with the
    # defaults below.
    module OrganizationDeleteRateLimiter
      DEFAULT_MAX_PER_CUSTOMER = 10
      DEFAULT_WINDOW           = 3600
      DEFAULT_LOCKOUT          = 3600

      # Keep `kind` byte-identical with the 'organization_delete' row of
      # Onetime::Operations::RateLimit::Registry::LIMITERS.
      POLICY = PerCustomerRateLimit::Policy.new(
        kind: 'organization_delete',
        config_key: 'organization_delete_rate_limit',
        default_max_per_customer: DEFAULT_MAX_PER_CUSTOMER,
        default_window: DEFAULT_WINDOW,
        default_lockout: DEFAULT_LOCKOUT,
        audit_verb: 'organization.delete_throttled',
        message: 'Too many delete attempts. Please try again later.',
        log_tag: 'OrganizationDeleteRateLimiter',
        action_noun: 'attempts',
      )

      # @param customer_extid [String] The acting customer's public id.
      # @raise [Onetime::LimitExceeded] If the limit is exceeded.
      def enforce_organization_delete_rate_limit!(customer_extid)
        PerCustomerRateLimit.enforce!(POLICY, customer_extid)
      end
    end
  end
end
