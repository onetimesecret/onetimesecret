# frozen_string_literal: true

require 'onetime/models/colonel_audit_event'
require 'onetime/models/custom_domain/chores/remove_orphaned_approximated_vhosts'

module Onetime
  module Operations
    module Domains
      # After a lost lease the domain may have been deleted, so the normal
      # per-record cleanup chore cannot find the host. Inspect one recorded
      # response without granting permission to delete by name or by ID.
      class InspectVhost
        VERB = 'domain.vhost_lease_lost'

        # The provider may echo the submitted Unicode name. Accept only
        # spellings that round-trip to the same DNS name without loss.
        def self.hostname_key(name)
          return unless name.is_a?(String)

          DomainValidation::AsciiHostname.comparison_key(name)
        end

        # Verification can be customer-initiated. Use the separate, bounded
        # telemetry trail and keep provider payloads out of the audit detail.
        def self.record_lease_loss(domain, response)
          return unless response.is_a?(Hash) && [200, 201].include?(response[:approximated_status])

          name = CustomDomain.ascii_display_domain(domain.display_domain)
          data = response[:data]
          if data.is_a?(Hash) && hostname_key(domain.display_domain) == name && hostname_key(data['incoming_address']) == name
            id = data['id']
          end

          ColonelAuditEvent.record_security(
            actor: 'domain_verification',
            verb: VERB,
            target: domain.extid,
            result: :failure,
            detail: {
              hostname: name,
              vhost_id: id.is_a?(Integer) && id.positive? ? id : nil,
              create_status: response[:approximated_status],
            },
          )
        rescue StandardError => ex
          # Failure to record evidence cannot replace the original lease loss.
          OT.le "[InspectVhost] Could not record the provider response (#{ex.class})"
        end

        def initialize(event_id:, client: DomainValidation::ApproximatedClient,
                       features: DomainValidation::Features,
                       evidence: Onetime::Chores::RemoveOrphanedApproximatedVhosts.new)
          @event_id = event_id
          @client   = client
          @features = features
          @evidence = evidence
        end

        def call
          detail = receipt
          return :unknown_event unless detail.is_a?(Hash)
          return :unconfirmed_creation unless detail['create_status'] == 201

          name = detail['hostname']
          id   = detail['vhost_id']
          return :invalid_receipt unless id.is_a?(Integer) && id.positive?
          return :invalid_receipt unless name.is_a?(String) && CustomDomain.ascii_display_domain(name) == name
          return :unconfigured if @features.api_key.to_s.strip.empty? || @features.vhost_target.to_s.strip.empty?

          # Take a fresh snapshot. Even a stale or partial index entry rules
          # out a candidate. Registration can happen during the remote reads.
          lock = CustomDomain.vhost_lock(name)
          return :busy if lock.locked?
          return :registered if CustomDomain.display_domain_id_for(name)

          verdict = inspect_provider(name, id)
          return :busy if lock.locked?
          return :registered if CustomDomain.display_domain_id_for(name)

          verdict
        rescue StandardError => ex
          OT.le "[InspectVhost] Could not verify provider or local state (#{ex.class})"
          :indeterminate
        end

        private

        def receipt
          events = ColonelAuditEvent.recent_security(ColonelAuditEvent::MAX_SECURITY_EVENTS)
          event  = events.find { |row| row['id'] == @event_id && row['verb'] == VERB }
          event&.fetch('detail', nil)
        end

        def inspect_provider(name, id)
          response = @client.get_vhost_by_incoming_address(@features.api_key, name)
          return :indeterminate unless response.code == 200

          data = response.parsed_response['data']
          return :indeterminate unless data.is_a?(Hash)
          return :identity_mismatch unless data['id'].eql?(id) && self.class.hostname_key(data['incoming_address']) == name
          return :identity_mismatch unless data['target_address'] == @features.vhost_target && data['target_ports'] == '443'
          return :active_or_uncertain unless idle?(data)
          return :dns_uncertain unless @evidence.dns_evidence(name) == :moved

          :manual_review
        end

        def idle?(data)
          checked = data['last_monitored_unix']
          checked.is_a?(Integer) && (OT.now.to_i - checked).between?(0, 300) &&
            %w[DNS_INCORRECT DNS_NOT_RESOLVING].include?(data['status']) &&
            data['apx_hit'] == false && data['is_resolving'] == false && data['has_ssl'] == false
        end
      end
    end
  end
end
