# lib/onetime/middleware/json_number_range.rb
#
# frozen_string_literal: true

require 'bigdecimal'
require 'rack'

require_relative 'validate_api_params'

module Onetime
  module Middleware
    # Refuses a JSON body that has a number out of the range of a Float.
    #
    # JSON sets no limit on a number. The parser (Oj, through
    # Familia::JsonSerializer) returns one that is out of range as a BigDecimal,
    # as Float::INFINITY or as an Integer, and the code that reads the parameter
    # later cannot convert it safely: #to_i and #to_s on a very large number are
    # slow, and #to_i on Float::INFINITY raises FloatDomainError.
    #
    # No parameter has a use for such a number, so a request with a body of the
    # type application/json gets a 400 on every route. The check reads the parsed
    # values, not the text, so it sees what the application would see. It cannot
    # save the time that the parser takes.
    #
    # A very small number passes, because #to_i, #to_f and #to_s are fast on it.
    # Do not call #to_r or Time.at on a number from a request: they are not.
    #
    # Mounted directly below Rack::Parser and above everything that reads
    # parameters. Applications that parse the body again (Rack::JSONBodyParser
    # in API v1, v2 and the auth app) are further down, so they get no request
    # that was refused here. Otto also parses a body, with the json gem, when its
    # type only contains the text application/json. Rack::Parser skips those, so
    # this check does too: code that converts such a parameter has to refuse
    # Infinity itself (BaseSecretAction#scalar_param? in API v2).
    class JsonNumberRange
      PARSED_BODY = 'rack.parser.result'
      MEDIA_TYPE  = 'application/json'

      # Digits before the decimal point in Float::MAX. A BigDecimal is compared
      # by its exponent first, which costs nothing however large it is.
      MAX_EXPONENT = Float::MAX_10_EXP + 1

      # Float::MAX as an Integer. BigDecimal rounds a Float that it is compared
      # with, and then puts Float::MAX itself out of range.
      MAX = Float::MAX.to_i

      def initialize(app)
        @app = app
      end

      def call(env)
        if json?(env) && out_of_range?(env[PARSED_BODY])
          return ValidateAPIParams.bad_request(env, 'Invalid JSON request body')
        end

        @app.call(env)
      end

      private

      # Rack::Parser sets its result for form bodies too. Those have no numbers.
      def json?(env)
        env.key?(PARSED_BODY) && Rack::Request.new(env).media_type == MEDIA_TYPE
      end

      # Goes through the values with a list, not by recursion, so that the
      # depth of the body cannot exhaust the stack.
      def out_of_range?(body)
        pending = [body]
        until pending.empty?
          value = pending.pop
          case value
          when Hash    then pending.concat(value.values)
          when Array   then pending.concat(value)
          when Numeric then return true if too_large?(value)
          end
        end
        false
      end

      def too_large?(number)
        return true unless number.finite?
        return true if number.is_a?(BigDecimal) && number.exponent > MAX_EXPONENT

        number.abs > MAX
      end
    end
  end
end
