# frozen_string_literal: true

module Onetime
  module Middleware
    # Each caller decides which paths can serve a page. On those paths
    # require an explicit preference for HTML. Ties and wildcards keep JSON.
    module ErrorResponseFormat
      # Quoted parameter values can contain commas, semicolons and escaped
      # quotes. Hide their contents before splitting the header.
      QUOTED_STRING = /"(?:[^"\\]|\\.)*"/

      def self.prefers_html?(accept)
        # These errors are served before the application handles bad encodings.
        ranges = accept.to_s.b.gsub(QUOTED_STRING, '""').split(',')
        quality(ranges, 'text/html') > quality(ranges, 'application/json')
      end

      def self.quality(ranges, type)
        qualities = ranges.filter_map do |range|
          name, *params = range.split(';').map(&:strip)
          next unless name&.casecmp?(type)

          quality = params.find { |param| param.match?(/\Aq\s*=/i) }
          quality ? quality.split('=', 2).last.to_f : 1.0
        end
        qualities.max || 0.0
      end
      private_class_method :quality
    end
  end
end
