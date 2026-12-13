# lib/onetime/middleware/health_access_control.rb
#
# frozen_string_literal: true

require 'otto/utils'
require 'otto/env_keys'
require_relative '../utils/client_ip'
require_relative '../application/path_forms'

module Onetime
  module Middleware
    # HealthAccessControl - Restricts health endpoints to localhost/private networks
    #
    # Health check endpoints expose internal system status and should only be
    # accessible from trusted networks (localhost, private IP ranges).
    #
    # Paths covered (MOUNT-RELATIVE): /health and /health/*
    #
    # This middleware runs inside Rack::URLMap, once per mounted app, so
    # PATH_INFO here has the mount prefix stripped. In full auth mode the auth
    # app's health check is externally /auth/health but arrives as
    # SCRIPT_NAME='/auth' + PATH_INFO='/health' — covered by the /health
    # branch, not by any '/auth/health' literal. In simple/disabled modes the
    # auth app is unmounted, so /auth/health falls through to the core app
    # (PATH_INFO='/auth/health') where no route serves it: it passes this
    # middleware unmatched and 404s at the router, disclosing nothing.
    #
    # Matching is on every form of the path (Application::PathForms), as the
    # normalizers below this middleware and the Otto router turn it — see
    # health_endpoint?.
    #
    # Uses Otto::Privacy::IPPrivacy.private_or_localhost? which covers:
    # - RFC 1918 (10/8, 172.16/12, 192.168/16)
    # - IPv4/IPv6 loopback (127/8, ::1)
    # - IPv6 private ranges (fc00::/7, fe80::/10)
    #
    # Optionally allows extra CIDR ranges via HEALTH_TRUSTED_CIDR env var
    # (comma-separated, e.g. "100.64.0.0/10,10.96.0.0/12").
    # When unset, only RFC 1918 and loopback addresses are trusted.
    #
    class HealthAccessControl
      def initialize(app)
        @app          = app
        @logger       = Onetime.get_logger('HealthAccessControl')
        @extra_ranges = parse_trusted_cidrs(ENV.fetch('HEALTH_TRUSTED_CIDR', nil))
      end

      def call(env)
        path = env['PATH_INFO']

        return @app.call(env) unless health_endpoint?(path, env)

        # Not Rack::Request#ip: on the otto 2.13 no-client-IP path
        # (delano/otto#292) REMOTE_ADDR is left raw, so #ip would judge the
        # trusted proxy's private address instead of the unknown client. nil
        # there is denied.
        client_ip = Onetime::Utils::ClientIp.from_request(Rack::Request.new(env))

        unless trusted_ip?(client_ip) && !forwarded_for_unvouched_client?(env)
          @logger.warn 'Health endpoint access denied',
            {
              ip: client_ip,
              path: path,
              method: env['REQUEST_METHOD'],
            }

          return forbidden_response
        end

        @app.call(env)
      end

      # Headers a reverse proxy adds to say whom it forwards for.
      FORWARDING_ENV_KEYS = %w[HTTP_X_FORWARDED_FOR HTTP_FORWARDED HTTP_X_REAL_IP].freeze
      private_constant :FORWARDING_ENV_KEYS

      private

      # Whether the request was forwarded on behalf of a client this app
      # cannot identify (OTS-AUTHZ-health-gate-proxy-allow-all).
      #
      # With trusted_proxy disabled (the shipped default) the client IP is
      # REMOTE_ADDR. Behind a reverse proxy on a private or loopback address
      # that is the proxy for EVERY request, so the private-address check
      # above admits anyone on the internet the proxy forwards. A request
      # that carries a forwarding header and whose peer otto did not vouch
      # for (Otto::EnvKeys::VIA_TRUSTED_PROXY is written only when proxy
      # trust is configured, and is true only for a peer that passed it) is
      # therefore refused: its real client is unknown.
      #
      # Health checkers (Docker, Kubernetes probes, load balancer and Caddy
      # active checks) connect directly and send no forwarding header, so
      # they are unaffected. To reach /health through the proxy, configure
      # trusted_proxy: the resolved client is then the real one and is
      # judged on its own address.
      def forwarded_for_unvouched_client?(env)
        return false if env[Otto::EnvKeys::VIA_TRUSTED_PROXY] == true

        FORWARDING_ENV_KEYS.any? { |key| !env[key].to_s.strip.empty? }
      end

      def trusted_ip?(client_ip)
        Otto::Privacy::IPPrivacy.private_or_localhost?(client_ip) ||
          extra_range?(client_ip)
      rescue StandardError
        false
      end

      def extra_range?(client_ip)
        return false if client_ip.nil? || client_ip.empty?

        addr = IPAddr.new(client_ip)
        @extra_ranges.any? { |range| range.include?(addr) }
      rescue IPAddr::InvalidAddressError
        false
      end

      def parse_trusted_cidrs(value)
        return [] if value.nil? || value.strip.empty?

        value.split(',').filter_map do |cidr|
          IPAddr.new(cidr.strip)
        rescue IPAddr::InvalidAddressError
          @logger.warn "Invalid CIDR in HEALTH_TRUSTED_CIDR, skipping: #{cidr.strip}"
          nil
        end
      end

      # `path` is PATH_INFO, i.e. mount-relative (the URLMap prefix lives in
      # SCRIPT_NAME). So '/health' covers every app's health endpoint whatever
      # it is mounted under, including the auth app's external /auth/health in
      # full mode. No mounted app ROUTES a PATH_INFO of '/auth/health' (in
      # non-full modes the request reaches core unmatched and 404s at the
      # router), so a literal '/auth/health' branch would only gate a 404.
      #
      # Matches every form of the path (Application::PathForms): the stack
      # below this middleware and the Otto router serve `/health/`,
      # percent-encoded spellings like `/health%2Fadvanced` and dot-segment
      # spellings like `/x/../health/advanced` as health routes, so gating one
      # spelling would let the others through to the handler ungated.
      #
      # @param env [Hash] the Rack env, for the per-request memo of the forms
      #
      # A path PathForms cannot judge is treated as a health path, so the
      # failure restricts rather than opens. The mount guard refuses such a
      # path before any application runs; this covers a mount-relative suffix.
      def health_endpoint?(path, env = {})
        Onetime::Application::PathForms.any?(env, path) do |form|
          form == '/health' || form.start_with?('/health/')
        end
      rescue StandardError
        true
      end

      def forbidden_response
        [
          403,
          { 'Content-Type' => 'application/json' },
          [JSON.generate({ error: 'Health endpoints restricted to private networks' })],
        ]
      end
    end
  end
end
