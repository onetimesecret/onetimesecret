# apps/api/domains/logic/incoming_config/serializers.rb
#
# frozen_string_literal: true

module DomainsAPI
  module Logic
    module IncomingConfig
      # Serialization helpers for incoming config responses.
      module Serializers
        # Serialize incoming config with raw emails (admin view).
        #
        # Only used internally or for owner operations.
        #
        # @param config [Onetime::CustomDomain::IncomingConfig] The config to serialize
        # @return [Hash] Serialized config with raw emails
        def serialize_incoming_config_admin(config)
          record   = {
            domain_id: config.domain_id,
            enabled: config.enabled?,
            recipients: config.recipients,
            **config.settings,
            max_recipients: Onetime::CustomDomain::IncomingConfig::MAX_RECIPIENTS,
            created_at: config.created.to_i,
            updated_at: config.updated.to_i,
          }
          # The same domain can have multiple writes within a second.
          # Include the saved state as well as the record's generation.
          revision = Digest::SHA256.hexdigest(JSON.generate([config.generation, record]))
          record.merge(revision: revision)
        end
      end
    end
  end
end
