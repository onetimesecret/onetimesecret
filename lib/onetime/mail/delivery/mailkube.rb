# lib/onetime/mail/delivery/mailkube.rb
#
# frozen_string_literal: true

require 'digest'
require 'json'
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

        IDEMPOTENCY_KEY_PREFIX = 'ots-mail-v1-'
        private_constant :IDEMPOTENCY_KEY_PREFIX

        # Scope one send to the worker's local retry loop. The first call
        # stores the rendered payload, so a retry inside the block sends the
        # same body and key even if rendering again would differ.
        #
        # The Idempotency-Key binds the queue message id to the exact
        # payload sent (see idempotency_key_for). A broker redelivery or a
        # DLQ replay of the same message renders again: when the body comes
        # out the same, the key is the same and Mailkube replays its first
        # answer instead of sending twice. When the body differs (a template
        # that renders the current time, brand settings that changed), the
        # key differs too and the email is sent again. Mailkube answers a
        # reused key with a different payload with a 409 conflict, so a key
        # tied to the message id alone would turn that re-render into a
        # permanent refusal and the email would be lost.
        #
        # @param message_id [String, nil] the queue message id; without one
        #   the key is random, so it dedupes only retries inside the block
        def self.with_idempotent_delivery(message_id = nil)
          previous                 = Fiber[RETRY_REQUEST_KEY]
          Fiber[RETRY_REQUEST_KEY] = { scope: message_id.to_s.empty? ? SecureRandom.uuid : message_id.to_s }
          yield
        ensure
          Fiber[RETRY_REQUEST_KEY] = previous
        end

        # The Idempotency-Key for one rendered payload: a digest of the
        # scope (the queue message id) and the payload, so the provider can
        # never see one key with two bodies. The digest keeps the message id
        # and the body out of the header, and stays ASCII.
        #
        # @param scope [String] the queue message id
        # @param payload [Hash] the request body, before the key is added
        # @return [String]
        def self.idempotency_key_for(scope, payload)
          canonical = JSON.generate([scope.to_s, payload.sort_by { |key, _| key.to_s }])
          "#{IDEMPOTENCY_KEY_PREFIX}#{Digest::SHA256.hexdigest(canonical)}"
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
                      attempt[:request] ||= idempotent_request(attempt[:scope], email_payload(email))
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

        def idempotent_request(scope, payload)
          payload.merge(idempotency_key: self.class.idempotency_key_for(scope, payload))
        end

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
