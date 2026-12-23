# frozen_string_literal: true

require 'onetime/operations/domains/inspect_vhost'
require_relative '../customers/shared'

module Onetime
  module CLI
    class DomainsInspectVhostCommand < Command
      desc 'Inspect an Approximated host after lease loss without changing it'

      argument :event_id,
        type: :string,
        required: true,
        desc: 'Event ID from bin/ots audit list --verb domain.vhost_lease_lost --format json'

      def call(event_id:, **)
        boot_application!

        status = Onetime::Operations::Domains::InspectVhost.new(event_id: event_id).call
        Onetime::ColonelAuditEvent.record_access(
          actor: Customers::Shared::CLI_ACTOR,
          verb: 'domain.inspect_vhost',
          target: event_id,
          result: :success,
          detail: { status: status },
        )
        puts "Inspection result: #{status}. No virtual host was changed."
        puts 'See docs/runbooks/custom-domain-vhost-lease-loss.md for next steps.'
        exit 1 unless status == :manual_review
      end
    end

    register 'domains inspect-vhost', DomainsInspectVhostCommand
  end
end
