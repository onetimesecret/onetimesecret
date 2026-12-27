# frozen_string_literal: true

require 'json'
require 'rack'
require 'familia/json_serializer'

module Onetime
  module Middleware
    # Runs at the existing multipart boundary, before locale/session consumers
    # and Rack::Parser (whose default parse-error response is an empty 400).
    # Keep the rescue around parsing only: downstream failures are not input errors.
    #
    # The query check covers every route. Otto::Locale::Middleware reads the
    # query on each request, above the request logger and the error handling,
    # so an unparseable query that reaches it leaves the stack as an exception
    # and the server's own error line prints the raw request line. That line
    # can carry a reset or verification key, or API v1 query parameters.
    #
    # The body checks cover API_PATH only. The other mounts keep their own
    # answers for a malformed body.
    class ValidateAPIParams
      API_PATH = %r{\A/api/(?:v2|v3|incoming)(?:/|\z)}

      def self.api_request?(env)
        "#{env['SCRIPT_NAME']}#{env['PATH_INFO']}".match?(API_PATH)
      end

      def self.bad_request(env, message)
        body = env['REQUEST_METHOD'] == 'HEAD' ? [] : [JSON.generate(message: message)]
        [400, { 'content-type' => 'application/json', 'cache-control' => 'private, no-store' }, body]
      end

      def initialize(app)
        @app = app
      end

      def call(env)
        request = Rack::Request.new(env)
        begin
          request.GET
        rescue Rack::BadRequest
          return self.class.bad_request(env, 'Invalid query parameters')
        end

        return @app.call(env) unless self.class.api_request?(env)

        case request.media_type
        when 'application/json'
          # Validate without changing Rack::Parser's coercion or merge behavior.
          # Rewind even on failure; the existing parser remains the body consumer.
          input = env['rack.input']
          if input
            begin
              Familia::JsonSerializer.parse(input.read)
            rescue Familia::SerializerError
              return self.class.bad_request(env, 'Invalid JSON request body')
            ensure
              input.rewind if input.respond_to?(:rewind)
            end
          end
        when 'application/x-www-form-urlencoded', nil
          # Rack also parses POST bodies without a Content-Type as form data.
          begin
            request.POST
          rescue Rack::BadRequest
            return self.class.bad_request(env, 'Invalid form parameters')
          ensure
            input = env['rack.input']
            input.rewind if input.respond_to?(:rewind)
          end
        end

        @app.call(env)
      end
    end
  end
end
