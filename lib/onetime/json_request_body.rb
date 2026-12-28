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

    # Where the check stops: a bracket, or the start of a string or comment.
    # Brackets inside a string or comment do not nest, and Oj accepts comments.
    # Both have to end where Oj ends them: a check that skipped more text than
    # Oj does would miss levels. One character per pattern, because a repeated
    # group makes the regexp engine keep a stack entry for each step.
    MARK              = %r{[\[\]\{\}"/]}n
    STRING_STOP       = /["\\]/n
    LINE_COMMENT_END  = /[\n\r\f\0]/n
    BLOCK_COMMENT_END = %r{\*/}n
    private_constant :MARK, :STRING_STOP, :LINE_COMMENT_END, :BLOCK_COMMENT_END

    class << self
      # @param body [String, nil]
      # @return [Object, nil] nil for an empty body
      # @raise [Familia::SerializerError] when the body is not JSON or nests
      #   too deep. The message never quotes the body.
      def parse(body)
        check(body.b) if body

        Familia::JsonSerializer.parse(body)
      end

      private

      # Reads the text once, and no further than the first level too many.
      def check(bytes)
        scanner = StringScanner.new(bytes)
        depth   = 0
        while scanner.skip_until(MARK)
          case bytes.getbyte(scanner.pos - 1)
          when 0x5B, 0x7B # [ {
            depth += 1
            raise Familia::SerializerError, "JSON nests deeper than #{MAX_NESTING} levels" if depth > MAX_NESTING
          when 0x5D, 0x7D # ] }
            depth -= 1
          when 0x22 # "
            skip_string(scanner, bytes)
          else # /
            skip_comment(scanner)
          end
        end
      end

      def skip_string(scanner, bytes)
        while scanner.skip_until(STRING_STOP)
          return if bytes.getbyte(scanner.pos - 1) == 0x22

          scanner.getch # the escaped character
        end
        scanner.terminate
      end

      # Oj refuses a slash that starts no comment too, but reads on, and each
      # such slash costs it another pass over the text before it.
      def skip_comment(scanner)
        case scanner.getch
        when '/' then scanner.skip_until(LINE_COMMENT_END) || scanner.terminate
        when '*' then scanner.skip_until(BLOCK_COMMENT_END) || scanner.terminate
        else raise Familia::SerializerError, 'JSON has a slash outside a string that starts no comment'
        end
      end
    end
  end
end
