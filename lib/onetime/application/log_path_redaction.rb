# lib/onetime/application/log_path_redaction.rb
#
# frozen_string_literal: true

require 'rack/utils'
require_relative 'request_logger'

module Onetime
  module Application
    # SemanticLogger filter that redacts capability and account-token path
    # segments from a log event before any appender sees it.
    #
    # Installed on the Otto logger (SetupLoggers#configure_external_loggers).
    # Otto writes its own request-context lines ("Expected error in request",
    # "Auth strategy result", route matching) with the raw PATH_INFO, and the
    # app cannot change what the gem passes. SemanticLogger's level methods
    # take an optional payload, so Otto's structured_log falls back to one
    # formatted string ("[Otto] message -- {path: ...}"), which is why the
    # message text is rewritten as well as any :path in the payload.
    #
    # The filter returns true for every event: it rewrites, never drops.
    module LogPathRedaction
      # A path-like run inside a log message, URLs included: starts at a '/',
      # stops at whitespace, a quote, a comma, a closing bracket or a query.
      PATH_IN_TEXT = %r{/[^\s"',)\]\}?#]+}

      # A header value that is an address: an absolute path or a URL.
      ADDRESS = %r{\A\s*(?:/|[a-z][a-z0-9+.-]*://)}i

      PAYLOAD_PATH_KEYS = %i[path path_info uri request_path request_uri].freeze

      module_function

      def call(log)
        log.message = redact_text(log.message) if log.message.is_a?(String)
        log.payload = redact_payload(log.payload) if log.payload.is_a?(Hash)
        true
      rescue StandardError
        # A logging filter must never raise into the caller. Drop the
        # free text rather than risk writing it unredacted.
        log.message = '[REDACTED]'
        log.payload = nil
        true
      end

      def redact_text(text)
        return text unless text.include?('/')

        text.gsub(PATH_IN_TEXT) { |path| RequestLogger.redact_path(path) }
      end

      # For a header value that a caller writes to a log line itself. A value
      # that is an address also loses its query, which can carry a key or
      # another address. Text that cannot be read (invalid bytes) is replaced
      # whole, so the caller never has to handle an error for a log line.
      def redact_header(value)
        return value unless value.is_a?(String)

        value = value.sub(/\?.*\z/m, '?[REDACTED]') if value.match?(ADDRESS)
        redact_text(value)
      rescue StandardError
        '[REDACTED]'
      end

      def redact_payload(payload)
        method = payload[:method] || payload['method']
        payload.to_h do |key, value|
          if value.is_a?(String) && PAYLOAD_PATH_KEYS.include?(key.to_sym)
            [key, RequestLogger.redact_path(value, method)]
          elsif value.is_a?(String) && %i[error message].include?(key.to_sym)
            [key, redact_text(value)]
          else
            [key, value]
          end
        end
      end
    end
  end
end
