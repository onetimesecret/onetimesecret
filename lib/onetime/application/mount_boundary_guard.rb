# lib/onetime/application/mount_boundary_guard.rb
#
# frozen_string_literal: true

require 'rack'

require_relative '../logger_methods'
require_relative 'path_forms'

module Onetime
  module Application
    # Refuses a request whose path, once normalized, selects a different
    # mounted application than the raw path does.
    #
    # Rack::URLMap selects the application by matching each mount prefix
    # against the raw PATH_INFO. The application it selects normalizes the
    # path again before routing (Rack::UTF8Sanitizer,
    # Rack::Protection::PathTraversal, Otto::Utils.normalize_path; see
    # PathForms). So a path can miss a mount in URLMap and still be routed as
    # if it were under that mount by the application at /: /auth%2flogin,
    # /./auth/login, /%61uth/login, /au%00th/login and /auth%%32%66login all
    # miss Auth::Application at /auth and reach Core::Application at / as
    # /auth/login.
    #
    # This guard wraps the URLMap. It asks which mount each form of the raw
    # path (PathForms.forms) selects. If any form selects a different mount
    # than the raw path, the request is answered 400 and no application runs.
    # A path whose encoded slashes or dot segments stay inside the mount the
    # raw path selects passes unchanged, so path parameters that carry an
    # encoded slash are unaffected.
    #
    # Mount selection uses a second Rack::URLMap over the same locations, whose
    # entries return their own location, so it follows Rack's matching rules
    # (slash squeezing, the rest-starts-with-slash check, host entries)
    # instead of a copy of them.
    #
    # 400, not 404: the raw and normalized forms of the path name different
    # applications, so the request does not identify one resource. The
    # application never emits such a path in a link or a redirect.
    class MountBoundaryGuard
      include Onetime::LoggerMethods

      BODY = 'Bad Request'

      # @param app [#call] the Rack::URLMap this guard fronts
      # @param locations [Array<String>] the URLMap's mount locations
      def initialize(app, locations)
        @app   = app
        @probe = Rack::URLMap.new(locations.to_h { |location| [location, ->(_env) { location }] })
      end

      def call(env)
        raw   = env[Rack::PATH_INFO].to_s.b
        forms = normalized_forms(env, raw)
        return refuse(env, nil, nil, reason: 'path cannot be normalized') if forms.nil?
        return @app.call(env) if forms.empty?

        selected = mount_for(env, raw)
        crossed  = forms.find { |form| mount_for(env, form) != selected }
        return @app.call(env) if crossed.nil?

        refuse(env, selected, mount_for(env, crossed))
      end

      private

      # The forms of +raw+ after the raw path itself, or nil when PathForms
      # cannot judge it (too long, too many rounds, over budget, or a
      # normalizer error). A path that cannot be judged is refused: passing
      # it would hand the applications a spelling no check has seen.
      def normalized_forms(env, raw)
        PathForms.forms_in(env, raw).drop(1)
      rescue PathForms::TooComplex => ex
        http_logger.info 'Path normalization refused', { reason: ex.message, bytes: raw.bytesize }
        nil
      rescue StandardError => ex
        # A normalizer that raises refuses every request that reaches it, so
        # this is logged as an error with the message.
        http_logger.error 'Path normalization failed', { error: ex.class.name, message: ex.message }
        nil
      end

      # The location of the mount URLMap selects for +path+ on this request's
      # host, or nil when no mount matches.
      def mount_for(env, path)
        selected = @probe.call(
          Rack::PATH_INFO => path,
          Rack::SCRIPT_NAME => env[Rack::SCRIPT_NAME].to_s,
          Rack::HTTP_HOST => env[Rack::HTTP_HOST],
          Rack::SERVER_NAME => env[Rack::SERVER_NAME],
          Rack::SERVER_PORT => env[Rack::SERVER_PORT],
        )
        selected.is_a?(String) ? selected : nil
      end

      # Logs the two mounts, not the path: a path can carry a secret key or
      # a token.
      def refuse(env, raw_mount, normalized_mount, reason: 'normalized path selects another mount')
        http_logger.info "Request refused: #{reason}",
          {
            method: env[Rack::REQUEST_METHOD],
            raw_mount: raw_mount,
            normalized_mount: normalized_mount,
          }

        [
          400,
          {
            'content-type' => 'text/plain; charset=utf-8',
            'content-length' => BODY.bytesize.to_s,
            'cache-control' => 'no-store',
          },
          [BODY],
        ]
      end
    end
  end
end
