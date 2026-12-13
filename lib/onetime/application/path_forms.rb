# lib/onetime/application/path_forms.rb
#
# frozen_string_literal: true

require 'rack'
require 'rack/protection'
require 'rack/utf8_sanitizer'
require 'otto'

module Onetime
  module Application
    # The forms a request path takes under the normalizations the mounted
    # applications apply before they route it.
    #
    # Rack::URLMap selects an application by the raw PATH_INFO, and checks
    # placed around or early in an application's stack read the path before
    # its normalizers have run. The application then routes on a different
    # string:
    #
    # - Rack::UTF8Sanitizer (sanitize_null_bytes: true, Middleware::Registry)
    #   decodes percent-encoded unreserved characters and drops NUL bytes, so
    #   /au%00th becomes /auth and /%%36%31uth becomes /%61uth.
    # - Rack::Protection::PathTraversal decodes %2e, %2f and %5c, folds
    #   backslashes and resolves dot segments, so /x/../health becomes /health.
    # - Otto routes on Otto::Utils.normalize_path, which unescapes the whole
    #   path and drops invalid UTF-8.
    #
    # The order the normalizations run in differs between stacks and each can
    # expose input for another, so .forms applies all of them to every form
    # found so far, in rounds, until no new form appears or MAX_ROUNDS is
    # reached. A check that must hold wherever the request is routed asks
    # whether every form passes (.all?) or whether any form is restricted
    # (.any?) instead of judging one spelling.
    module PathForms
      # Rounds of normalization applied to the forms found so far. The forms
      # stop changing after one or two rounds for any path a browser sends;
      # each extra round costs little because only new forms are processed.
      MAX_ROUNDS = 3

      PATH_TRAVERSAL = Rack::Protection::PathTraversal.new(nil)

      # Returns the PATH_INFO a middleware hands on, so a middleware's #call
      # gives its form of a path.
      PATH_ECHO = ->(env) { env[Rack::PATH_INFO] }

      # With and without NUL removal: the registry enables it, and a stack
      # that does not would keep the NUL.
      UTF8_SANITIZERS = [
        Rack::UTF8Sanitizer.new(PATH_ECHO, sanitize_null_bytes: true),
        Rack::UTF8Sanitizer.new(PATH_ECHO),
      ].freeze

      ENV_KEY = 'onetime.path_forms'

      extend self

      # @param path [String] a request path (PATH_INFO, or SCRIPT_NAME +
      #   PATH_INFO)
      # @return [Array<String>] binary strings, the raw path first, each form
      #   once
      def forms(path)
        raw      = path.to_s.b
        seen     = [raw]
        frontier = [raw]

        MAX_ROUNDS.times do
          frontier = frontier.flat_map { |form| normalizations(form) }.uniq - seen
          break if frontier.empty?

          seen.concat(frontier)
        end

        seen
      end

      # .forms, memoized in +env+ for the request so the guard and the checks
      # inside each application share one computation per distinct path.
      #
      # @param env [Hash] the Rack env
      # @param path [String]
      # @return [Array<String>]
      def forms_in(env, path)
        memo        = (env[ENV_KEY] ||= {})
        key         = path.to_s.b
        memo[key] ||= forms(key)
      end

      # Whether every form of +path+ satisfies the block: for an exemption,
      # which must not apply to a path that routes somewhere else.
      def all?(env, path, &)
        forms_in(env, path).all?(&)
      end

      # Whether any form of +path+ satisfies the block: for a restriction,
      # which must apply however the path is spelled.
      def any?(env, path, &)
        forms_in(env, path).any?(&)
      end

      def normalizations(path)
        [path_traversal_form(path), otto_form(path), *utf8_forms(path)]
      end

      # The path Rack::Protection::PathTraversal hands the application. It
      # leaves an empty path alone, as its #call does.
      def path_traversal_form(path)
        return path if path.empty?

        PATH_TRAVERSAL.cleanup(path).b
      end

      # The path Otto's router matches. normalize_path never raises; it
      # returns '' for the root.
      def otto_form(path)
        Otto::Utils.normalize_path(path).b
      end

      # The PATH_INFO Rack::UTF8Sanitizer hands the application, from its own
      # #call. Errors propagate: a form that silently dropped out would let
      # the spellings it produces through every check that relies on it.
      def utf8_forms(path)
        UTF8_SANITIZERS.map do |sanitizer|
          form = sanitizer.call(Rack::PATH_INFO => path.dup)
          raise TypeError, "UTF8Sanitizer returned #{form.class}, not a path" unless form.is_a?(String)

          form.b
        end
      end
    end
  end
end
