# lib/onetime/application/mount_boundary_guard.rb
#
# frozen_string_literal: true

require 'rack'
require 'rack/protection'
require 'otto'

require_relative '../logger_methods'

module Onetime
  module Application
    # Refuses a request whose path, once normalized, selects a different
    # mounted application than the raw path does.
    #
    # Rack::URLMap selects the application by matching each mount prefix
    # against the raw PATH_INFO. The application it selects normalizes the
    # path again before routing: Rack::Protection::PathTraversal decodes %2e,
    # %2f and %5c, folds backslashes and resolves dot segments, and Otto
    # routes on Otto::Utils.normalize_path, which unescapes the whole path and
    # drops invalid UTF-8. So a path can miss a mount in URLMap and still be
    # routed as if it were under that mount by the application at /:
    # /auth%2flogin, /./auth/login and /%61uth/login all miss Auth::Application
    # at /auth and reach Core::Application at / as /auth/login.
    #
    # This guard wraps the URLMap. It normalizes the raw path both ways, and
    # both ways again on the result, up to MAX_ROUNDS, and asks which mount
    # each form selects. If any form selects a different mount than the raw
    # path, the request is answered 400 and no application runs. A path whose
    # encoded slashes or dot segments stay inside the mount the raw path
    # selects passes unchanged, so path parameters that carry an encoded
    # slash are unaffected.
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

      # Rounds of normalization applied to the forms found so far. Each round
      # applies both normalizations to every new form; the forms stop changing
      # after one or two rounds for any path a browser sends.
      MAX_ROUNDS = 3

      BODY = 'Bad Request'

      # @param app [#call] the Rack::URLMap this guard fronts
      # @param locations [Array<String>] the URLMap's mount locations
      def initialize(app, locations)
        @app            = app
        @probe          = Rack::URLMap.new(locations.to_h { |location| [location, ->(_env) { location }] })
        @path_traversal = Rack::Protection::PathTraversal.new(nil)
      end

      def call(env)
        raw   = env[Rack::PATH_INFO].to_s.b
        forms = normalized_forms(raw)
        return @app.call(env) if forms.empty?

        selected = mount_for(env, raw)
        crossed  = forms.find { |form| mount_for(env, form) != selected }
        return @app.call(env) if crossed.nil?

        refuse(env, selected, mount_for(env, crossed))
      end

      private

      # Every form the raw path takes under the two normalizations, applied in
      # either order and repeated, other than the raw path itself. Compared as
      # binary strings so a form that differs only in encoding tag counts as
      # the same path.
      def normalized_forms(raw)
        seen     = [raw]
        frontier = [raw]

        MAX_ROUNDS.times do
          frontier = frontier.flat_map { |path| [path_traversal_form(path), otto_form(path)] }.uniq - seen
          break if frontier.empty?

          seen.concat(frontier)
        end

        seen.drop(1)
      end

      # The path Rack::Protection::PathTraversal hands the application. It
      # leaves an empty path alone, as its #call does.
      def path_traversal_form(path)
        return path if path.empty?

        @path_traversal.cleanup(path).b
      end

      # The path Otto's router matches. normalize_path never raises; it
      # returns '' for the root, which URLMap selects like '/'.
      def otto_form(path)
        Otto::Utils.normalize_path(path).b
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
      def refuse(env, raw_mount, normalized_mount)
        http_logger.info 'Request refused: normalized path selects another mount',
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
