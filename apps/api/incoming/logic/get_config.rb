# apps/api/incoming/logic/get_config.rb
#
# frozen_string_literal: true

require_relative 'base'

module Incoming
  module Logic
    # Returns the incoming secrets configuration for the frontend.
    #
    # Domain-aware: canonical domains return global YAML recipients;
    # custom domains return per-domain Redis recipients.
    #
    # @example Response on a custom domain
    #   {
    #     config: {
    #       enabled: true,
    #       memo_max_length: 50,
    #       memo_label: "Ticket number",
    #       memo_prompt: null,
    #       memo_required: true,
    #       secret_max_length: 10000,
    #       default_ttl: 604800,
    #       passphrase_input_required: false,
    #       recipients: [
    #         { digest: "abc123...", display_name: "Support Team" }
    #       ]
    #     }
    #   }
    #
    # memo_label, memo_prompt and memo_required are returned on custom
    # domains only. A null label or prompt means the form shows its own
    # translated text. passphrase_input_required is true when the sender
    # has to enter a passphrase. Recipient email addresses are never
    # returned: each recipient is a digest and a display name.
    #
    # @api Retrieve the incoming secrets feature configuration: whether
    #   the feature is enabled, the memo and secret length limits, the
    #   default TTL, whether the sender must enter a passphrase, and the
    #   available recipients, each identified by a digest with a display
    #   name. Custom domains also return their memo label, memo
    #   placeholder and whether a memo is required.
    class GetConfig < Incoming::Logic::Base
      SCHEMAS = { response: 'incomingConfig' }.freeze

      attr_reader :greenlighted, :config_data

      def process_params
        # No params needed for get_config
      end

      def raise_concerns
        # On custom domains, require the domain-owning org to have the
        # incoming_secrets entitlement. On canonical domain, this
        # is a no-op (global config controls feature availability).
        resolver.require_domain_entitlement!('incoming_secrets')
      end

      def process
        @config_data = resolver.config_data

        Onetime.secret_logger.debug "[IncomingConfig] Returning #{@config_data[:recipients].size} recipients (hashed) for #{domain_strategy || 'default'}"

        @greenlighted = true

        success_data
      end

      def success_data
        {
          config: config_data,
        }
      end
    end
  end
end
