# lib/onetime/application/authorization_policies.rb
#
# frozen_string_literal: true

# Authorization policy module for Logic classes
#
# Provides declarative authorization patterns across all APIs:
# - System role checks (colonel = superuser)
# - Organization role checks (owner, admin, member)
# - Multi-condition authorization with automatic superuser bypass
#
# Located alongside auth_strategies.rb to group authentication and
# authorization concerns together under the application namespace.
#
# Usage:
#   class MyLogic < BaseLogic
#     include Onetime::Application::AuthorizationPolicies
#
#     def raise_concerns
#       verify_authenticated!
#       # Colonel (superuser) automatically bypasses all checks
#       verify_one_of_roles!(org_owner: @organization, org_member: @organization)
#     end
#   end

require_relative '../admin_reach'

module Onetime
  module Application
    module AuthorizationPolicies
      # Check if the current user is anonymous (nil or anonymous flag set)
      #
      # This is the canonical way to check for anonymous users across the
      # codebase. It consolidates the pattern `cust.nil? || cust.anonymous?`
      # into a single method.
      #
      # @return [Boolean] true if user is nil or has anonymous? flag set
      def anonymous_user?
        cust.nil? || cust.anonymous?
      end

      # Check if user has a system-level role
      #
      # System roles (not resource-specific):
      # - colonel: Site administrators with full access
      # - admin: Future system admin role
      #
      # Defense in depth: System roles require MAILBOX verification.
      # This prevents privilege escalation attacks where an attacker
      # registers an admin email before the legitimate owner verifies.
      # An IdP-asserted address (verified_by: 'sso') is not mailbox proof
      # (#4735): the operator confirms the address by hand (colonel admin
      # or `bin/ots customers verify`) before the role takes effect.
      # Onetime::Operations::Customers::RoleSupport#active_colonels applies
      # the same predicate so the last-colonel guard counts the same roster.
      #
      # The role is also not in force on a request from a hostname or network
      # that the admin surfaces refuse (Onetime::AdminReach): on such a request
      # a colonel has only what their own memberships give them. The same goes
      # for a request whose sign-in is older than an admin session may be.
      #
      # @param role [String, Symbol] Role name to check
      # @return [Boolean] true if user has the role AND is mailbox-verified AND
      #   the request is one the admin surfaces would serve
      def has_system_role?(role)
        return false if anonymous_user?

        # Defense in depth: elevated roles require a mailbox-verified email
        return false unless cust.mailbox_verified?

        stored_role_includes?(role) && system_roles_in_reach?
      end

      # Whether the account's stored role includes +role+, in force or not.
      def stored_role_includes?(role)
        case role.to_s
        when 'colonel'
          cust.role == 'colonel'
        when 'admin'
          %w[colonel admin].include?(cust.role)
        when 'staff'
          %w[colonel admin staff].include?(cust.role)
        else
          false
        end
      end
      private :stored_role_includes?

      # Asked only for an account that has the role, so the log line names a
      # request where the answer matters. Without it an operator who is refused
      # sees an ordinary permission error and no cause.
      def system_roles_in_reach?
        reason = Onetime::AdminReach.refusal
        return true if reason.nil?

        unless @system_role_refusal_logged
          @system_role_refusal_logged = true
          cause                       = if reason == Onetime::AdminReach::SESSION_EXPIRED
                                          'the admin session is past its absolute timeout'
                                        else
                                          'the admin pages refuse this host or network'
                                        end
          OT.info "[system_role] role not in force: #{cause}",
            actor: cust.extid,
            role: cust.role,
            reason: reason
        end

        false
      end
      private :system_roles_in_reach?

      # Refuses a request that would write a new API credential for a colonel
      # whose admin session has ended. The credential carries the role and has
      # no sign-in time, so it would give back what the end of the admin session
      # took away. No other account has an admin session.
      #
      # @raise [Onetime::Forbidden]
      def require_current_admin_session!
        return unless Onetime::AdminReach.session_expired?
        return if anonymous_user? || !stored_role_includes?('colonel')

        raise Onetime::Forbidden,
          'The admin session of this account has ended. Enter your password in the admin console, ' \
          'or sign in again, then try again.'
      end

      # Verify user is authenticated (not anonymous)
      #
      # Pre-sets the English fallback message so legacy specs/clients that
      # match on FormError#message keep working; edge handlers still see the
      # error_key and localize per request locale.
      #
      # @raise [FormError] If user is anonymous
      def verify_authenticated!
        return unless anonymous_user?

        raise_form_error(
          'Authentication required',
          error_key: 'api.errors.authentication_required',
          field: :user_id,
          error_type: :authentication_required,
        )
      end

      # Verify user has at least one of the specified roles/permissions
      #
      # Supports multi-condition authorization with early return (OR logic):
      # - System roles (colonel = superuser, admin = system admin)
      # - Custom conditions (for resource-level checks)
      #
      # @param colonel [Boolean] Require colonel (superuser) role
      # @param admin [Boolean] Require admin role (includes colonel)
      # @param custom_check [Proc, nil] Custom authorization check
      # @param error_message [String, nil] Override default error message (legacy)
      # @param error_key [String, nil] i18n key for the Forbidden message
      # @param args [Hash] Interpolation args for the i18n key
      # @return [Boolean] true if any condition passes
      # @raise [Forbidden] If no conditions pass
      #
      # @example Colonel-only operation
      #   verify_one_of_roles!(colonel: true)
      #
      # @example Resource-level check with custom condition and i18n key
      #   verify_one_of_roles!(
      #     colonel: true,
      #     custom_check: -> { @organization.owner?(cust) },
      #     error_key: 'api.organizations.errors.organization_owner_required',
      #   )
      def verify_one_of_roles!(colonel: false, admin: false, custom_check: nil,
                               error_message: nil, error_key: nil, args: {})
        # Check colonel (superuser)
        return true if colonel && has_system_role?('colonel')

        # Check admin (includes colonel via has_system_role?)
        return true if admin && has_system_role?('admin')

        # Check custom condition
        return true if custom_check&.call

        # All checks failed
        message = error_message || system_role_proof_message(colonel: colonel, admin: admin) ||
                  build_authorization_error_message(
                    colonel: colonel,
                    admin: admin,
                    has_custom: !custom_check.nil?,
                  )

        raise Onetime::Forbidden.new(message, error_key: error_key, args: args)
      end

      # Verify user has ALL of the specified roles/permissions
      #
      # Supports multi-condition authorization with AND logic.
      # Must pass ALL checks (colonel AND admin AND custom).
      #
      # @param colonel [Boolean] Require colonel (superuser) role
      # @param admin [Boolean] Require admin role
      # @param custom_check [Proc, nil] Custom authorization check (must return true)
      # @param error_message [String, nil] Override default error message (legacy)
      # @param error_key [String, nil] i18n key for the Forbidden message
      # @param args [Hash] Interpolation args for the i18n key
      # @raise [Onetime::Forbidden] If any condition fails
      #
      # @example Must be colonel AND pass custom check
      #   verify_all_roles!(
      #     colonel: true,
      #     custom_check: -> { @organization.owner?(cust) },
      #     error_key: 'api.organizations.errors.colonel_owner_required',
      #   )
      def verify_all_roles!(colonel: false, admin: false, custom_check: nil,
                            error_message: nil, error_key: nil, args: {})
        # Check colonel if required
        if colonel && !has_system_role?('colonel')
          message = error_message || 'Requires colonel role'
          raise Onetime::Forbidden.new(message, error_key: error_key, args: args)
        end

        # Check admin if required
        if admin && !has_system_role?('admin')
          message = error_message || 'Requires admin role'
          raise Onetime::Forbidden.new(message, error_key: error_key, args: args)
        end

        # Check custom condition if specified
        if custom_check && !custom_check.call
          message = error_message || 'Insufficient permissions'
          raise Onetime::Forbidden.new(message, error_key: error_key, args: args)
        end

        true
      end

      # Verify current user owns the organization
      #
      # DEPRECATED (ADR-012 Stage 3): Use require_entitlement! with an owner-level
      # entitlement (e.g., 'manage_org', 'manage_sso') instead. Role predicates
      # like owner? remain for display logic; authorization should use entitlements.
      #
      # Colonels (site admins) have automatic superuser bypass.
      # Otherwise, user must be organization owner.
      #
      # @param organization [Onetime::Organization]
      # @param error_key [String] I18n key for the rejection message
      # @raise [Onetime::Forbidden] If user is not owner and not colonel
      def verify_organization_owner(organization, error_key: 'api.organizations.errors.organization_owner_required')
        OT.ld '[DEPRECATED] verify_organization_owner — migrate to require_entitlement!'
        verify_one_of_roles!(
          colonel: true,
          custom_check: -> { organization.owner?(cust) },
          error_message: 'Only organization owner can perform this action',
          error_key: error_key,
        )
      end

      # Verify current user is an organization member
      #
      # DEPRECATED (ADR-012 Stage 3): Use require_entitlement! with a member-level
      # entitlement (e.g., 'api_access', 'create_secrets') instead. Membership
      # is implied by having any entitlement; role predicates remain for display logic.
      #
      # Colonels (site admins) have automatic superuser bypass.
      # Otherwise, user must be organization member.
      #
      # @param organization [Onetime::Organization]
      # @param error_key [String] I18n key for the rejection message
      # @raise [Onetime::Forbidden] If user is not a member and not colonel
      def verify_organization_member(organization, error_key: 'api.organizations.errors.organization_member_required')
        OT.ld '[DEPRECATED] verify_organization_member — migrate to require_entitlement!'
        verify_one_of_roles!(
          colonel: true,
          custom_check: -> { organization.member?(cust) },
          error_message: 'You must be an organization member to perform this action',
          error_key: error_key,
        )
      end

      # Verify current user has admin privileges in the organization
      #
      # DEPRECATED (ADR-012 Stage 3): Use require_entitlement! with an admin-level
      # entitlement (e.g., 'manage_teams', 'manage_members', 'audit_logs') instead.
      # Role predicates remain for display logic; authorization should use entitlements.
      #
      # Owner is implicitly admin. Colonels (site admins) bypass.
      #
      # @param organization [Onetime::Organization]
      # @param error_key [String] I18n key for the rejection message; defaults to the generic
      #   admin-required message. Per-action callers should pass their own key
      #   (e.g. 'api.domains.errors.add_admin_required').
      # @raise [Onetime::Forbidden] If user is not owner/admin
      def verify_organization_admin(organization, error_key: 'api.organizations.errors.organization_admin_required')
        OT.ld '[DEPRECATED] verify_organization_admin — migrate to require_entitlement!'
        verify_one_of_roles!(
          colonel: true,
          custom_check: -> { organization.owner?(cust) || organization_admin?(organization) },
          error_message: 'Only organization owners and admins can perform this action',
          error_key: error_key,
        )
      end

      # Check if current user holds the admin role in the organization
      #
      # Does not include owner — callers that want owner-or-admin should use
      # verify_organization_admin (which composes owner? || organization_admin?).
      #
      # @param organization [Onetime::Organization]
      # @return [Boolean]
      def organization_admin?(organization)
        return false if cust.nil?

        membership = Onetime::OrganizationMembership.find_by_org_customer(
          organization.objid, cust.objid
        )
        membership&.admin?
      end

      # Load organization by external ID, raising not-found on miss
      #
      # @param extid [String] Organization external ID
      # @raise [Onetime::RecordNotFound] If organization not found
      # @return [Onetime::Organization]
      def load_organization(extid)
        organization = Onetime::Organization.find_by_extid(extid)
        # An organization that the session does not reach on this host is
        # answered as one that does not exist.
        if organization.nil? || !session_scope.admits?(organization)
          raise_not_found(
            "Organization not found: #{extid}",
            error_key: 'api.organizations.errors.organization_not_found',
            args: { extid: extid },
          )
        end
        organization
      end

      # Resolve a domain's owning organization, raising rather than returning nil
      #
      # The single answer to "which organization governs this domain?" for every
      # authorization site. Callers pass the result straight into
      # require_entitlement_in!, which raises a bare Onetime::Problem on nil, so
      # a domain whose org_id is blank or points at a deleted organization must
      # be turned into a request-safe error HERE — not left to surface as a 500
      # once some upstream membership check stops shadowing it.
      #
      # CustomDomain#primary_organization already absorbs both damaged states
      # (blank org_id, missing record); this adds the invariant that a caller
      # never has to think about them.
      #
      # Pass a block when the failure must be indistinguishable from an
      # authorization denial — otherwise a caller can enumerate which domains
      # carry damaged ownership metadata. The block is expected to raise; if it
      # returns, the default not-found still fires.
      #
      # @param domain [Onetime::CustomDomain] The domain
      # @yield [domain] Optional caller-supplied refusal
      # @raise [Onetime::RecordNotFound] If the organization cannot be resolved
      # @return [Onetime::Organization]
      def load_organization_for_domain(domain)
        organization = domain.primary_organization
        return organization if organization && session_scope.admits?(organization)

        yield domain if block_given?

        raise_not_found("Organization not found for domain: #{domain.display_domain}")
      end

      private

      # When the account HOLDS the required system role but the role is not in
      # force for lack of mailbox proof (#4735), "Requires site admin" reads as
      # a contradiction to the person who is, by role, the site admin. Name
      # the actual cause and the operator's fix instead. Only the holder of
      # the role ever sees this, so it discloses nothing to anyone else. The
      # address stays a placeholder so the message never puts it in logs.
      #
      # @return [String, nil] the explanation, or nil when it does not apply
      def system_role_proof_message(colonel:, admin:)
        return nil if anonymous_user?
        return nil if cust.mailbox_verified?

        held = (colonel && cust.role == 'colonel') ||
               (admin && %w[colonel admin].include?(cust.role))
        return nil unless held

        "Your #{cust.role} role is not active because this account's email " \
          'address has not been confirmed by mailbox. An operator can confirm ' \
          'it with: bin/ots customers verify EMAIL'
      end

      # Build user-friendly error message from authorization requirements
      def build_authorization_error_message(colonel:, admin:, has_custom:)
        conditions = []

        conditions << 'site admin' if colonel
        conditions << 'system admin' if admin
        conditions << 'sufficient permissions' if has_custom

        if conditions.empty?
          'Insufficient permissions'
        elsif conditions.size == 1
          "Requires #{conditions.first}"
        else
          last = conditions.pop
          "Requires #{conditions.join(', ')} or #{last}"
        end
      end
    end
  end
end
