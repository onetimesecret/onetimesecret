# apps/api/domains/cli/info_command.rb
#
# frozen_string_literal: true

require_relative 'helpers'

module Onetime
  module CLI
    # Domain info subcommand
    class DomainsInfoCommand < Command
      include DomainsHelpers

      desc 'Show detailed information about a domain'

      argument :identifier, type: :string, required: true, desc: 'Domain name, extid, or objid'

      def call(identifier:, **)
        boot_application!

        domain = load_domain(identifier)
        return unless domain

        puts '=' * 80
        puts "Domain Information: #{domain.display_domain}"
        puts '=' * 80
        puts

        # Basic domain info
        puts 'Domain Details:'
        puts "  Display Domain:       #{domain.display_domain}"
        puts "  Base Domain:          #{domain.base_domain || 'N/A'}"
        puts "  Subdomain:            #{domain.subdomain || 'N/A'}"
        puts "  TLD:                  #{domain.tld || 'N/A'}"
        puts "  SLD:                  #{domain.sld || 'N/A'}"
        puts "  TRD:                  #{domain.trd || 'N/A'}"
        puts

        # Organization ownership
        puts 'Organization Ownership:'
        if domain.org_id.to_s.empty?
          puts '  Status:               ORPHANED (no organization)'
        else
          org = domain.primary_organization
          if org
            owner = org.owner
            puts "  Organization:         #{org.display_name || 'N/A'} (#{org.org_id})"
            puts "  Organization ID:      #{domain.org_id}"
            puts "  Owner Email:          #{owner ? owner.email : 'N/A'}"
            puts "  Member Count:         #{org.member_count}"
          else
            puts "  Organization ID:      #{domain.org_id}"
            puts '  Status:               ORG NOT FOUND (orphaned reference)'
          end
        end
        puts

        # Verification status
        puts 'Verification:'
        puts "  Ownership Verified:   #{domain.ownership_verified || 'false'}"
        puts "  Resolving:            #{domain.resolving || 'false'}"
        puts "  Verification State:   #{domain.verification_state}"
        puts "  Status:               #{domain.status || 'N/A'}"
        puts

        # DNS records
        puts 'DNS Configuration:'
        puts "  TXT Validation Host:  #{domain.txt_validation_host || 'N/A'}"
        puts "  TXT Validation Value: #{domain.txt_validation_value || 'N/A'}"
        puts "  Validation Record:    #{validation_record_line(domain)}"
        puts

        # Domain attributes
        puts 'Domain Attributes:'
        puts "  Apex Domain:          #{domain.apex? || 'false'}"
        puts

        # Per-domain feature toggles (#3026: HomepageConfig / ApiConfig, not brand)
        puts 'Feature Toggles:'
        puts "  Allow Public Home:    #{domain.allow_public_homepage? || 'false'}"
        puts "  Allow Public API:     #{domain.allow_public_api? || 'false'}"
        homepage_config = Onetime::CustomDomain::HomepageConfig.find_by_domain_id(domain.identifier)
        if homepage_config&.network_restricted?
          puts "  Homepage Allowed CIDRs: #{cidr_list_line(homepage_config, :allowed_cidrs, '(any)')}"
          puts "  Homepage Denied CIDRs:  #{cidr_list_line(homepage_config, :denied_cidrs, '(none)')}"
        end
        puts

        puts 'DNS and TLS status:'
        vhost_data = domain.parse_vhost
        if vhost_data.nil? || vhost_data.empty?
          puts '  (not set)'
        else
          vhost_data.each do |key, value|
            puts format('  %-20s %s', "#{key}:", value.to_s)
          end
        end
        puts

        output_certificate_issuance(domain)

        # Timestamps
        puts 'Timestamps:'
        puts "  Created:              #{format_timestamp(domain.created)}"
        puts "  Updated:              #{format_timestamp(domain.updated)}"
        puts

        # Internal identifiers
        puts 'Internal:'
        puts "  Object ID (objid):    #{domain.objid}"
        puts "  External ID (extid):  #{domain.extid}"
        puts "  Domain ID:            #{domain.domainid}"
        puts "  DB Key:               #{domain.dbkey}"
        puts
      end

      private

      # What Caddy last reported about certificate issuance for the domain
      # (CustomDomain::CertificateIssuance). The full view, as the colonel
      # console shows it: the raw CA error and the issuers tried.
      def output_certificate_issuance(domain)
        puts 'Certificate Issuance:'
        begin
          failure = domain.certificate_issuance_failure!(detail: true)
        rescue StandardError => ex
          OT.le '[cli-domains-info] Could not read the certificate issuance failure for ' \
                "#{domain.display_domain}: #{ex.class}: #{ex.message}"
          puts "  Last Failure:         unavailable (could not read the issuance record: #{ex.class})"
          puts
          return
        end

        if failure.nil?
          puts '  Last Failure:         none current'
        else
          kind = failure[:renewal] ? 'renewal' : 'issuance'
          puts "  Last Failure:         #{format_timestamp(failure[:failed_at])} (#{kind})"
          puts "  Reason:               #{failure[:reason]}"
          puts "  Failures:             #{failure[:failures]}"
          puts "  Issuers:              #{failure[:issuers].to_s.empty? ? 'N/A' : failure[:issuers]}"
          puts "  CA Error:             #{failure[:error].to_s.empty? ? 'N/A' : failure[:error]}"
        end
        puts
      end

      # The full TXT record name in A-label form, the name to create in DNS.
      def validation_record_line(domain)
        domain.validation_record || 'N/A'
      rescue Onetime::DomainValidation::AsciiHostname::ConversionError => ex
        "(no A-label form: #{ex.message})"
      end

      # An unreadable stored list reads back as [], but
      # HomepageConfig#network_allowed? denies every visitor while it is
      # there, so say that instead of the empty-list wording.
      def cidr_list_line(homepage_config, field, empty_label)
        return '(unreadable: every visitor is denied)' if homepage_config.public_send(:"#{field}_corrupt?")

        list = homepage_config.public_send(field)
        list.empty? ? empty_label : list.join(', ')
      end
    end
  end
end

Onetime::CLI.register 'domains info', Onetime::CLI::DomainsInfoCommand
Onetime::CLI.register 'domains show', Onetime::CLI::DomainsInfoCommand
