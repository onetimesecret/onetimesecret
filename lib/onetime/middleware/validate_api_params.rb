# frozen_string_literal: true

require 'json'
require 'rack'

require_relative '../json_request_body'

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
    # The checks of a body with a declared type cover API_PATH only. The
    # other mounts keep their own answers for those.
    #
    # A POST body with no Content-Type is checked on every route. Rack parses
    # it as form data and no mount answers a parse error of it: unchecked, it
    # leaves the stack as an unparseable query does, with the same request
    # line.
    class ValidateAPIParams
      API_PATH = %r{\A/api/(?:v2|v3|incoming)(?:/|\z)}

      # /api itself and every path under it, of each API version. The answer
      # there is JSON for every client.
      ANY_API_PATH = %r{\A/api(?:/|\z)}

      # The text of the page for a message. A message with no entry here gets
      # BODY_TEXT: the form check of this class and JsonNumberRange answer
      # with such a message.
      HTML_TEXT = {
        'Invalid query parameters' =>
          'The address of this page is not complete or has an error. ' \
          'If you followed a link, copy the full link and try again.',
      }.freeze
      BODY_TEXT = 'The data of this request has an error. Go back and try again.'

      # The application sets the security headers of its pages further down
      # the stack, so the page sets its own. Its address can contain a key:
      # the browser must not send that address on as a referrer. The page has
      # no form, so no-referrer is safe here (ADR-049 keeps that value away
      # from a page that starts a native form POST). img-src lets the browser
      # get the site icon; the page loads nothing else.
      HTML_HEADERS = {
        'content-type' => 'text/html; charset=utf-8',
        'cache-control' => 'private, no-store',
        'content-security-policy' =>
          "default-src 'none'; img-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
        'referrer-policy' => 'no-referrer',
        'x-content-type-options' => 'nosniff',
      }.freeze

      def self.api_request?(env)
        "#{env['SCRIPT_NAME']}#{env['PATH_INFO']}".match?(API_PATH)
      end

      # A request outside /api/ that prefers text/html to application/json
      # gets a page: that is a page navigation of a browser. Every other
      # client gets the JSON answer. The page is static: it repeats no part
      # of the request.
      def self.bad_request(env, message)
        html    = html_request?(env)
        headers = html ? HTML_HEADERS.dup : { 'content-type' => 'application/json', 'cache-control' => 'private, no-store' }
        content = html ? html_body(message) : JSON.generate(message: message)
        body    = env['REQUEST_METHOD'] == 'HEAD' ? [] : [content]
        [400, headers, body]
      end

      def self.html_request?(env)
        return false if "#{env['SCRIPT_NAME']}#{env['PATH_INFO']}".match?(ANY_API_PATH)

        accept_quality(env, 'text/html') > accept_quality(env, 'application/json')
      end

      # The quality that the Accept header gives to a media type that it
      # names: 0.0 when it does not name the type, or refuses it with q=0. A
      # wildcard range does not name a type. The header is read as bytes, so
      # a value that is not valid text cannot raise here.
      def self.accept_quality(env, type)
        qualities = env['HTTP_ACCEPT'].to_s.b.split(',').filter_map do |range|
          name, *params = range.split(';').map(&:strip)
          next unless name&.casecmp?(type)

          quality = params.find { |param| param.match?(/\Aq\s*=/i) }
          quality ? quality.split('=', 2).last.to_f : 1.0
        end
        qualities.max || 0.0
      end

      def self.html_body(message)
        <<~HTML
          <!DOCTYPE html>
          <html lang="en"><head><meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <meta name="robots" content="noindex">
          <title>Bad request</title></head>
          <body><h1>Bad request</h1>
          <p>#{HTML_TEXT.fetch(message, BODY_TEXT)}</p>
          <p><a href="/" rel="noreferrer">Go to the home page</a></p>
          </body></html>
        HTML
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

        return @app.call(env) unless self.class.api_request?(env) || implicit_form?(request)

        case request.media_type
        when 'application/json'
          # Validate without changing Rack::Parser's coercion or merge behavior.
          # Rewind even on failure; the existing parser remains the body consumer.
          input = env['rack.input']
          if input
            begin
              Onetime::JsonRequestBody.parse(input.read)
            rescue Familia::SerializerError
              return self.class.bad_request(env, 'Invalid JSON request body')
            ensure
              input.rewind if input.respond_to?(:rewind)
            end
          end
        when 'application/x-www-form-urlencoded', nil
          # Rack also parses POST bodies without a Content-Type as form data.
          # A name with bytes that are not valid UTF-8 can raise a plain
          # ArgumentError here: Rack gives that error a class of its own when
          # it parses a query, and not when it parses a body.
          begin
            request.POST
          rescue Rack::BadRequest, ArgumentError
            return self.class.bad_request(env, 'Invalid form parameters')
          ensure
            input = env['rack.input']
            input.rewind if input.respond_to?(:rewind)
          end
        end

        @app.call(env)
      end

      private

      # Rack reads the body of a POST with no Content-Type as form data.
      def implicit_form?(request)
        request.media_type.nil? && request.form_data?
      end
    end
  end
end
