# lib/onetime/json_request_body.rb
#
# frozen_string_literal: true

require 'familia'

module Onetime
  # Parses the JSON body of a request, with a limit on how deep it nests.
  #
  # Familia::JsonSerializer (Oj) accepts any depth. Code all over the
  # application calls #to_s on a request parameter, and Array#to_s copies the
  # text of each inner array into the outer one, so the work is body size times
  # depth: one small, deeply nested value can keep a web thread busy for
  # seconds. The limit keeps that work in proportion to the size of the body.
  #
  # Every parser of a request body uses it: Rack::Parser
  # (Application::MiddlewareStack), Middleware::ValidateAPIParams and
  # Auth::Routes::JsonBody.
  module JsonRequestBody
    # Levels of arrays and objects, the outermost one included.
    # The same number as Rack's default for form and query parameters
    # (Rack::Utils.param_depth_limit).
    MAX_NESTING = 32

    class << self
      # @param body [String]
      # @return [Object, nil] nil for an empty body
      # @raise [Familia::SerializerError] when the body is not JSON or nests
      #   too deep. The message never quotes the body.
      def parse(body)
        parsed = Familia::JsonSerializer.parse(body)
        raise Familia::SerializerError, "JSON nests deeper than #{MAX_NESTING} levels" if deeper_than?(parsed, MAX_NESTING)

        parsed
      end

      private

      # Recursion ends at the limit, whatever the depth of the value.
      def deeper_than?(value, levels)
        children = case value
                   when Hash then value.values
                   when Array then value
                   else return false
                   end
        return true if levels.zero?

        children.any? { |child| deeper_than?(child, levels - 1) }
      end
    end
  end
end
