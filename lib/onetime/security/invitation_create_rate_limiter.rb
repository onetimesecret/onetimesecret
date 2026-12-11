# lib/onetime/security/invitation_create_rate_limiter.rb
#
# frozen_string_literal: true

require 'onetime/security/per_customer_rate_limit'

module Onetime
  module Security
    # InvitationCreateRateLimiter - per-customer cap (kind `invitation_create`)
    #
    # POST /api/organizations/:extid/invitations (CreateInvitation) and
    # POST .../invitations/:token/resend (ResendInvitation) each send an
    # invitation email through the delivery provider to an address the caller
    # chooses. Any owner or admin can call them, and the plan member counts are
    # log-only, so this bounds one customer's mail volume across every
    # organization they manage. Fifty per hour covers onboarding a team.
    #
    # Mechanics are {PerCustomerRateLimit}'s: atomic check-and-record, the
    # cap-reaching request allowed, fail-closed on Redis errors, one
    # security-trail event per cap-hit. Charge it from the END of
    # raise_concerns, after the session, organization and capability guards,
    # so a refused request costs nothing.
    #
    # Clearing a stuck lockout: `bin/ots ratelimit keys invitation_create <extid>`
    # or POST /api/colonel/ratelimit/reset with kind=invitation_create.
    #
    # Config (features.organizations.invitation_create_rate_limit): enabled,
    # max_per_customer, window, lockout. Absent config -> enabled with the
    # defaults below.
    module InvitationCreateRateLimiter
      DEFAULT_MAX_PER_CUSTOMER = 50
      DEFAULT_WINDOW           = 3600
      DEFAULT_LOCKOUT          = 3600

      # Keep `kind` byte-identical with the 'invitation_create' row of
      # Onetime::Operations::RateLimit::Registry::LIMITERS.
      POLICY = PerCustomerRateLimit::Policy.new(
        kind: 'invitation_create',
        config_key: 'invitation_create_rate_limit',
        default_max_per_customer: DEFAULT_MAX_PER_CUSTOMER,
        default_window: DEFAULT_WINDOW,
        default_lockout: DEFAULT_LOCKOUT,
        audit_verb: 'organization.invitations_throttled',
        message: 'Too many invitations sent. Please try again later.',
        log_tag: 'InvitationCreateRateLimiter',
        action_noun: 'invitations',
      )

      # @param customer_extid [String] The acting customer's public id.
      # @raise [Onetime::LimitExceeded] If the limit is exceeded.
      def enforce_invitation_create_rate_limit!(customer_extid)
        PerCustomerRateLimit.enforce!(POLICY, customer_extid)
      end
    end
  end
end
