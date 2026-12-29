# lib/onetime/middleware/request_body_limit.rb
#
# frozen_string_literal: true

require 'stringio'

module Onetime
  module Middleware
    # Refuse a request whose body exceeds a byte ceiling, before any parser
    # buffers or parses it.
    #
    # A declared Content-Length over the ceiling is refused outright. A request
    # that omits or blanks Content-Length (for example chunked transfer) has
    # its body read bounded to one byte past the ceiling, so an oversized
    # stream cannot be buffered in full by a later parser; the bounded body is
    # handed on as a rewound StringIO so no downstream consumer re-reads a
    # consumed stream.
    #
    # SAML callbacks are not seen here: SamlCallbackTransport::Boundary runs
    # earlier in the stack and empties the request body before this middleware.
    class RequestBodyLimit
      HEADERS = {
        'content-type' => 'text/plain',
        'cache-control' => 'no-store',
      }.freeze

      # Methods that may carry a request body. Some clients send a JSON body
      # with DELETE, so it is bounded too; a GET/HEAD/OPTIONS with no body does
      # no bounded read, so its rack.input is left untouched.
      BODY_METHODS = %w[POST PUT PATCH DELETE].freeze

      # Floor for the derived default ceiling: clears the largest legitimate
      # upload, a 2 MiB custom-domain image plus multipart overhead.
      DEFAULT_BODY_FLOOR = 4_194_304

      # Resolve the configured ceiling to a byte count for max_bytes. nil
      # (unset) derives a default from the secret size, with x6 headroom for
      # JSON's six-byte \uXXXX escapes; an Integer or integer string is used as
      # given, so a non-positive value disables the check (see #call); any
      # other value is ignored and the derived default is used.
      def self.resolve_max_bytes(configured, secret_max)
        default = [DEFAULT_BODY_FLOOR, (secret_max.to_i * 6) + 65_536].max
        case configured
        when nil         then default
        when Integer     then configured
        when /\A-?\d+\z/ then configured.to_i
        else default
        end
      end

      def initialize(app, max_bytes:)
        @app       = app
        @max_bytes = max_bytes.to_i
      end

      def call(env)
        return @app.call(env) unless @max_bytes.positive?

        declared = env['CONTENT_LENGTH'].to_s.strip
        declared = nil if declared.empty?
        return too_large if declared && declared.to_i > @max_bytes

        if declared.nil? && BODY_METHODS.include?(env['REQUEST_METHOD']) && (input = env['rack.input'])
          buffer = input.read(@max_bytes + 1) || ''
          return too_large if buffer.bytesize > @max_bytes

          env['rack.input'] = StringIO.new(buffer)
        end

        @app.call(env)
      end

      private

      def too_large
        [413, HEADERS.dup, ['Request body too large']]
      end
    end
  end
end
