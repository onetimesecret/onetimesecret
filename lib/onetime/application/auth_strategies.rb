# lib/onetime/application/auth_strategies.rb
#
# frozen_string_literal: true

#
# Centralized authentication strategies for Onetime applications.
# All applications (Web Core, V2 API, etc.) use these shared strategy classes.
#
# Structure:
#   auth_strategies/
#     helpers.rb                      - Shared helper methods
#     admin_session_lifetime.rb       - Admin-surface idle/absolute bounds (#4331)
#     no_auth_strategy.rb             - Public access (auth=noauth)
#     base_session_auth_strategy.rb   - Abstract base for session auth
#     session_auth_strategy.rb        - Authenticated sessions (auth=sessionauth)
#     basic_auth_strategy.rb          - HTTP Basic Auth (auth=basicauth)
#     paseto_auth_strategy.rb         - PASETO v4.public bearer tokens (auth=pasetoauth, #2427)
#     disabled_auth_strategy.rb       - Refusing stand-in while accounts (#4971) or the API are off
#     dev_basic_auth_strategy.rb      - Development-only Basic Auth (auth=devbasicauth)
#     dev_session_auth_strategy.rb    - Development-only Session Auth (auth=devsessionauth)
#
# Keep this code in sync with:
# @see docs/architecture/authentication.md#authstrategies
#
# All dependent modules and references: `rg -t ruby -t markdown authstrategies`

require_relative 'api_disabled'
require_relative 'organization_loader'
require_relative 'auth_strategies/helpers'
require_relative 'auth_strategies/admin_session_lifetime'
require_relative 'auth_strategies/no_auth_strategy'
require_relative 'auth_strategies/base_session_auth_strategy'
require_relative 'auth_strategies/session_auth_strategy'
require_relative 'auth_strategies/basic_auth_strategy'
require_relative 'auth_strategies/paseto_auth_strategy'
require_relative 'auth_strategies/disabled_auth_strategy'
require_relative 'auth_strategies/dev_basic_auth_strategy'
require_relative 'auth_strategies/dev_session_auth_strategy'

