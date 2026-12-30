# lib/onetime/domain_signin_membership.rb
#
# frozen_string_literal: true

module Onetime
  # Which accounts may sign in on a custom domain (ADR-055, #4138).
  #
  # The sign-in gates (Auth::SigninGate, Core::Controllers::Base) answer
  # whether a host offers sign-in at all, and Auth::RestrictTo answers which
  # method. Neither reads the account. This module answers the third question,
  # once the credential is accepted and before there is a session: is this
  # account an active member of the domain's organization, with access to that
  # domain?
  #
  # A plain module with no Rodauth in it, so that full mode
  # (config/hooks/login.rb, before_login) and simple mode
  # (Core::Logic::Authentication::AuthenticateSession) apply one rule.
  #
  # ORDER OF THE RULE on a request DomainStrategy classified :custom:
  #
  #   1. The domain has no record or no organization: refused. Nobody is a
  #      member of an organization that is not there.
  #   2. A sign-in through the domain's own SSO provider by an account that
  #      is not in the organization: allowed when the account was created on
  #      this domain, or when the stored identity names this domain (SAML).
  #      The join that follows (Auth::Operations::JoinDomainOrganization)
  #      creates the membership. Every other account is refused, also with an
  #      open invitation. An OIDC or Entra identity is stored with the issuer
  #      alone, and domains of different organizations can use one issuer, so
  #      a match does not show that the identity was connected here. A first
  #      sign-in that creates the account is a member by now (the create hook
  #      joins it) and gets rule 4. An account that is in the organization
  #      already gets rules 4 and 5 like every other method: the join does
  #      nothing for it, so a membership scoped to a sibling domain must not
  #      pass here.
  #   3. An account that signed up on this domain and was never joined: it is
  #      joined now, with access to this domain alone (.join_signup_domain!),
  #      unless the domain's sign-up is off now or the organization has an
  #      open invitation for the account.
  #   4. An active membership that can access the domain: allowed.
  #   5. A member in the organization's member set with no membership record
  #      (the membership migration is incomplete, see
  #      CustomDomain#accessible_by?): allowed, and logged.
  #   6. A pending invitation from the organization, not expired, for the
  #      account's address: allowed, so that the person can accept it. Not
  #      for a sign-in that rule 2 refuses.
  #   7. Everyone else: refused.
  #
  # Requests on a canonical host are not read at all.
  #
  # A datastore error is not rescued here. The caller's request fails, which
  # is the safe direction: an outage never admits an account.
  module DomainSigninMembership
    # The value Customer#provisioning_origin has for a password sign-up on a
    # custom domain. Only these accounts are joined by .join_signup_domain!.
    DOMAIN_SIGNUP_ORIGIN = 'domain_signup'

    # OrganizationMembership#provisioning_source of a membership that
    # .join_signup_domain! creates.
    SIGNUP_PROVISIONING_SOURCE = 'domain_signup'

    # @!attribute allowed [Boolean]
    # @!attribute reason [Symbol] why, for the log line
    # @!attribute domain [Onetime::CustomDomain, nil]
    # @!attribute organization [Onetime::Organization, nil]
    Decision = Data.define(:allowed, :reason, :domain, :organization) do
      def allowed? = allowed
      def refused? = !allowed
    end

    class << self
      # @param customer [Onetime::Customer, nil] the account that presented a
      #   valid credential
      # @param env [Hash] Rack env, as DomainStrategy left it
      # @return [Decision]
      def decide(customer:, env:)
        return allow(:not_a_custom_domain) unless env.is_a?(Hash)

        decide_for(
          customer: customer,
          domain_strategy: env['onetime.domain_strategy'],
          domain: env['onetime.custom_domain'],
        )
      end

      # The same decision for a caller that has no Rack env, only what the
      # auth strategy copied out of it (Onetime::Logic::Base), and for a
      # tenant SSO sign-in, whose domain is that of the provider.
      #
      # @param customer [Onetime::Customer, nil]
      # @param domain_strategy [Symbol, String, nil] DomainStrategy's
      #   classification of the request
      # @param domain [Onetime::CustomDomain, nil] the request's custom domain
      # @param tenant_sso_domain_id [String, nil] the CustomDomain identifier
      #   of a validated tenant SSO sign-in, nil for every other method
      # @param identity_names_domain [Boolean] whether the identity of that
      #   tenant SSO sign-in is stored with the domain it belongs to (SAML)
      # @return [Decision]
      def decide_for(customer:, domain_strategy:, domain:, tenant_sso_domain_id: nil, identity_names_domain: false)
        return allow(:not_a_custom_domain) unless custom_domain_request?(domain_strategy)
        return refuse(:domain_not_found) unless domain

        organization = domain.primary_organization
        return refuse(:domain_without_organization, domain) unless organization
        return refuse(:no_customer, domain, organization) unless customer

        tenant_sso = !tenant_sso_domain_id.to_s.empty? && tenant_sso_domain_id.to_s == domain.identifier.to_s
        membership = find_membership(organization, customer)

        # The join that follows creates the membership. An account that is in
        # the organization already is not touched by that join, so it is
        # decided below like every other.
        if tenant_sso && !membership&.active? && !organization.member?(customer)
          unless identity_names_domain || created_on?(customer, domain)
            return refuse(:linked_identity_of_non_member, domain, organization)
          end
          return allow(:tenant_sso, domain, organization) if membership.nil?
        end

        invited = open_invitation?(organization, customer)

        # An open invitation has its own role and scope. A join here would
        # make the account a member first, and the invitation could then not
        # be accepted. The join is not recorded as done, so it can run on a
        # later sign-in when the invitation is gone.
        if !invited && join_signup_domain!(customer, domain: domain, organization: organization) == :joined
          membership = find_membership(organization, customer)
        end

        decide_for_member(customer, domain, organization, membership, invited)
      end

      # Make an account that signed up on a custom domain a member of the
      # domain's organization, with access to that domain alone (ADR-055).
      #
      # Runs at the account's first sign-in and not at sign-up: an account
      # whose address is not verified yet is then never listed as a member.
      # It runs ONCE for an account. Customer#domain_signup_joined_at records
      # that, so a member the owner removed later is not joined again by the
      # next sign-in. Accounts that signed up before this rule existed have it
      # blank and are joined at their next sign-in, where the sign-up domain
      # was recorded (Customer#signup_domain_id, #4980).
      #
      # Unlike the SSO join, the account's default organization is not
      # changed: the account keeps its own workspace as its default, and
      # OrganizationLoader selects the domain's organization on the domain.
      #
      # @param customer [Onetime::Customer]
      # @param domain [Onetime::CustomDomain, nil] the sign-up domain when the
      #   caller has it already
      # @param organization [Onetime::Organization, nil]
      # The domain must offer sign-up NOW (an enabled SignupConfig with
      # sign-up on, and the install's sign-up on). An owner who closed
      # sign-up does not get the accounts of the open period as members. That
      # is not recorded as done either: the owner can open sign-up again.
      #
      # @return [Symbol] :not_a_domain_signup, :already_done, :other_domain,
      #   :domain_gone, :signup_closed, :already_member or :joined
      def join_signup_domain!(customer, domain: nil, organization: nil)
        return :not_a_domain_signup unless customer.provisioning_origin.to_s == DOMAIN_SIGNUP_ORIGIN

        signup_domain_id = customer.signup_domain_id.to_s
        return :not_a_domain_signup if signup_domain_id.empty?
        return :already_done unless customer.domain_signup_joined_at.to_s.empty?
        return :other_domain if domain && domain.identifier.to_s != signup_domain_id

        domain       ||= Onetime::CustomDomain.find_by_identifier(signup_domain_id)
        organization ||= domain&.primary_organization
        # Not recorded as done: the record of a domain that is being moved
        # between organizations can be back on a later sign-in.
        return :domain_gone unless domain && organization
        return :signup_closed unless signup_open?(domain)

        outcome = :already_member
        unless organization.member?(customer)
          Onetime::OrganizationMembership.ensure_membership(
            organization,
            customer,
            role: 'member',
            domain_scope_id: domain.objid,
            provisioning_source: SIGNUP_PROVISIONING_SOURCE,
            # An invitation keeps its own role and scope, and is accepted by
            # the person (POST /api/invite/:token/accept), not by this join.
            use_invitation: false,
          )
          outcome = :joined
          OT.info "[DomainSigninMembership] Added #{customer.objid} to #{organization.objid} " \
                  "as member (sign-up on #{domain.display_domain})"
        end

        customer.domain_signup_joined_at!(Familia.now.to_i)
        outcome
      end

      private

      def find_membership(organization, customer)
        Onetime::OrganizationMembership.find_by_org_customer(organization.objid, customer.objid)
      end

      def created_on?(customer, domain)
        signup_domain_id = customer.signup_domain_id.to_s
        !signup_domain_id.empty? && signup_domain_id == domain.identifier.to_s
      end

      # Sign-up on a custom domain is off by default, and the install's
      # switch can only narrow it (SignupConfig).
      def signup_open?(domain)
        config = Onetime::CustomDomain::SignupConfig.find_by_domain_id(domain.identifier)
        Onetime::CustomDomain::SignupConfig.resolve_signup_enabled_for_custom_domain(
          Onetime::CustomDomain::SignupConfig.global_signup_enabled,
          config,
        )
      end

      def decide_for_member(customer, domain, organization, membership, invited)
        if membership
          return allow(:member, domain, organization) if membership.active? && membership.can_access_domain?(domain)
        elsif organization.member?(customer)
          return allow(:member_without_record, domain, organization)
        end

        return allow(:invited, domain, organization) if invited

        refuse(membership&.active? ? :membership_for_another_domain : :not_a_member, domain, organization)
      end

      # ADR-055: the invitation must be pending and not expired, and for the
      # account's email address.
      def open_invitation?(organization, customer)
        invitation = Onetime::OrganizationMembership.find_pending_by_email(organization, customer.email)
        !invitation.nil? && invitation.pending? && !invitation.expired?
      end

      # A POSITIVE test, like SigninConfig.operator_host?: only a request
      # DomainStrategy classified :custom is one for a custom domain. A host
      # it could not classify (:invalid) offers no sign-in (SigninGate), so it
      # does not reach this module.
      def custom_domain_request?(domain_strategy)
        domain_strategy.to_s == 'custom'
      end

      def allow(reason, domain = nil, organization = nil)
        Decision.new(allowed: true, reason: reason, domain: domain, organization: organization)
      end

      def refuse(reason, domain = nil, organization = nil)
        Decision.new(allowed: false, reason: reason, domain: domain, organization: organization)
      end
    end
  end
end
