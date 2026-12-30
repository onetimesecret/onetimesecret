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
  # Fiber-local for the duration of a request, like EntitlementPreview. With no
  # record the roles are in force: that is an admitted request, an install with
  # neither gate active, a CLI command or a job.
  module AdminReach
    FIBER_KEY = :ots_admin_reach_refusal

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

      # @return [Symbol, nil] why the roles are not in force, or nil
      def refusal
        Fiber[FIBER_KEY]
      end

      # @return [Boolean]
      def system_roles_in_force?
        refusal.nil?
      end
    end
  end
end
