# lib/onetime/admin_reach.rb
#
# frozen_string_literal: true

module Onetime
  # Whether the system roles (colonel, admin, staff) are in force for the
  # current request.
  #
  # An operator can limit the admin surfaces to certain hostnames and networks
  # (site.admin.allowed_hosts, site.admin.allowed_cidrs). The roles also give
  # authority on routes outside those surfaces, so
  # Middleware::AdminNetworkIsolation records here that a request comes from a
  # host or network the admin surfaces would refuse, and
  # Application::AuthorizationPolicies#has_system_role? answers false for it.
  # What the account can do through its own memberships does not change.
  #
  # Middleware::AdminSessionReach records a sign-in that is older than an admin
  # session may be. It has the same effect, and is kept apart from the reason of
  # the gates: a request can have both, and what looks at the age of the sign-in
  # (.session_expired?) must see it from every host and network.
  #
  # Fiber-local for the duration of a request, like EntitlementPreview. With no
  # record the roles are in force: that is an admitted request, an install with
  # neither gate active and no sign-in past the bound, a CLI command or a job.
  module AdminReach
    FIBER_KEY = :ots_admin_reach_refusal

    EXPIRED_KEY = :ots_admin_session_expired

    # The reason for a sign-in past the absolute bound of an admin session.
    SESSION_EXPIRED = :admin_session_expired

    class << self
      # Run the block with the system roles not in force.
      #
      # @param reason [Symbol] which gate rule refused the request
      def without_system_roles(reason)
        previous         = Fiber[FIBER_KEY]
        Fiber[FIBER_KEY] = reason
        yield
      ensure
        Fiber[FIBER_KEY] = previous
      end

      # Run the block as a request whose sign-in is past the bound.
      def with_expired_session
        previous           = Fiber[EXPIRED_KEY]
        Fiber[EXPIRED_KEY] = true
        yield
      ensure
        Fiber[EXPIRED_KEY] = previous
      end

      # @return [Boolean] whether the sign-in is past the bound, whatever the
      #   host and network
      def session_expired?
        Fiber[EXPIRED_KEY] == true
      end

      # @return [Symbol, nil] why the roles are not in force, or nil. The
      #   reason of the gates comes first.
      def refusal
        Fiber[FIBER_KEY] || (SESSION_EXPIRED if session_expired?)
      end

      # @return [Boolean]
      def system_roles_in_force?
        refusal.nil?
      end

      # Whether the admin pages would load for this request. They do past the
      # bound of an admin session too, and let the operator restore it.
      #
      # @return [Boolean]
      def admin_pages_reachable?
        Fiber[FIBER_KEY].nil?
      end
    end
  end
end
