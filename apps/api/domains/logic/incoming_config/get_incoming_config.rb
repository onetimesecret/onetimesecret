# apps/api/domains/logic/incoming_config/get_incoming_config.rb
#
# frozen_string_literal: true

require_relative 'base'
require_relative 'serializers'

module DomainsAPI
  module Logic
    module IncomingConfig
      # Get Domain Incoming Configuration
      #
      # @api Retrieves the incoming secrets configuration for a custom domain.
      #   Returns the config with full recipient details including email addresses.
      #   Requires the manage_org capability in the organization that owns the
      #   domain, access to that domain, and the incoming_secrets entitlement on
      #   that organization.
      #
      # Response includes:
      # - domain_id: The domain identifier
      # - enabled: Whether incoming secrets is active
      # - recipients: Array of {email, name} (full details for admin view)
      # - passphrase_required, max_ttl, email_disabled: The stored settings
      # - memo_label, memo_prompt, memo_required: The stored memo settings.
      #   A null label or prompt means the translated default is shown.
      # - max_recipients: Maximum allowed recipients (20)
      # - created_at: Unix timestamp, null when nothing is configured
      # - updated_at: Unix timestamp, null when nothing is configured
      # - revision: saved version for recipient edits and DELETE, absent when unconfigured
      #
      class GetIncomingConfig < Base
        include Serializers

        attr_reader :incoming_config

        def process_params
          @domain_id = sanitize_identifier(params['extid'])
        end

        def raise_concerns
          # Require authenticated user
          if cust.anonymous?
            raise_form_error(
              'Authentication required',
              error_key: 'api.errors.authentication_required',
              field: :user_id,
              error_type: :authentication_required,
            )
          end

          # Validate domain_id parameter
          if @domain_id.to_s.empty?
            raise_form_error(
              'Domain ID required',
              error_key: 'api.domains.errors.domain_id_required',
              field: :domain_id,
              error_type: :missing,
            )
          end

          # Load domain and organization, verify ownership and entitlement
          authorize_domain_incoming!(@domain_id)

          # Load incoming config (may not exist yet)
          @incoming_config = Onetime::CustomDomain::IncomingConfig.find_by_domain_id(@custom_domain.identifier)
        end

        def process
          OT.ld "[GetIncomingConfig] Getting incoming config for domain #{@domain_id} by user #{cust.extid}"

          success_data
        end

        def success_data
          if @incoming_config
            {
              user_id: cust.extid,
              record: serialize_incoming_config_admin(@incoming_config),
            }
          else
            # Return empty/unconfigured state
            {
              user_id: cust.extid,
              record: {
                domain_id: @custom_domain.identifier,
                enabled: false,
                **Onetime::CustomDomain::IncomingConfig::SETTING_DEFAULTS,
                recipients: [],
                max_recipients: Onetime::CustomDomain::IncomingConfig::MAX_RECIPIENTS,
                created_at: nil,
                updated_at: nil,
              },
            }
          end
        end
      end
    end
  end
end
