# lib/onetime/operations/domains/shared_sender_scan.rb
#
# frozen_string_literal: true

require 'onetime/models/custom_domain/mailer_config'

module Onetime
  module Operations
    module Domains
      # Lists the sender domains that sender configs of more than one
      # organization use, or that the installation itself sends from as well.
      #
      # Such a domain can be legitimate (two organizations of one company). It
      # can also be a domain that one of them does not own: a sender verified
      # before an organization had to prove its sender domain
      # (CustomDomain::SenderDomainProof) stays in use without that proof.
      # +proven+ tells the two apart for each config.
      #
      # READ-ONLY, and records no ColonelAuditEvent.
      class SharedSenderScan
        # @!attribute [r] sender_domain
        #   @return [String] in the form DNS uses
        # @!attribute [r] installation
        #   @return [Boolean] whether the installation sends from it too
        # @!attribute [r] senders
        #   @return [Array<Hash>]
        Group = Data.define(:sender_domain, :installation, :senders)

        # @return [Array<Group>] sorted by sender domain
        def call
          configs = Onetime::CustomDomain::MailerConfig.all.group_by(&:sender_domain)
          configs.delete(nil)

          groups = configs.map do |sender_domain, members|
            Group.new(
              sender_domain: sender_domain,
              installation: sender_domain == installation_domain,
              senders: members.map { |config| describe(config) }.sort_by { |sender| sender[:display_domain].to_s },
            )
          end

          groups
            .select { |group| group.installation || group.senders.map { |sender| sender[:org_id] }.uniq.size > 1 }
            .sort_by(&:sender_domain)
        end

        private

        def installation_domain
          @installation_domain ||= Onetime::CustomDomain::SenderDomainProof.domain_of(Onetime::Mail::Mailer.from_address)
        end

        def describe(config)
          domain = config.custom_domain
          org    = domain&.primary_organization
          {
            display_domain: domain&.display_domain,
            domain_extid: domain&.extid,
            org_id: domain&.org_id,
            org_extid: org&.extid,
            org_name: org&.display_name,
            from_address: config.from_address,
            enabled: config.enabled?,
            verification_status: config.verification_status,
            proven: proven?(config, domain),
          }
        end

        # Asks for the proof itself. SenderDomainProof#sender_domain_proven?
        # is also true for a sender that was verified without one.
        def proven?(config, domain)
          return true if config.own_verified_domain?(domain)

          expected = config.sender_domain_proof_record(domain)
          !expected.nil? && expected['value'] == config.sender_domain_proof
        end
      end
    end
  end
end
