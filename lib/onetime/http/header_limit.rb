# lib/onetime/http/header_limit.rb
#
# frozen_string_literal: true

require 'net/http'

module Onetime
  module Http
    # A byte limit on the parts of an HTTP response that Net::HTTP reads line
    # by line: the status line, the headers, any 1xx responses ahead of the
    # real one, and the chunk-size and trailer lines of a chunked body.
    #
    # Net::HTTP has no limit of its own there. It buffers a line until it sees
    # a newline and collects headers until it sees a blank line, all before it
    # yields the response, so a cap on the streamed body starts too late to
    # stop a server that never ends the status line.
    #
    #   http = Net::HTTP.new(host, port, nil)
    #   Onetime::Http::HeaderLimit.apply(http) # before it connects
    #
    # The limit counts all lines together until body data is read, so many
    # small chunks do not add up to it. It is checked before each socket read,
    # so at most MAX_BYTES plus one Net::BufferedIO read (16 KiB) is buffered.
    # Body bytes are not counted: callers cap those as they stream them.
    #
    # Net::HTTP#on_connect and Net::BufferedIO#readuntil/#read/#rbuf_fill
    # are not documented API. spec/unit/onetime/http/header_limit_spec.rb runs against
    # a real socket, so a gem update that renames one fails there.
    module HeaderLimit
      # Far more than a discovery document, IdP metadata or an icon comes with.
      MAX_BYTES = 64 * 1024

      # Deliberately neither a Timeout::Error nor an IOError: Net::HTTP repeats
      # a GET after those.
      class Exceeded < StandardError
        def initialize(msg = "response status line and headers exceed #{MAX_BYTES} bytes")
          super
        end
      end

      # @param http [Net::HTTP] a connection that is not started yet
      # @return [Net::HTTP] the same object
      def self.apply(http)
        http.extend(Connection)
      end

      # Extends the socket of each connection the Net::HTTP instance opens.
      module Connection
        private

        def on_connect
          super
          @socket.extend(LineReads)
        end
      end

      # Extends one Net::BufferedIO.
      module LineReads
        def readuntil(...)
          @reading_line = true
          line          = super
          @line_bytes   = line_bytes + line.bytesize
          raise Exceeded if @line_bytes > MAX_BYTES

          line
        ensure
          @reading_line = false
        end

        # Net::HTTP calls this for body data only.
        def read(...)
          @line_bytes = 0
          super
        end

        private

        # While a line is being read, the buffer has only that unfinished line.
        def rbuf_fill
          raise Exceeded if @reading_line && line_bytes + rbuf_size > MAX_BYTES

          super
        end

        def line_bytes
          @line_bytes ||= 0
        end
      end
    end
  end
end
