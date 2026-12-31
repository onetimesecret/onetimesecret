# lib/middleware/session_debugger.rb
#
# frozen_string_literal: true

#
# Lightweight debugging middleware for session persistence issues
#
# Enable with:
#   DEBUG_SESSION=true bundle exec puma
#
# This middleware logs critical session information at key points to help
# diagnose authentication persistence problems:
# - Session ID continuity across requests
# - Cookie headers (Set-Cookie and Cookie)
# - Session data before and after request processing
# - Redis storage verification
#
require 'oj'
require_relative 'logging'

module Rack
  class SessionDebugger
    include Middleware::Logging

    def initialize(app)
      @app     = app
      @enabled = ENV['DEBUG_SESSION'].to_s.match?(/^(true|1|yes)$/i) # rubocop:disable ThreadSafety/RackMiddlewareInstanceVariable
    end

    def call(env)
      return @app.call(env) unless @enabled # rubocop:disable ThreadSafety/RackMiddlewareInstanceVariable

      # Wrap all debugging in error handling - never break the request
      begin
        debug_request(env)
      rescue StandardError => ex
        logger.error 'SessionDebugger failed',
          {
            error: ex.message,
            error_class: ex.class.name,
            backtrace: ex.backtrace.first(3),
            session_class: session.class.name,
          }
        # If debugging fails, still process the request
        @app.call(env)
      end
    end

    # Header names whose values carry credentials or session tokens and must
    # never reach the logs. Rack 3 downcases header names; match
    # case-insensitively anyway for legacy/request-side shapes.
    REDACTED_HEADERS = %w[set-cookie cookie authorization].freeze

    private

    # Returns a redacted copy for logging; never mutates the real headers.
    def redact_headers(headers)
      headers.to_h.each_with_object({}) do |(key, value), acc|
        acc[key] = if REDACTED_HEADERS.include?(key.to_s.downcase)
          '[REDACTED]'
        else
          # A Location header can carry a link key in its path.
          Onetime::Application::LogPathRedaction.redact_header(value)
        end
      end
    end

    def debug_request(env)
      # Capture request info
      method = env['REQUEST_METHOD']
      start  = Onetime.now_in_μs

      # Log incoming request
      logger.debug 'Session debug start',
        {
          method: method,
          path: Onetime::Application::RequestLogger.redacted_path(Rack::Request.new(env)),
          has_cookie: env['HTTP_COOKIE']&.include?('rack.session') || false,
        }

      # Get session before processing
      session_before    = env['rack.session']
      session_id_before = extract_session_id(session_before)

      log_session_state(session_before, session_id_before, 'before')
      verify_redis_state(session_id_before, 'before') if session_id_before

      # Process request
      status, headers, body = @app.call(env)

      # Get session after processing
      session_after    = env['rack.session']
      session_id_after = extract_session_id(session_after)

      log_session_state(session_after, session_id_after, 'after')

      # Check for session ID changes
      if session_id_before != session_id_after
        logger.warn 'Session ID changed',
          {
            before: session_id_before,
            after: session_id_after,
          }
      end

      # Log Set-Cookie header
      log_cookies(headers['set-cookie'])

      # Verify what's in Redis after
      verify_redis_state(session_id_after, 'after') if session_id_after

      # Log response info
      duration = Onetime.now_in_μs - start
      logger.debug 'Session debug complete',
        {
          status: status,
          duration: duration,
          response_headers: redact_headers(headers),
        }

      [status, headers, body]
    end

    def extract_session_id(session)
      return nil unless session

      if session.respond_to?(:id)
        id = session.id
        if id.respond_to?(:public_id)
          id.public_id
        elsif id.is_a?(String)
          id
        else
          id.to_s
        end
      end
    rescue StandardError => ex
      logger.error 'Failed to extract session ID', { error: ex.message }
      nil
    end

    def log_session_state(session, session_id, phase)
      if session.nil?
        logger.warn 'Session is nil', { phase: phase }
        return
      end

      # Extract authentication-related session data
      auth_keys = %w[
        authenticated authenticated_at authenticated_by
        external_id account_id role locale active_session_id
      ]

      auth_data = {}
      auth_keys.each do |key|
        value          = session[key]
        auth_data[key] = value if value
      end

      if session.key?('email')
        auth_data['email'] = OT::Utils.obscure_email(session['email'])
      end

      # Log session state
      begin
        logger.debug 'Session state',
          {
            phase: phase,
            session_class: session.class.name,
            session_id: session_id || 'NONE',
            total_keys: session.keys.size,
            all_keys: session.keys.join(', '),
            auth_data: auth_data,
          }

        logger.warn 'No auth data in session', { phase: phase } if auth_data.empty?
      rescue StandardError => ex
        logger.error 'Could not read session keys',
          {
            phase: phase,
            error: ex.message,
          }
      end
    end

    def verify_redis_state(session_id, phase)
      return unless defined?(Familia)

      begin
        dbclient = Familia.dbclient

        # Try common session key patterns
        key_patterns = [
          "session:#{session_id}",
          "onetime:session:#{session_id}",
          "rack:session:#{session_id}",
          session_id,
        ]

        key_patterns.each do |key|
          next unless dbclient.exists(key) > 0

          ttl  = dbclient.ttl(key)
          data = dbclient.get(key)

          # Parse session data (from our own Redis session store) as JSON.
          # We avoid Marshal.load here: it executes its object graph before
          # it can raise, so untrusted Redis bytes could trigger a gadget
          # chain on deserialization.
          parsed = begin
            JSON.parse(data)
          rescue StandardError
            data
          end

          logger.debug 'Redis session found',
            {
              phase: phase,
              key: key,
              ttl: ttl,
              data_size: data&.bytesize,
              parsed: parsed.is_a?(Hash),
            }

          return
        end

        # Not found in any pattern
        logger.warn 'Redis session missing',
          {
            phase: phase,
            session_id: session_id,
            searched_keys: key_patterns,
          }

        # List available session keys for debugging
        all_session_keys = dbclient.keys('*session*')
        if all_session_keys.any?
          logger.debug 'Available Redis session keys',
            {
              sample: all_session_keys.first(5),
              total: all_session_keys.size,
            }
        end
      rescue StandardError => ex
        logger.error 'Redis inspection failed',
          {
            phase: phase,
            error: ex.message,
          }
      end
    end

    def log_cookies(set_cookie)
      return logger.warn 'No Set-Cookie header' unless set_cookie

      cookies = [set_cookie].flatten
      cookies.each do |cookie|
        next unless cookie&.start_with?('rack.session')

        # Parse cookie attributes (skip first part which contains the value)
        parts              = cookie.split(';').map(&:strip)
        _cookie_name_value = parts[0] # Intentionally discarded to avoid logging session data
        attributes         = {}
        parts[1..].each do |part|
          if part.include?('=')
            key, value               = part.split('=', 2)
            attributes[key.downcase] = value
          else
            attributes[part.downcase] = true
          end
        end

        logger.debug 'Session cookie set', { attributes: attributes }

        # Check for common issues
        logger.warn 'Cookie missing HttpOnly' unless attributes['httponly']
        logger.warn 'Cookie missing SameSite' unless attributes['samesite']
      end
    end
  end
end
