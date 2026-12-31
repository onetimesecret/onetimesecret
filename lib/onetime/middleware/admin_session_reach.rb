# lib/onetime/middleware/admin_session_reach.rb
#
# frozen_string_literal: true

require_relative '../admin_reach'
require_relative '../application/auth_strategies/admin_session_lifetime'
require_relative '../application/path_forms'
require_relative 'admin_network_isolation'

module Onetime
  module Middleware
    # Applies the absolute bound of an admin session (site.admin.session
    # .absolute_timeout) to the authority the system roles give outside the
    # admin surfaces.
    #
    # The admin API refuses a session past that bound by itself
    # (AuthStrategies::AdminSessionLifetime). The organization and domain APIs
    # serve the same session for as long as the customer session lives, and a
    # colonel can act there in any organization without a membership
    # (AuthorizationPolicies#has_system_role?). Past the bound, a request on
    # such a route is served with the system roles not in force
    # (Onetime::AdminReach): nobody is signed out, and the account keeps what
    # its own memberships give it.
    #
    # The admin surfaces are left alone. The API has its own refusal, which the
    # console turns into the form that restores the session, and the console
    # page has to load to show that form.
    #
    # The idle bound is not applied here. Its clock moves with each request to
    # these routes, so it would refuse one request and admit the next.
    #
    # The role of the account is not read: for an account without a system role
    # the record changes nothing.
    #
    # Must be mounted below the session, and above IdentityResolution,
    # EntitlementPreviewContext and ImpersonationContext, which read the
    # session's colonel overlays.
    class AdminSessionReach
      include Onetime::Application::AuthStrategies::AdminSessionLifetime

      def initialize(app)
        @app = app
      end

      def call(env)
        return @app.call(env) unless admin_session_past_absolute_bound?(env['rack.session'])
        return @app.call(env) if admin_surface?(env)

        Onetime::AdminReach.with_expired_session { @app.call(env) }
      end

      private

      # An exemption, so every form the path can be routed by has to be on an
      # admin surface. A path that cannot be judged is not exempt.
      def admin_surface?(env)
        Onetime::Application::PathForms.all?(env, "#{env['SCRIPT_NAME']}#{env['PATH_INFO']}") do |path|
          AdminNetworkIsolation::SURFACES.any? { |prefix| path == prefix || path.start_with?("#{prefix}/") }
        end
      rescue StandardError => ex
        OT.ld "[AdminSessionReach] path not judged, not exempt: #{ex.class}"
        false
      end
    end
  end
end
