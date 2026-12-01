# lib/onetime/mail/delivery/mailkube.rb
#
# frozen_string_literal: true

require 'securerandom'
require_relative 'base'

module Onetime
  module Mail
    module Delivery
      # Mailkube delivery backend using the mailkube Ruby SDK.
      #
      # Configuration options (config hash, built by Mailer.mailkube_provider_config):
      #   api_key:           Mailkube API key
      #   user_agent_suffix: appended to the SDK's User-Agent token;
      #                      default Onetime::VERSION.user_agent
      #
      # A Mailkube API key sends only from the domain it is bound to.
      #
      class Mailkube < Base
        API_BASE_URL      = 'https://api.mailkube.com/mta/v1/'
        RETRY_REQUEST_KEY = :onetime_mailkube_retry_request
        private_constant :API_BASE_URL, :RETRY_REQUEST_KEY

        # Scope one request to the worker's local retry loop. The first call
        # stores the rendered payload so a retry sends the same body and key.
        def self.with_idempotent_delivery
          previous                 = Fiber[RETRY_REQUEST_KEY]
          Fiber[RETRY_REQUEST_KEY] = {}
          yield
        ensure
          Fiber[RETRY_REQUEST_KEY] = previous
        end

        def self.retry_after(error)
          return unless defined?(::Mailkube::RateLimitError) && error.is_a?(Onetime::Mail::DeliveryError)

          original = error.original_error
          original.retry_after if original.is_a?(::Mailkube::RateLimitError)
        end

        def initialize(config = {})
          require 'mailkube'
          super
          @client = build_client
        end

        # The Message-ID comes back as <id@host>; DeliveryEvent stores a
        # provider id only without angle brackets, as the mail gem reports it.
        def perform_delivery(email)
          attempt = Fiber[RETRY_REQUEST_KEY]
          request = if attempt
                      attempt[:request] ||= email_payload(email).merge(idempotency_key: SecureRandom.uuid)
                    else
                      email_payload(email)
                    end

          sent = @client.emails.send(**request)
          sent.with(message_id: sent.message_id&.delete_prefix('<')&.delete_suffix('>'))
        end

        # 429, 5xx, in-flight idempotent requests, and transport failures
        # are transient. Other API errors (invalid key, sender domain
        # mismatch, rejected body, quota) are fatal. A 2xx without an id
        # raises ::Mailkube::Error and falls through to Base (fatal) because
        # Mailkube may have accepted the message.
        def classify_error(error)
          case error
          when ::Mailkube::RateLimitError, ::Mailkube::ServerError, ::Mailkube::ConnectionError
            :transient
          when ::Mailkube::APIError
            if error.status_code == 409 && error.error_name == 'concurrent_idempotent_requests'
              :transient
            else
              :fatal
            end
          else
            super
          end
        end

        protected

        def validate_config!
          config_error! 'Mailkube API key must be configured' if config['api_key'].to_s.empty?
        end

        # request_id is what Mailkube support needs to find the call.
        def log_error(email, error)
          if error.is_a?(::Mailkube::APIError)
            msg = "[mail] Mailkube API error: status=#{error.status_code} " \
                  "name=#{error.error_name} request_id=#{error.request_id}"
            defined?(OT) && OT.respond_to?(:le) ? OT.le(msg) : warn(msg)
          end
          super
        end

        private

        def email_payload(email)
          {
            from: email[:from],
            to: email[:to],
            subject: email[:subject],
            text: presence(email[:text_body]),
            html: presence(email[:html_body]),
            reply_to: presence(email[:reply_to]),
          }
        end

        # Pin the HTTPS origin so an SDK environment setting cannot reroute
        # the API key or message. The client is frozen and thread-safe.
        def build_client
          ::Mailkube.new(api_key: config['api_key'], base_url: API_BASE_URL, user_agent_suffix: user_agent_suffix)
        rescue ::Mailkube::Error => ex
          config_error! ex.message
        end

        def user_agent_suffix
          config['user_agent_suffix'] || (Onetime::VERSION.user_agent if defined?(Onetime::VERSION))
        end

        def presence(value)
          value.to_s.empty? ? nil : value
        end
      end
    end
  end
end
