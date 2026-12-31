# apps/web/auth/lib/logging.rb
#
# frozen_string_literal: true

module Auth
  # Structured logging support for Rodauth authentication system with correlation IDs.
  #
  # Provides consistent logging patterns across all authentication hooks with support
  # for correlation IDs that track requests through multi-step authentication flows
  # (login → MFA → session sync).
  #
  # Usage in Rodauth hooks:
  #   auth.after_login do
  #     Auth::Logging.log_auth_event(
  #       :login_success,
  #       account_id: account_id,
  #       email: account[:email],
  #       correlation_id: session[:auth_correlation_id]
  #     )
  #   end
  #
  # Usage in Operations:
  #   class Auth::Operations::SyncSession
  #     def call
  #       Auth::Logging.log_operation(
  #         :session_sync_start,
  #         account_id: @account_id,
  #         correlation_id: @session[:auth_correlation_id]
  #       )
  #     end
  #   end
  #
  module Logging
    extend self

    # Generate a new correlation ID for tracking an authentication flow
    # @return [String] 12-character random hex string
    def generate_correlation_id
      SecureRandom.hex(6)
    end

    # Log an authentication event with consistent structure
    #
    # @param event [Symbol] Event identifier (e.g., :login_attempt, :login_success, :mfa_required)
    # @param level [Symbol] Log level (:debug, :info, :warn, :error)
    # @param log_metric [Boolean, Hash] If true, logs a metric with same event name and value=1.
    #   If Hash, uses provided metric options (value, unit, metric_name)
    # @param payload [Hash] Structured data to log
    # @option payload [String] :correlation_id Correlation ID for this auth flow
    # @option payload [Integer] :account_id Rodauth account ID
    # @option payload [String] :email User email (will be obscured)
    # @option payload [String] :ip IP address
    #
    # @example Basic event logging
    #   log_auth_event(:login_attempt, account_id: 123)
    #
    # @example Event with automatic metric
    #   log_auth_event(:login_success, account_id: 123, log_metric: true)
    #   # Logs event + metric with value=1, unit=:count
    #
    # @example Event with custom metric
    #   log_auth_event(:mfa_setup_failure,
    #     failure_reason: :invalid_password,
    #     log_metric: { value: 1, unit: :count }
    #   )
    #
    def log_auth_event(event, level: :info, log_metric: false, **payload)
      # Work with a copy to avoid modifying the original payload
      log_payload = payload.dup

      # Obscure email if present
      log_payload[:email] = OT::Utils.obscure_email(log_payload[:email]) if log_payload[:email]

      # Never the session id (#4461): it is the bearer credential, and a
      # logged one can be replayed as the cookie. Callers keep passing
      # `session_id:`; the line carries `session_handle`, the keyed digest the
      # session-store lines and the colonel session view use. Done here, like
      # the email above, so a new call site cannot forget.
      redact_session_id!(log_payload)

      # Never a live link key either: on /sso-link-confirm/:token and
      # /link-sso/:token the path is the credential.
      redact_paths!(log_payload)

      # Ensure correlation_id is present in payload for visibility
      log_payload[:correlation_id] ||= 'none'

      # e.g. Onetime.auth_logger.info "[login_success]" {...}
      logger.public_send(level, "[#{event}]", log_payload)

      # Optionally log metric alongside event
      return unless log_metric

      metric_options = if log_metric.is_a?(Hash)
                        log_metric
                      else
                        { value: 1, unit: :count }
                      end

      # Use custom metric name if provided, otherwise use event name
      metric_name    = metric_options.delete(:metric_name) || event

      # Extract metric-specific options and preserve event payload
      metric_payload = log_payload.dup
      metric_payload.merge!(metric_options.except(:value, :unit))

      self.log_metric(
        metric_name,
        value: metric_options[:value],
        unit: metric_options[:unit],
        **metric_payload,
      )
    end

    # Log an operation with consistent structure
    #
    # @param operation [Symbol] Operation identifier (e.g., :session_sync, :customer_create)
    # @param level [Symbol] Log level (:debug, :info, :warn, :error)
    # @param payload [Hash] Structured data to log
    #
    def log_operation(operation, level: :info, **payload)
      # Obscure email if present
      payload[:email] = OT::Utils.obscure_email(payload[:email]) if payload[:email]
      redact_session_id!(payload)
      redact_paths!(payload)

      # Ensure correlation_id is present
      payload[:correlation_id] ||= 'none'

      logger.public_send(level, "[#{operation}]", payload)
    end

    # Log an error with full exception details
    #
    # @param event [Symbol] Event identifier
    # @param exception [Exception] Exception object
    # @param payload [Hash] Additional structured data
    #
    def log_error(event, exception: nil, **payload)
      # Obscure email if present
      payload[:email] = OT::Utils.obscure_email(payload[:email]) if payload[:email]
      redact_session_id!(payload)
      redact_paths!(payload)

      # Ensure correlation_id is present
      payload[:correlation_id] ||= 'none'

      if exception
        # SemanticLogger signature: error(message, payload, exception)
        logger.error("[#{event}]", payload, exception)
      else
        logger.error("[#{event}]", payload)
      end
    end

    # Log metric data for observability
    #
    # @param metric [Symbol] Metric identifier (e.g., :session_sync_duration, :mfa_setup_success)
    # @param value [Numeric] Metric value
    # @param unit [Symbol] Unit of measurement (e.g., :ms, :count, :percent)
    # @param payload [Hash] Additional structured data
    #
    def log_metric(metric, value:, unit: nil, **payload)
      payload[:metric]           = metric
      payload[:value]            = value
      payload[:unit]             = unit if unit
      payload[:correlation_id] ||= 'none'
      redact_paths!(payload)

      logger.info('[metric]', payload)
    end

    # Measure operation duration and log as metric
    #
    # @param operation [Symbol] Operation identifier
    # @param payload [Hash] Additional structured data
    # @yield Block to measure
    # @return [Object] Result of the block
    #
    # @example
    #   result = Auth::Logging.measure(:session_sync, account_id: 123) do
    #     perform_sync
    #   end
    #
    def measure(operation, **payload)
      start_time  = Onetime.now_in_μs
      result      = yield
      duration_ms = (Onetime.now_in_μs - start_time) / 1000.0

      log_metric(
        :"#{operation}_duration",
        value: duration_ms.round(2),
        unit: :ms,
        **payload,
      )

      result
    end

    private

    # Replace `session_id` with `session_handle` in a log payload, in place.
    # A blank or unreadable id yields a nil handle, never the id.
    def redact_session_id!(payload)
      return unless payload.key?(:session_id)

      sid                      = payload.delete(:session_id)
      sid                      = sid.public_id if sid.respond_to?(:public_id)
      payload[:session_handle] = begin
        Onetime::SessionMetadata.handle_for(sid.to_s)
      rescue StandardError
        nil
      end
    end

    # Redact account tokens and link keys from every field that carries a
    # request path, in place.
    def redact_paths!(payload)
      Onetime::Application::LogPathRedaction::PAYLOAD_PATH_KEYS.each do |key|
        next unless payload[key].is_a?(String)

        payload[key] = Onetime::Application::RequestLogger.redact_path(payload[key])
      end
    end

    # Returns the Auth logger instance
    # @return [SemanticLogger] Logger for Auth category
    def logger
      # Use cached logger if available (after boot), otherwise uncached
      Onetime.get_logger('Auth')
    end
  end
end
