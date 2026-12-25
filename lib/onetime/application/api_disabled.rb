# lib/onetime/application/api_disabled.rb
#
# frozen_string_literal: true

require 'json'
require 'rack'

require_relative '../logger_methods'

module Onetime
  module Application
    # Answers every request under /api while site.interface.api.enabled is
    # false (API_ENABLED=false).
    #
    # Registry mounts one instance at /api in place of the API applications.
    # They are not built, so a refused request reaches no session,
    # authentication, routing or logic code: it can neither read nor write a
    # record. The answer is the same for each method, OPTIONS included, and
    # for each credential.
    #
    # It is a mount, not a path check in front of the mounts, so Rack::URLMap
    # decides which paths are under /api for it as for the applications it
    # stands in for (repeated slashes, the segment boundary that keeps
    # /apiculture out), and MountBoundaryGuard refuses a spelling such as
    # /api%2fv2/status, which selects one mount raw and another normalized.
    #
    # An API application added later is covered without a change here. Only
    # INTERNAL_PREFIX is left out: those services have their own controls
    # (features.domains.acme.enabled) and admit only direct local calls.
    class ApiDisabled
      include Onetime::LoggerMethods

      LOCATION        = '/api'
      INTERNAL_PREFIX = '/api/internal/'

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

        # @param location [String] a mount location
        # @return [Boolean] whether the switch takes this mount out of service
        def covers?(location)
          "#{location}/".start_with?("#{LOCATION}/") && !location.start_with?(INTERNAL_PREFIX)
        end

        # @param mounts [Hash{String => Object}] location => application
        # @return [Hash] the mounts to serve under the current configuration
        def apply(mounts)
          return mounts unless active?

          mounts.reject { |location, _app| covers?(location) }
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
