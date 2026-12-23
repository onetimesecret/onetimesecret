# apps/api/domains/logic/domains/verify_domain.rb
#
# frozen_string_literal: true

require 'onetime/domain_validation/features'
require 'onetime/domain_validation/strategy'
require 'onetime/operations/verify_domain'
require 'onetime/security/domain_verify_rate_limiter'
require_relative 'get_domain'

module DomainsAPI::Logic
  module Domains
    # Verify Custom Domain
    #
    # @api Triggers DNS and SSL verification for a custom domain. Checks
    #   TXT record ownership and resolving status, then persists the
    #   updated verification state. Returns the refreshed domain record,
    #   with the outcome of the TXT check in details.
    class VerifyDomain < GetDomain
      include Onetime::Security::DomainVerifyRateLimiter

      SCHEMAS = { response: 'customDomain' }.freeze

      attr_reader :result

      # Each verify calls the validation strategy upstream (DNS, and the
      # Approximated API under that strategy) synchronously, so it is charged
      # to the acting customer once GetDomain's guards have passed.
      def raise_concerns
        super
        enforce_domain_verify_rate_limit!(cust.extid)
      end

      def process
        super

        # Delegate to shared operations layer. Atomic persistence semantics
        # (issue #3080) live there.
        #
        # No skip_tls_probe_on_failure, unlike bin/ots domains verify: under
        # caddy_on_demand the TLS handshake runs even while the domain has a
        # certificate issuance failure on record, and while it has no
        # certificate that handshake makes Caddy start a new ACME order. A
        # check made after the cause was fixed therefore retries issuance; a
        # check made while the cause remains starts an order that fails
        # again. The only bound on those is the per-customer limit charged
        # in raise_concerns (DomainVerifyRateLimiter, 60 an hour by default).
        @result = Onetime::Operations::VerifyDomain.new(
          domain: custom_domain,
          persist: true,
        ).call

        OT.info "[VerifyDomain.process] #{display_domain} -> validated=#{result.dns_validated}, indeterminate=#{result.dns_indeterminate}, resolving=#{result.is_resolving}, persisted=#{result.persisted}"

        read_stored_record unless result.persisted
        success_data
      end

      # GetDomain's payload plus what this check learned about the TXT record.
      # The record alone cannot say it: a check that produced no answer leaves
      # `verified` as it was, which reads the same as a definitive "no".
      def success_data
        data           = super
        data[:details] = data[:details].merge(verification_details)
        data
      end

      private

      # 'dns_outcome' is one of validated / confirmation_expired /
      # indeterminate / override_held / failed (see
      # Onetime::Operations::VerifyDomain::Result#dns_outcome).
      # 'dns_indeterminate' is true for both indeterminate and
      # confirmation_expired: the check could not be completed.
      #
      # 'persisted' is whether the result was saved. A result that was not
      # saved decides nothing about the domain, so it is reported as a check
      # that was not completed, whatever the lookup found: an answer of
      # `validated` would say the domain is verified when it is stored as it
      # was before. Result#dns_outcome keeps what the lookup found, for
      # operator output.
      #
      # Empty before the operation has run (GetDomain#process builds its own
      # success_data first).
      def verification_details
        return {} if result.nil?

        saved = result.persisted == true
        {
          'dns_outcome' => saved ? result.dns_outcome.to_s : 'indeterminate',
          'dns_indeterminate' => !saved || result.dns_indeterminate == true,
          'persisted' => saved,
        }
      end

      # The copy the check worked on can have values that were never stored.
      # A record removed during the check, or moved to another organization,
      # is no longer this customer's to read.
      #
      # @raise [Onetime::RecordNotFound]
      def read_stored_record
        stored = Onetime::CustomDomain.find_by_identifier(custom_domain.identifier)
        raise_not_found('Domain not found') unless stored && stored.org_id.to_s == custom_domain.org_id.to_s

        @custom_domain = stored
      end
    end
  end
end
