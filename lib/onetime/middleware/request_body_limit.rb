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
