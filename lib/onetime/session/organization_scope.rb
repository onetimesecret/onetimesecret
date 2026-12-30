# lib/onetime/session/organization_scope.rb
#
# frozen_string_literal: true

require_relative '../session'

module Onetime
  # Which organizations, and which account-wide operations, a signed-in
  # session reaches on the host of the current request.
  #
  # A custom domain is under the control of the organization that owns it. A
  # session there therefore reaches only that organization, even when the
  # account belongs to others. On the main site, and on a platform
  # subdomain, it reaches every organization the account belongs to.
  #
  # Operations that act on the whole account (API key and bearer token,
  # password, email address, second factor, linked identities, account
  # deletion, default organization) work on a custom domain only for an account that was created there
  # (Customer#signup_domain_id). Everyone else does them on the main site.
  #
  # This is for sessions only. An API key belongs to the account and works on
  # any host (ADR-055 "API keys"), so the strategies that authenticate with a
  # key or a bearer token use UNRESTRICTED.
  #
  # Application::OrganizationLoader builds the scope from the request's custom
  # domains and publishes it as organization_context[:session_scope]. The
  # membership's own checks (active, domain scope, role) still apply on top.
  class Session::OrganizationScope
    # @param domains [Array<Onetime::CustomDomain, nil>] the request's custom
    #   domains, from OrganizationLoader#request_scope_domains. Empty on the
    #   main site. A nil element is a host with no record and admits nothing.
    def initialize(domains)
      @domains = Array(domains).dup.freeze
    end

    UNRESTRICTED = new([]).freeze

    # The scope an organization context carries. A context built without one
    # is judged by its domains, as a session's would be.
    #
    # @param context [Hash, nil]
    # @return [Session::OrganizationScope]
    def self.from_context(context)
      return UNRESTRICTED unless context.is_a?(Hash)

      context[:session_scope] || new(context[:scope_domains])
    end

    # @return [Boolean] whether the request is on a custom domain
    def restricted?
      !@domains.empty?
    end

    # @param organization [Onetime::Organization, nil]
    # @return [Boolean]
    def admits?(organization)
      return true unless restricted?

      organization ? admits_id?(organization.objid) : false
    end

    # @param org_id [String, nil] organization objid
    # @return [Boolean]
    def admits_id?(org_id)
      return true unless restricted?
      return false if org_id.to_s.empty?

      @domains.all? { |domain| domain && domain.org_id.to_s == org_id.to_s }
    end

    # Whether the session reaches `domain`, through the organization that owns
    # it.
    #
    # @param domain [Onetime::CustomDomain]
    # @return [Boolean]
    def admits_domain?(domain)
      !restricted? || admits_id?(domain.org_id)
    end

    # Whether the account-wide operations work for this account here.
    #
    # @param customer [Onetime::Customer, nil]
    # @return [Boolean]
    def account_wide?(customer)
      return true unless restricted?

      signup_domain_id = customer&.signup_domain_id.to_s
      return false if signup_domain_id.empty?

      @domains.all? { |domain| domain && domain.identifier.to_s == signup_domain_id }
    end
  end
end
