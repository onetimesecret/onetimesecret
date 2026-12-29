# lib/onetime/application/api_disabled.rb
#
# frozen_string_literal: true

require 'json'
require 'rack'

require_relative '../logger_methods'

module Onetime
  module Application
    # API access for scripts and integrations, turned off by
    # site.interface.api.enabled: false (API_ENABLED=false).
    #
    # The web UI keeps working. It is itself a client of /api/v3 and the
    # unversioned applications (account, domains, organizations, invite,
    # incoming, colonel), so those stay mounted. What goes away is what only a
    # non-browser client uses:
    #
    # - /api/v1 and /api/v2. Registry does not build them and mounts one
    #   instance of this class at each, which answers 404 to every request.
    # - API keys. AuthStrategies.register_basic_auth registers a refusing
    #   stand-in, so a key opens nothing on the routes that remain.
    # - Bearer tokens. PasetoAuthStrategy accepts none.
    # - New credentials. POST /api/account/apitoken and POST /api/v3/token
    #   raise Onetime::ApiAccessDisabled.
    #
    # This is not a browser check. The guest routes and the session routes that
    # serve the web UI answer any HTTP client that makes the same requests,
    # because nothing in a request proves that a browser sent it. To refuse
    # anonymous callers, see site.interface.api.guest_routes.
    #
    # It is a mount, not a path check in front of the mounts, so Rack::URLMap
    # decides which paths belong to it as for the applications it stands in for
    # (repeated slashes, the segment boundary), and MountBoundaryGuard refuses a
    # spelling such as /api%2fv2/status, which selects one mount raw and another
    # normalized.
    class ApiDisabled
      include Onetime::LoggerMethods

      # The applications that the web UI does not use.
      LOCATIONS = %w[/api/v1 /api/v2].freeze

      # ADR-013 shape, with a code as GuestRoutesDisabled has.
      BODY = JSON.generate(
        error: 'The API is disabled on this instance',
        error_type: 'ApiDisabled',
        code: 'API_DISABLED',
      ).freeze

      class << self
        # Same reading as the bootstrap payload (ConfigSerializer): only an
        # explicit false disables the API, so a config without the key keeps it.
        def active?
          Onetime.conf&.get('site.interface.api.enabled', nil) == false
        end

        # @param mounts [Hash{String => Object}] location => application
        # @return [Hash] the mounts to build under the current configuration
        def apply(mounts)
          return mounts unless active?

          mounts.except(*LOCATIONS)
        end
      end

      def call(env)
        # The method only: the path can carry a secret key or a token.
        http_logger.info 'API request refused: the API is disabled', { method: env[Rack::REQUEST_METHOD] }

        [
          404,
          {
            'content-type' => 'application/json; charset=utf-8',
            'content-length' => BODY.bytesize.to_s,
            'cache-control' => 'private, no-store',
            'x-content-type-options' => 'nosniff',
          },
          env[Rack::REQUEST_METHOD] == Rack::HEAD ? [] : [BODY],
        ]
      end
    end
  end
end
