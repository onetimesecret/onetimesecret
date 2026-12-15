# apps/api/domains/logic/domains/get_dns_widget_token.rb
#
# frozen_string_literal: true

require 'onetime/domain_validation/strategy'
require_relative '../base'

module DomainsAPI::Logic
  module Domains
    # Returns a DNS widget token for client-side DNS record management.
    #
    # The Approximated DNS widget helps users configure their DNS records
    # by detecting their DNS provider and offering automated updates or
    # provider-specific instructions.
    #
    # Tokens expire after 10 minutes but the widget auto-renews them.
    #
    # This endpoint only returns tokens when using the Approximated strategy.
    # Other strategies (passthrough, caddy_on_demand) return unavailable.
    #
    # The strategy is the install's unless the request names a domain
    # (`domain`, its display name) that the caller can access: then it is the
    # strategy in effect for that domain (ADR-015), so the widget works for a
    # domain held on approximated after the install has moved, and is
    # refused for a named domain that has moved off it. This is a fit check
    # for the page, not an access control: the token is account-level, and a
    # request with no domain still gets the install's answer.
    #
    class GetDnsWidgetToken < DomainsAPI::Logic::Base
      def process_params
        @domain_name = sanitize_plain_text(params['domain']).to_s.strip
      end

      def raise_concerns
        # Require authenticated user
        raise_form_error 'Authentication required' unless @cust

        # Require organization context for domain management
        require_organization!

        # Check if strategy supports DNS widget
        @strategy = Onetime::DomainValidation::Strategy.for_config(named_domain)
        unless @strategy.supports_dns_widget?
          raise_form_error 'DNS widget not available'
        end
      end

      # The domain the request names, when the caller can access it. An
      # unknown or inaccessible name is treated as no name at all: the answer
      # is then the install's, and says nothing about whether the domain
      # exists.
      def named_domain
        return nil if @domain_name.empty?

        domain = Onetime::CustomDomain.load_by_display_domain(@domain_name)
        return nil unless domain&.accessible_by?(@cust)

        # accessible_by? reads organization membership only. A member scoped
        # to one domain reaches only that domain, so a sibling name is
        # answered like an unknown one.
        domain if membership_scope_reaches?(domain.primary_organization, domain)
      rescue StandardError => ex
        OT.ld "[GetDnsWidgetToken] domain lookup failed: #{ex.class}: #{ex.message}"
        nil
      end

      def process
        result = @strategy.get_dns_widget_token

        if result[:available]
          {
            token: result[:token],
            api_url: result[:api_url],
            expires_in: result[:expires_in],
          }
        else
          raise_form_error result[:message] || 'Failed to generate DNS widget token'
        end
      end
    end
  end
end
