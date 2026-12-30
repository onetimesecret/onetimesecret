# lib/onetime/models/custom_domain/sender_domain_proof.rb
#
# frozen_string_literal: true

require 'digest'
require_relative '../../domain_validation/ascii_hostname'

module Onetime
  class CustomDomain < Familia::Horreum
    # Ties the domain of a sender address to the organization that sends
    # from it. Included in MailerConfig.
    #
    # The records a mail provider asks for (DKIM, SPF) belong to the sender
    # domain, not to an organization: a provider has one identity per domain,
    # and an organization that names a domain gets the same records as the one
    # that published them. They show that the domain is set up for this
    # installation, not who set it up. Each organization therefore publishes a
    # TXT record with its own value, and a sender becomes verified only once a
    # DNS check has found it (MailerConfig#derive_verification_status).
    #
    # The value is derived from the organization and the sender domain, so
    #
    # - two organizations can both prove one domain, and neither can block the
    #   other,
    # - custom domains of one organization that share a sender domain need one
    #   record,
    # - a proof stops matching by itself when the sender address moves to
    #   another domain, or the custom domain to another organization.
    #
    # It is not a secret. What counts is that it is in the domain's DNS.
    #
    # No record is needed (#sender_domain_proof_required?):
    #
    # - when the sender domain is the custom domain itself and its ownership is
    #   proven (ServingPolicy#ownership_proven?): a TXT check of the custom
    #   domain passed, or an operator asserted the ownership. Registration under
    #   the passthrough strategy is no proof.
    # - for a sender that is verified with a blank proof. It was verified before
    #   the record existed, and stays in use until a check gives a definite no,
    #   its address changes or its custom domain changes hands. From then on it
    #   needs the record. A sender verified since then never has a blank proof
    #   (CUSTOM_DOMAIN).
    module SenderDomainProof
      HOST_LABEL   = '_onetime-sender'
      VALUE_PREFIX = 'onetime-sender-verification='

      # Stored in place of a proof when a check found that the record is not
      # there. Not blank: blank means that no check ever asked for it.
      MISSING = 'missing'

      # Stored for a sender that became verified on the ownership of its custom
      # domain, so that it does not read as one from before the record existed.
      # The next check judges the ownership again.
      CUSTOM_DOMAIN = 'custom_domain'

      # Lookup errors after which the record may well exist.
      UNANSWERED = %w[timeout network_error].freeze

      # The domain of an address in the form DNS uses, so that two spellings
      # of one domain compare equal.
      #
      # @param address [String, nil] an address, with or without display name
      # @return [String, nil] nil when it has no domain that DNS can carry
      def self.domain_of(address)
        text          = address.to_s.strip
        _, at, domain = (text[/<([^<>]*)>\z/, 1] || text).rpartition('@')
        return nil if at.empty?

        Onetime::DomainValidation::AsciiHostname.call(domain)
      rescue Onetime::DomainValidation::AsciiHostname::ConversionError
        nil
      end

      # @param record [Hash] string-keyed DNS record or check result
      # @return [Boolean] whether it is an organization's proof record
      def self.proof_record?(record)
        record['type'].to_s.upcase == 'TXT' && (record['name'] || record['host']).to_s.start_with?("#{HOST_LABEL}.")
      end

      # What a DNS check says about the proof. Reads the results of both
      # checks: BaseSenderStrategy#check_dns_records and
      # ValidateSenderDomain (Result#dns_records).
      #
      # @param results [Array<Hash>, nil]
      # @return [String, nil] the value found, MISSING for a definite no, nil
      #   when the record was not checked or the lookup got no answer
      def self.finding(results)
        fact = (results || []).map { |result| result.transform_keys(&:to_s) }.find { |result| proof_record?(result) }
        return nil unless fact
        return (fact['value'] || fact['expected']).to_s if [fact['value_matches'], fact['verified']].include?(true)

        UNANSWERED.include?(fact['error'] || fact['error_type']) ? nil : MISSING
      end

      # @return [String, nil] the domain of the sender address, as DNS has it
      def sender_domain
        SenderDomainProof.domain_of(from_address)
      end

      # The TXT record that proves the sender domain for the organization the
      # custom domain belongs to now.
      #
      # @return [Hash, nil] nil when there is no organization or sender domain
      def sender_domain_proof_record(domain = custom_domain)
        org_id = domain&.org_id.to_s
        host   = sender_domain
        return nil if org_id.empty? || host.nil?

        {
          'type' => 'TXT',
          'name' => "#{HOST_LABEL}.#{host}",
          'value' => VALUE_PREFIX + Digest::SHA256.hexdigest("#{org_id}:#{host}")[0, 40],
        }
      end

      # @return [Boolean] whether the sender needs the TXT record
      def sender_domain_proof_required?(domain = custom_domain)
        !own_proven_domain?(domain) && !verified_before_proof?(domain)
      end

      # Whether the organization may use the sender domain, as far as the last
      # DNS check knows.
      #
      # @return [Boolean]
      def sender_domain_proven?
        domain = custom_domain
        return true unless sender_domain_proof_required?(domain)

        expected = sender_domain_proof_record(domain)
        !expected.nil? && expected['value'] == sender_domain_proof.to_s
      end

      # The DNS records the sender needs: those of the provider, and the
      # organization's proof when it is required. Empty until the provider's
      # records are there, because nothing can be checked before that.
      #
      # @return [Array<Hash>] string-keyed records
      def sender_dns_records
        provisioned = dns_records&.value
        return [] unless provisioned.is_a?(Array) && !provisioned.empty?
        return provisioned unless sender_domain_proof_required?

        [*provisioned, sender_domain_proof_record].compact
      end

      # Takes what a DNS check found about the proof. Assignment only: call it
      # in the write that stores the check's outcome, before the status is
      # derived.
      #
      # @param results [Array<Hash>, nil] see SenderDomainProof.finding
      def assign_sender_domain_proof(results)
        finding                  = SenderDomainProof.finding(results)
        self.sender_domain_proof = finding if finding
      end

      # The status a check result may put on this config: 'verified' only for a
      # config that has it already or whose sender domain is proven, else
      # 'failed'. Any other status is returned as it is.
      #
      # Assigns the proof when the sender becomes verified without a TXT record.
      # Call it in the write that stores the status.
      #
      # @param status [String]
      # @return [String]
      def permitted_verification_status(status)
        return status if status != 'verified' || verified?
        return 'failed' unless sender_domain_proven?

        self.sender_domain_proof = CUSTOM_DOMAIN if sender_domain_proof.to_s.empty?
        status
      end

      # Whether the sender domain is the custom domain itself, with its
      # ownership proven.
      #
      # @return [Boolean]
      def own_proven_domain?(domain)
        return false unless domain&.ownership_proven? && sender_domain

        Onetime::DomainValidation::AsciiHostname.call(domain.display_domain) == sender_domain
      rescue Onetime::DomainValidation::AsciiHostname::ConversionError
        false
      end

      private

      # The organization that had the sender verified keeps it, not the next
      # one. A change of organization raises the generation in the write that
      # makes it (IdentityGuard#start_new_ownership).
      def verified_before_proof?(domain)
        verified? && sender_domain_proof.to_s.empty? && domain&.ownership_generation.to_i.zero?
      end
    end
  end
end
