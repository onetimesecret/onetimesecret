# apps/api/domains/logic/sso_config/base.rb
#
# frozen_string_literal: true

require 'onetime/models/custom_domain/sso_config'
require_relative '../../policies/domain_config_authorization'

module DomainsAPI
  module Logic
    module SsoConfig
      # Base class for Domain SSO Configuration endpoints.
      #
      # Authorization model:
      #   1. Check sso_enabled feature flag
      #   2. Load CustomDomain by domain_id (extid)
      #   3. Load Organization via domain.org_id
      #   4. Verify the actor has manage_org
      #   5. Verify the actor has manage_sso
      #
      class Base < DomainsAPI::Logic::Base
        include DomainsAPI::Policies::DomainConfigAuthorization

        attr_reader :custom_domain, :organization

        protected

        # Members need both manage_org and manage_sso. A site operator acting
        # through the existing bypass still needs the organization entitlement.
        def verify_config_entitlement(organization)
          return super if has_system_role?('colonel')

          require_capability_in!(organization, 'manage_sso')
        end

        # Legacy organization entitlement for the operator bypass.
        def config_entitlement
          'manage_sso'
        end

        # Error message when manage_sso entitlement is missing.
        def config_entitlement_error
          'SSO management requires the manage_sso entitlement. Please upgrade your plan.'
        end

        # Feature flag under features.organizations config.
        def config_feature_flag
          'sso_enabled'
        end

        # Error message when feature flag is disabled.
        def config_feature_flag_error
          'Organization SSO is not enabled on this instance'
        end

        # grant_org_scope makes a member who joins through this domain's SSO
        # org-wide instead of scoped to the domain (JoinDomainOrganization),
        # and whoever writes the config chooses the IdP that decides who
        # joins. A domain-scoped membership may not add org-wide members (the
        # organization APIs refuse it every member operation), so it may not
        # save a config that leaves the grant on: neither turn it on nor edit
        # a config where an org-wide owner turned it on, since an edit can
        # point that config at another IdP. Turning it off, and a PATCH that
        # only disables SSO, stay allowed.
        #
        # @param resulting [Boolean] grant_org_scope as this write leaves it
        # @raise [Onetime::Forbidden] for a domain-scoped caller
        def refuse_org_scope_grant_from_domain_scoped!(resulting)
          return unless resulting
          return unless membership_in(@organization)&.domain_scoped?

          raise Onetime::Forbidden.new(
            'Domain-scoped members cannot perform this action',
            error_key: 'api.organizations.errors.domain_scoped_forbidden',
          )
        end

        # Full authorization check for domain SSO config operations.
        # Loads domain and organization, verifies ownership and entitlement.
        #
        # @param domain_id [String] Domain extid
        # @return [void]
        def authorize_domain_sso!(domain_id)
          authorize_domain_config!(domain_id)
        end

        # Parse allowed domains from string or array input.
        #
        # @param value [String, Array, nil] Comma-separated string or array of domains
        # @return [Array<String>] Normalized array of lowercase domain strings
        def parse_allowed_domains(value)
          return [] if value.nil?
          return value if value.is_a?(Array)

          # Handle comma-separated string
          if value.is_a?(String)
            value.split(',').map { it.strip.downcase }.reject(&:empty?)
          else
            []
          end
        end

        # Sanitize and validate URL input.
        #
        # @param value [String, nil] URL string to sanitize
        # @return [String] Sanitized URL or empty string if invalid
        def sanitize_url(value)
          return '' if value.nil?

          url = value.to_s.strip
          # Basic URL validation - must start with https:// for security
          return '' unless url.start_with?('https://')

          url
        end

        # token_endpoint_auth_method as it will be stored (#4764): stripped,
        # '' when blank. Exact-case: the accepted names are the RFC spellings.
        #
        # @param value [String, nil]
        # @return [String]
        def normalize_token_endpoint_auth_method(value)
          value.to_s.strip
        end

        # @param value [String] a normalized token_endpoint_auth_method
        # @raise [Onetime::FormError] when non-blank and not one of the accepted names
        def validate_token_endpoint_auth_method!(value)
          accepted = Onetime::CustomDomain::SsoConfig::TOKEN_ENDPOINT_AUTH_METHODS
          return if value.empty? || accepted.include?(value)

          raise_form_error(
            "token_endpoint_auth_method must be one of: #{accepted.join(', ')}",
            field: :token_endpoint_auth_method,
            error_type: :invalid,
          )
        end

        # Validate that enforce_sso_only is not enabled when SSO is disabled.
        #
        # @param enabled [Boolean] Whether SSO is enabled (effective value for PATCH, direct for PUT)
        # @param enforce_sso_only [Boolean] Whether SSO-only mode is enforced
        # @raise [Onetime::FormError] if enforce_sso_only is true but enabled is false
        def validate_enforce_sso_requires_enabled(enabled, enforce_sso_only)
          return unless enforce_sso_only && !enabled

          raise_form_error('Enable SSO before enforcing SSO-only mode', field: :enforce_sso_only, error_type: :invalid)
        end
      end
    end
  end
end
