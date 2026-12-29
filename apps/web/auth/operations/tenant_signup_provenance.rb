# apps/web/auth/operations/tenant_signup_provenance.rb
#
# frozen_string_literal: true

module Auth
  module Operations
    # The provenance test shared by the operator tools that change tenant SSO
    # identity rows (BackfillTenantIssuer, AuditTenantEmailDomains): does the
    # customer record support that THIS domain's SSO created the account?
    #
    # Customer#signup_domain_id names the custom domain an account was created
    # on. Tenant SSO records it, and so does a password sign-up on the same
    # domain (#4980), so a matching value alone does not say which of the two
    # created the account. provisioning_origin does, where it is set.
    #
    # The password origins are excluded rather than 'sso_jit' required:
    # SSO accounts created before provisioning_origin existed have it blank,
    # and they keep passing.
    module TenantSignupProvenance
      # Origins of accounts created with a password that can carry a
      # signup_domain_id. 'invite' is here because a simple-mode sign-up with
      # an invite_token records the domain too (AccountAPI's CreateAccount);
      # the full-mode hook leaves it blank for an invitation. SSO creates
      # accounts as 'sso_jit' only, and 'canonical_signup' and
      # 'login_recovery' accounts have no signup_domain_id.
      PASSWORD_SIGNUP_ORIGINS = %w[domain_signup invite].freeze

      # @param customer [Onetime::Customer, nil]
      # @param domain [Onetime::CustomDomain]
      # @return [String, nil] why the record does not support that the
      #   domain's SSO created the account, as a clause for an operator
      #   message; nil when it does
      def self.objection(customer, domain)
        return 'the account has no customer record' if customer.nil?

        signup_domain_id = customer.signup_domain_id.to_s
        return 'signup_domain_id is blank' if signup_domain_id.empty?
        return 'signup_domain_id names another domain' unless signup_domain_id == domain.identifier.to_s

        origin = customer.provisioning_origin.to_s
        return unless PASSWORD_SIGNUP_ORIGINS.include?(origin)

        'signup_domain_id names this domain, but the account was created by a password ' \
          "sign-up (provisioning_origin #{origin}) and not by the domain's SSO"
      end
    end
  end
end
