# apps/api/v2/auth_strategies.rb
#
# frozen_string_literal: true

# Otto authentication strategies for V2 API (apps/api/v2).
#
# This module implements strategies defined in Onetime::Application::AuthStrategies.
#
#
# Usage in routes file:
#   GET /api/v2/*   Controller#action auth=basicauth

require 'onetime/application/auth_strategies'

module V2
  module AuthStrategies
    extend self

    # Registers Onetime authentication strategies with Otto router
    #
    # Delegates to centralized Onetime::Application::AuthStrategies.
    # Every strategy name in routes.txt is registered in both cases. With
    # accounts off, the account strategies are stand-ins that refuse, so guest
    # routes (auth=basicauth,noauth) work and the others answer 401 (#4971).
    #
    # @param otto [Otto] Otto router instance
    def register_essential(otto)
      # NOTE: enable_authentication! is not needed - RouteAuthWrapper handles it
      # Authentication now happens via post-routing handler wrapping (not middleware)

      # Check if account creation/usage is allowed at initialization time
      accounts = Onetime::Application::AuthStrategies.account_creation_allowed?

      # Public routes - always available (anonymous, or authenticated when
      # accounts are on)
      otto.add_auth_strategy('noauth', Onetime::Application::AuthStrategies::NoAuthStrategy.new(accounts: accounts))

      unless accounts
        OT.le '[V2::AuthStrategies] Authentication disabled in config - account strategies refuse every request'
        Onetime::Application::AuthStrategies.register_disabled_auth(otto, 'sessionauth', 'basicauth')
        return
      end

      # Authenticated routes - require valid session
      otto.add_auth_strategy('sessionauth', Onetime::Application::AuthStrategies::SessionAuthStrategy.new)

      # HTTP Basic Auth - require valid apikey and apisecretkey
      # Also auto-registers devbasicauth when DEV_BASIC_AUTH=true
      Onetime::Application::AuthStrategies.register_basic_auth(otto)
    end
  end
end