module Onetime
  module Application
    module AuthStrategies
      extend self

      # Can users create and use accounts?
      #
      # Boot-time capability decision - called once during strategy
      # registration to determine whether to register sessionauth and
      # basicauth strategies with Otto. Uses strict `== true` because
      # enabling account capabilities is an explicit opt-in.
      #
      # Distinct from SessionHelpers#session_auth_enforced? which is
      # a per-request check using loose `!= false` comparison.
      #
      # @return [Boolean] true only if authentication is explicitly enabled
      def account_creation_allowed?
        OT.conf&.get('site.authentication.enabled', nil) == true
      end

      # Registers core Onetime authentication strategies with Otto
      #
      # Registers session-based strategies (noauth, sessionauth).
      # For BasicAuth, call register_basic_auth(otto) separately.
      # For role-based authorization, use the role= route option (e.g., auth=sessionauth role=colonel).
      #
      # @param otto [Otto] Otto router instance
      def register_essential(otto)
        raise NotImplementedError, 'Please implement this method'
      end

      # Registers HTTP Basic Authentication strategy (opt-in)
      #
      # Only call this for apps that need API key authentication.
      # Reduces attack surface by not exposing Basic auth on all apps.
      #
      # Also auto-registers devbasicauth when development.devbasicauth config is true.
      #
      # With API_ENABLED=false it registers the refusing stand-in instead, so
      # no API key authenticates on the routes that stay for the web UI. The
      # name has to resolve: Otto answers 401 for a whole chain, a valid
      # session included, when one name in it is not registered.
      #
      # @param otto [Otto] Otto router instance
      # @see Onetime::Application::ApiDisabled
      def register_basic_auth(otto)
        if ApiDisabled.active?
          return register_disabled_auth(otto, 'basicauth', reason: DisabledAuthStrategy::API_FAILURE_REASON)
        end

        otto.add_auth_strategy('basicauth', BasicAuthStrategy.new)

        # Auto-register dev strategy when enabled in config
        register_dev_basic_auth(otto) if dev_basic_auth_enabled?
      end

      # Registers the PASETO bearer token strategy (opt-in, #2427)
      #
      # Only call this for apps whose routes name `pasetoauth`. The strategy
      # is registered unconditionally so a route chain that lists it always
      # resolves (Otto answers 401 for an unregistered strategy name); whether
      # it accepts a token is decided per request from
      # Onetime.auth_config.paseto_enabled?, so the operator flag can change
      # without a reboot and a disabled deployment behaves exactly as if the
      # strategy were absent. The audience is per app: a token minted for
      # the v3 API is refused by a verifier registered for another surface.
      #
      # @param otto [Otto] Otto router instance
      # @param audience [String] the `aud` claim this app issues and accepts
      def register_paseto_auth(otto, audience: Onetime::Paseto::V3_AUDIENCE)
        otto.add_auth_strategy('pasetoauth', PasetoAuthStrategy.new(audience: audience))
      end

      # Registers a refusing stand-in for each account strategy an app's
      # routes name, for a boot with accounts off (#4971) or the API off
      #
      # Use it in an app that mixes account strategies with `noauth` in one
      # chain: Otto answers 401 for the whole chain when one name in it is
      # not registered. Do not register `noauth` under those names instead,
      # which would open the routes that require an account.
      #
      # @param otto [Otto] Otto router instance
      # @param names [Array<String>] the strategy names the routes declare
      # @param reason [String] what the refusal tells the client
      # @see DisabledAuthStrategy
      def register_disabled_auth(otto, *names, reason: DisabledAuthStrategy::FAILURE_REASON)
        names.each { |name| otto.add_auth_strategy(name, DisabledAuthStrategy.new(reason: reason)) }
      end

      # Check if development basic auth is enabled
      #
      # Checks config first, falls back to DEV_BASIC_AUTH env var.
      # Config example: `devbasicauth: <%= ENV['DEV_BASIC_AUTH'] == 'true' %>`
      #
      # @return [Boolean] true if enabled via config or env var
      def dev_basic_auth_enabled?
        # Config takes precedence (supports ERB: <%= ENV['DEV_BASIC_AUTH'] == 'true' %>)
        config_value = OT.conf&.get('development.devbasicauth', nil)
        return config_value == true if [true, false].include?(config_value)

        # Fallback to env var directly
        ENV['DEV_BASIC_AUTH'] == 'true'
      end

      # Registers development-only Basic Auth strategy (opt-in, non-production only)
      #
      # Auto-provisions ephemeral dev users with dev_* prefixed credentials.
      # Users expire after 20 hours. BLOCKED in production environments.
      #
      # Normally called automatically by register_basic_auth when config is set.
      # Can also be called directly for explicit registration.
      #
      # @param otto [Otto] Otto router instance
      # @raise [SecurityError] if called in production
      # @see DevBasicAuthStrategy
      # @see https://github.com/onetimesecret/onetimesecret/issues/2735
      def register_dev_basic_auth(otto)
        DevBasicAuthStrategy.production_guard!
        otto.add_auth_strategy('devbasicauth', DevBasicAuthStrategy.new)
        OT.li "[auth_strategies] Registered devbasicauth (TTL: #{DevBasicAuthStrategy::DEV_CUSTOMER_TTL / 3600}h)"
      end

      # Check if development session auth is enabled
      #
      # Checks config first, falls back to DEV_SESSION_AUTH env var.
      # Config example: `devsessionauth: <%= ENV['DEV_SESSION_AUTH'] == 'true' %>`
      #
      # @return [Boolean] true if enabled via config or env var
      def dev_session_auth_enabled?
        # Config takes precedence (supports ERB: <%= ENV['DEV_SESSION_AUTH'] == 'true' %>)
        config_value = OT.conf&.get('development.devsessionauth', nil)
        return config_value if [true, false].include?(config_value)

        # Fallback to env var directly
        ENV['DEV_SESSION_AUTH'] == 'true'
      end

      # Registers development-only Session Auth strategy (opt-in, non-production only)
      #
      # Validates that authenticated sessions belong to dev_* users.
      # BLOCKED in production environments.
      #
      # @param otto [Otto] Otto router instance
      # @raise [SecurityError] if called in production
      # @see DevSessionAuthStrategy
      # @see https://github.com/onetimesecret/onetimesecret/issues/2735
      def register_dev_session_auth(otto)
        DevSessionAuthStrategy.production_guard!
        otto.add_auth_strategy('devsessionauth', DevSessionAuthStrategy.new)
        OT.li '[auth_strategies] Registered devsessionauth'
      end
    end
  end
end
