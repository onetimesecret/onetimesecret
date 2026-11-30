# lib/onetime/mail/delivery/mailkube.rb
#
# frozen_string_literal: true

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
        def initialize(config = {})
          require 'mailkube'
          super
          @client = build_client
        end

        # The Message-ID comes back as <id@host>; DeliveryEvent stores a
        # provider id only without angle brackets, as the mail gem reports it.
        def perform_delivery(email)
          sent = @client.emails.send(
            from: email[:from],
            to: email[:to],
            subject: email[:subject],
            text: presence(email[:text_body]),
            html: presence(email[:html_body]),
            reply_to: presence(email[:reply_to]),
          )
          sent.with(message_id: sent.message_id&.delete_prefix('<')&.delete_suffix('>'))
        end

        # 429, 5xx and transport failures are transient. Any other API
        # error (invalid key, from-domain not bound to the key, rejected
        # body, quota) is fatal. A 2xx without an id raises the base
        # ::Mailkube::Error and falls through to Base (fatal): the message
        # may have been accepted, so it is not retried.
        def classify_error(error)
          case error
          when ::Mailkube::RateLimitError, ::Mailkube::ServerError, ::Mailkube::ConnectionError
            :transient
          when ::Mailkube::APIError
            :fatal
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

        # Built once: the client is frozen and thread-safe. The SDK refuses
        # a key it cannot send as a header; its message names the
        # parameter, never the key.
        def build_client
          ::Mailkube.new(api_key: config['api_key'], user_agent_suffix: user_agent_suffix)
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
