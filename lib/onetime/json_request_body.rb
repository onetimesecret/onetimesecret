# lib/onetime/json_request_body.rb
#
# frozen_string_literal: true

require 'strscan'
require 'familia'

module Onetime
  # Parses the JSON body of a request, with a limit on how deep it nests.
  #
  # Familia::JsonSerializer (Oj) accepts any depth, and has no option for a
  # limit. Two costs grow with depth times size: Oj goes through its whole stack
  # each time that grows, and Array#to_s, which code all over the application
  # calls on a request parameter, copies the text of each inner array into the
  # outer one. So the depth is checked on the text, before Oj reads it.
  #
  # Used where the middleware stack parses a body: Rack::Parser
  # (Application::MiddlewareStack) and Middleware::ValidateAPIParams.
  # Auth::Routes::JsonBody reads the body again with JSON.parse and gives that
  # the same limit.
  module JsonRequestBody
    # Levels of arrays and objects, the outermost one included.
    # The same number as Rack's default for form and query parameters
    # (Rack::Utils.param_depth_limit).
    MAX_NESTING = 32

    # What the depth check has to stop at. Brackets inside a string or a comment
    # do not nest, and Oj accepts comments. These patterns end a string and a
    # comment where Oj does: a check that skipped more text than Oj does would
    # miss levels. Possessive, so an unterminated one costs one pass.
    MARK          = %r{[\[\]\{\}"/]}n
    STRING_REST   = /[^"\\]*+(?:\\.[^"\\]*+)*+"?/mn
    LINE_COMMENT  = %r{/[^\n\r\f\0]*+}n
    BLOCK_COMMENT = %r{\*(?:[^*]|\*(?!/))*+(?:\*/)?}mn
    private_constant :MARK, :STRING_REST, :LINE_COMMENT, :BLOCK_COMMENT

    class << self
      # @param body [String, nil]
      # @return [Object, nil] nil for an empty body
      # @raise [Familia::SerializerError] when the body is not JSON or nests
      #   too deep. The message never quotes the body.
      def parse(body)
        raise Familia::SerializerError, "JSON nests deeper than #{MAX_NESTING} levels" if body && too_deep?(body)

        Familia::JsonSerializer.parse(body)
      end

      private

      # Reads the text once, and no further than the first level too many.
      def too_deep?(body)
        bytes   = body.b
        scanner = StringScanner.new(bytes)
        depth   = 0
        while scanner.skip_until(MARK)
          case bytes.getbyte(scanner.pos - 1)
          when 0x5B, 0x7B # [ {
            depth += 1
            return true if depth > MAX_NESTING
          when 0x5D, 0x7D # ] }
            depth -= 1
          when 0x22 # "
            scanner.skip(STRING_REST)
          else # /
            scanner.skip(LINE_COMMENT) || scanner.skip(BLOCK_COMMENT)
          end
        end
        false
      end
    end
  end
end
