# lib/onetime/cli/domains/shared_senders_command.rb
#
# frozen_string_literal: true

# List sender domains that more than one organization sends from, or that the
# installation sends from as well (Onetime::Operations::Domains::SharedSenderScan).
# Read-only.
#
# Usage:
#   bin/ots domains shared-senders
#   bin/ots domains shared-senders --json

require 'json'
require 'onetime/operations/domains/shared_sender_scan'
require_relative 'shared'

module Onetime
  module CLI
    class DomainsSharedSendersCommand < Command
      include Domains::Shared

      desc 'List sender domains used by more than one organization'

      option :json,
        type: :boolean,
        default: false,
        desc: 'Output as JSON for scripting'

      def call(json: false, **)
        boot_application!

        groups = Onetime::Operations::Domains::SharedSenderScan.new.call

        OT.info "[cli-domains-shared-senders] count=#{groups.size}"

        json ? output_json(groups) : output_text(groups)
      end

      private

      def output_json(groups)
        puts JSON.pretty_generate(total_count: groups.size, sender_domains: groups.map(&:to_h))
      end

      def output_text(groups)
        puts "#{groups.size} shared sender domains found"

        groups.each do |group|
          puts
          puts group.installation ? "#{group.sender_domain} (this installation sends from it too)" : group.sender_domain
          puts format('  %-32s %-28s %-32s %-9s %-8s %s', 'Custom domain', 'Organization', 'From', 'Status', 'Enabled', 'Proven')
          group.senders.each do |sender|
            puts format(
              '  %-32s %-28s %-32s %-9s %-8s %s',
              sender[:display_domain] || '(no domain record)',
              sender[:org_extid] || '(none)',
              sender[:from_address],
              sender[:verification_status],
              sender[:enabled] ? 'yes' : 'no',
              sender[:proven] ? 'yes' : 'no',
            )
          end
        end
      end
    end

    register 'domains shared-senders', DomainsSharedSendersCommand
  end
end
