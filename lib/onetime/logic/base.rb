# lib/onetime/logic/base.rb
#
# frozen_string_literal: true

require 'sanitize'
require 'timeout'

require 'onetime/jobs/publisher'
require 'onetime/mail'
require 'onetime/refinements/stripe_refinements'
require 'onetime/logic/colonel_step_up'
require 'onetime/logic/organization_context'
require 'onetime/security/input_sanitizers'
require 'onetime/security/verification_email_window'
require 'onetime/session/csrf_token'
require 'onetime/application/authorization_policies'
require_relative '../authorization/registry'

module Onetime
  module Logic
    using Familia::Refinements::TimeLiterals

    # Base class for all logic classes across the application.
    #
    # Provides common functionality for:
    # - Session and customer context extraction
    # - Organization context management
    # - Settings processing (site, features, domains)
    # - Email validation
    # - Error handling (form errors, not found)
    # - Input sanitization (identifiers, plain text, emails)
    # - Abstract method definitions for subclasses
    #
    # This class centralizes logic that was previously in V2::Logic::Base
    # to make it available across all API versions and applications.
    class Base
      include Onetime::Logic::OrganizationContext
      include Onetime::Security::InputSanitizers
      include Onetime::Application::AuthorizationPolicies
      include Onetime::Logic::ColonelStepUp

      attr_reader :context,
        :sess,
        :cust,
        :params,
        :locale,
        :processed_params,
        :route_params,
        :domains_enabled,
        :strategy_result

      attr_accessor :domain_strategy, :display_domain, :custom_domain_id

      # The request's shared CustomDomain lookup (#4220), lifted from the
      # strategy metadata. nil when the request made no lookup (a canonical
      # host, or the domains feature off). See Onetime::CustomDomain::Lookup.
      attr_reader :custom_domain_lookup

      # The request's env['otto.ip_match'] verdict closure, lifted from the
      # strategy metadata (auth_strategies/helpers.rb build_metadata). Judges
      # CIDR membership of the resolved, unmasked client IP without exposing
      # it; nil when the stack never ran IPPrivacyMiddleware. Consumed by the
      # per-domain homepage network rules through
      # CustomDomain#allow_public_secret_creation?(ip_match:) and
      # HomepageConfig#effectively_enabled_for? (the homepage-config API's
      # effective_enabled).
      attr_reader :ip_match

      # The value the router captured from the request path for +name+.
      #
      # +params+ is a shared namespace: path captures, query string, form
      # fields and JSON body all land in it, and a Logic class reading
      # params['identifier'] cannot tell which one it got. When Otto routed
      # the request, +route_params+ holds the path captures alone, so this
      # returns the path value by name whatever else the caller sent. A Logic
      # class built without the router (specs, scripts) has no captures and
      # falls back to +params+.
      #
      # @param name [String, Symbol] the route placeholder name (":identifier")
      # @return [String, nil]
      def route_param(name)
        key = name.to_s
        return route_params[key] if route_params.key?(key)
        return route_params[key.to_sym] if route_params.key?(key.to_sym)

        params && params[key]
      end

      # @param route_params [Hash] the router's path captures, keyed by the
      #   route's placeholder names. Otto (>= 2.12, delano/otto#285) passes
      #   them separately from +params+ for any Logic class whose initialize
      #   declares the keyword, which this one does on behalf of every
      #   subclass. Callers that build a Logic class by hand may leave it out.
      def initialize(strategy_result, params, locale = nil, route_params: {})
        @strategy_result = strategy_result
        @params          = params
        @route_params    = route_params || {}

        # Extract session and user from StrategyResult
        @sess   = strategy_result.session
        @cust   = strategy_result.user
        # Use locale passed from controller (request context), fall back to params, then default
        @locale = locale || @params['locale'] || OT.default_locale

        # Log anonymous context for transition monitoring (#2733)
        if @cust.nil?
          OT.ld "[#{self.class}] Initializing with anonymous context",
            auth_method: strategy_result.auth_method
        end

        # Extract organization and team context from StrategyResult metadata
        extract_organization_context(strategy_result)

        # Extract domain context from StrategyResult metadata
        extract_domain_context(strategy_result)

        @processed_params ||= {} # TODO: Remove
        process_settings

        # Handle user model instances properly
        if @cust.is_a?(String)
          OT.li "[#{self.class}] Friendly reminder to pass in a Customer instance instead of a objid"
          @cust = Onetime::Customer.load(@cust)
        end
        # If @cust is already a Onetime::Customer instance, use it as-is

        # process_params runs on EVERY request and fires here in the
        # constructor — BEFORE raise_concerns, so no auth/validation gating has
        # happened yet. On auth=noauth routes cust is nil for anonymous callers
        # (authenticated-only routes are rejected at the Otto auth layer, so
        # their cust is always present). Subclasses reachable via noauth routes
        # must therefore guard cust access in process_params. See #3516.
        #
        # Won't run if params aren't passed in
        process_params if respond_to?(:process_params) && @params
      end

      def process_settings
        @domains_enabled = OT.conf.get('features.domains.enabled', false)
      end

      def valid_email?(email_value)
        loggable_email_value = OT::Utils.obscure_email(email_value)
        OT.ld "[valid_email?] Email value: #{loggable_email_value}"

        begin
          validator      = Truemail.validate(email_value)
          valid          = validator.result.valid? &&
                           Onetime::Utils::EmailFormat.single_mailbox?(email_value)
          validation_str = validator.as_json
          OT.info "[valid_email?] Address is valid (#{valid}): #{validation_str}"
          valid
        rescue StandardError => ex
          OT.le "Email validation error (#{loggable_email_value}): #{ex.message}"
          OT.le ex.backtrace
          false
        end
      end

      def process
        raise NotImplementedError, 'process not implemented'
      end

      def success_data
        raise NotImplementedError, 'success_data not implemented'
      end

      protected

      def process_params
        raise NotImplementedError, 'process_params not implemented'
      end

      def form_fields
        OT.ld "No form_fields method for #{self.class} via:", caller[0..2].join("\n")
        {}
      end

      # Two call shapes (and a hybrid for callers that need both):
      # - Legacy: raise_not_found('Record not found')
      # - i18n:   raise_not_found(error_key: 'api.organizations.errors.organization_not_found',
      #                           args: { extid: '...' })
      # - Hybrid: raise_not_found('Record not found', error_key: '...', args: {...})
      #   Pre-populates the English fallback while still letting the edge
      #   localize per request locale. Useful for helpers shared with code
      #   paths that don't pass through the resolver.
      # error_key is the full dotted i18n key so each call site is greppable
      # from the JSON locale entry.
      def raise_not_found(msg = nil, error_key: nil, args: {})
        ex = Onetime::RecordNotFound.new(msg, error_key: error_key, args: args)
        raise ex
      end

      # Two call shapes (and a hybrid for callers that need both):
      # - Legacy: raise_form_error('Invalid email', field: :email)
      # - i18n:   raise_form_error(error_key: 'api.organizations.invitations.errors.email_required',
      #                            args: { max: 5 }, field: :email)
      # - Hybrid: raise_form_error('Authentication required', error_key: '...', field: :foo)
      # error_key is the full dotted i18n key. The HTTP edge resolves it per
      # request locale; logic stays free of locale/I18n boot concerns.
      def raise_form_error(msg = nil, error_key: nil, args: {}, field: nil, error_type: nil, details: nil)
        ex             = OT::FormError.new(
          msg,
          error_key: error_key,
          args: args,
          field: field,
          error_type: error_type,
          details: details,
        )
        ex.form_fields = form_fields if respond_to?(:form_fields)
        raise ex
      end

      # Server-enforced ceiling on secret body size, shared by the regular
      # (V2 ConcealSecret) and incoming (V3 CreateIncomingSecret) paths.
      # Reads the single source of truth at
      # site.secret_options.content.maximum_length, which is also exposed to
      # the frontend as the textarea hint — keeping the client limit and the
      # server limit from drifting. Presence (empty/nil) is the caller's
      # responsibility; this only rejects content that exceeds the ceiling.
      #
      # @sync src/schemas/contracts/config/public.ts — secret_options.content
      def validate_secret_size(value)
        # Normalize once so the comparison and the error message agree and a
        # Float from config never renders as "10000.0".
        max_length = OT.conf.get('site.secret_options.content.maximum_length', 10_000).to_i
        # Measure in BYTES, not characters (C5): the ceiling bounds Redis storage,
        # and a multibyte string can occupy up to 4x its character count. The
        # client-facing hint (src/schemas/contracts/config/public.ts) is still
        # character-denominated, so a caller may see a slightly lower effective
        # limit for multibyte content — the server budget is bytes.
        return if value.to_s.bytesize <= max_length

        raise_form_error "Secret content must be no more than #{max_length} bytes long",
          field: :secret
      end

      # Require that the authenticated user's membership has a specific entitlement.
      # Raises EntitlementRequired with upgrade path if check fails.
      #
      # ADR-012 Stage 3: Authorization checks use auth_membership.can?, not auth_org.can?.
      # The membership is the single source of truth for "what can this caller do in this org."
      # Effective entitlements are: org.entitlements ∩ ROLE_ENTITLEMENTS[role] + grants - revokes.
      #
      # For anonymous users (noauth routes), entitlement checks are skipped.
      # Guest route gating (GuestRouteGating concern) handles access control
      # for anonymous requests separately.
      #
      # @param entitlement [String, Symbol] The entitlement to check
      # @param error_key [String, nil] Optional dotted i18n key for the raised
      #   error. Defaults to "api.entitlements.errors.#{entitlement}_required".
      #   The "no auth_org/auth_membership" path uses a fixed system-error key
      #   ('api.entitlements.errors.context_unavailable') and ignores this arg.
      # @raise [Onetime::EntitlementRequired] If membership lacks the entitlement
      # @return [true] If entitlement check passes
      def require_entitlement!(entitlement, error_key: nil)
        entitlement = entitlement.to_s
        error_key ||= "api.entitlements.errors.#{entitlement}_required"

        # Anonymous users don't have org context by design (NoAuthStrategy
        # returns {} for org_context). Guest route gating handles access
        # control for anonymous requests, so we skip entitlement checks here.
        # nil cust indicates anonymous (no Customer.anonymous singleton).
        return true if anonymous_user?

        # Fail-closed: auth_org context required for authenticated entitlement checks.
        # OrganizationLoader self-heals, so nil auth_org indicates a system issue.
        unless auth_org
          OT.le format('[require_entitlement!] No auth_org for %s (cust=%s)', entitlement, cust&.custid)
          raise Onetime::EntitlementRequired.new(
            entitlement,
            message: 'Unable to verify entitlements (organization context unavailable)',
            error_key: 'api.entitlements.errors.context_unavailable',
            args: { entitlement: entitlement },
          )
        end

        # Fail-closed: auth_membership required for authenticated entitlement checks.
        # Missing membership for an authenticated user indicates a system issue —
        # the customer should always have a membership in their auth_org.
        unless auth_membership
          OT.le format(
            '[require_entitlement!] No auth_membership for %s (cust=%s, org=%s)',
            entitlement,
            cust&.custid,
            auth_org&.extid,
          )
          raise Onetime::EntitlementRequired.new(
            entitlement,
            message: 'Unable to verify entitlements (membership context unavailable)',
            error_key: 'api.entitlements.errors.context_unavailable',
            args: { entitlement: entitlement },
          )
        end

        # Fail-closed: membership must be active.
        unless auth_membership.active?
          OT.le format(
            '[require_entitlement!] auth_membership not active for %s (cust=%s, org=%s, status=%s)',
            entitlement,
            cust&.custid,
            auth_org&.extid,
            auth_membership.status,
          )
          raise Onetime::EntitlementRequired.new(
            entitlement,
            message: 'Unable to verify entitlements (membership not active)',
            error_key: 'api.entitlements.errors.context_unavailable',
            args: { entitlement: entitlement },
          )
        end

        # Check if auth_membership has the entitlement (ADR-012 Stage 3)
        return true if auth_membership.can?(entitlement)

        raise_missing_entitlement!(auth_org, entitlement, error_key)
      end

      # Whether the caller's active membership in +organization+ reaches
      # +domain+, or, with no domain given, the organization-wide stream.
      #
      # A membership scoped to one custom domain (OrganizationMembership
      # #domain_scope_id, as tenant SSO grants it) reaches only that domain:
      # not a sibling domain of the same organization, and not a listing that
      # spans every domain. An org-scoped membership reaches both. Colonels
      # pass, as they do in require_entitlement_in!. RISK-2026-08-14-M06.
      #
      # @param organization [Onetime::Organization]
      # @param domain [Onetime::CustomDomain, nil] nil for the org-wide stream
      # @return [Boolean]
      def membership_scope_reaches?(organization, domain = nil)
        return false unless organization.nil? || session_scope.admits?(organization)
        return true if has_system_role?('colonel')
        return false if organization.nil? || anonymous_user?

        membership = membership_in(organization)
        return false unless membership&.active?

        domain ? membership.can_access_domain?(domain) : membership.org_scoped?
      end

      # The caller's membership in +organization+, read once per logic
      # instance so the entitlement and scope gates share one lookup.
      #
      # @param organization [Onetime::Organization]
      # @return [Onetime::OrganizationMembership, nil]
      def membership_in(organization)
        @memberships_in ||= {}
        return @memberships_in[organization.objid] if @memberships_in.key?(organization.objid)

        @memberships_in[organization.objid] = Onetime::OrganizationMembership.find_by_org_customer(
          organization.objid,
          cust.objid,
        )
      end

      # A verified site operator can act without a membership. Other callers
      # need an active membership in the specific organization.
      # On a custom domain nobody acts in an organization that does not own
      # the domain, a site operator included.
      def target_membership!(organization)
        raise Onetime::Problem, 'Organization context unavailable' if organization.nil?

        unless session_scope.admits?(organization)
          raise Onetime::Forbidden.new(
            'You must be a member of this organization',
            error_key: 'api.organizations.errors.organization_member_required',
          )
        end
        return if has_system_role?('colonel')

        if anonymous_user?
          raise Onetime::Forbidden.new(
            'Authentication required',
            error_key: 'api.errors.authentication_required',
          )
        end

        membership = membership_in(organization)
        unless membership&.active?
          raise Onetime::Forbidden.new(
            'You must be a member of this organization',
            error_key: 'api.organizations.errors.organization_member_required',
          )
        end

        membership
      end
      private :target_membership!

      def require_capability_in!(organization, capability)
        raise ArgumentError, "Unknown membership capability: #{capability}" unless Onetime::Authorization::Registry.capability?(capability)

        membership = target_membership!(organization)
        return true if membership.nil? || membership.has_capability?(capability)

        raise Onetime::CapabilityRequired.new(capability)
      end

      # A target-org feature check still requires a caller who can act in the
      # organization. Operators bypass membership but still need the feature.
      def require_feature_in!(organization, feature, error_key: nil)
        target_membership!(organization)
        verify_organization_feature!(organization, feature, error_key: error_key)
      end

      # Use one call for operations with both requirements. Check the member
      # first so someone without authority receives no billing information.
      # Callers enforce access to the specific resource or organization scope.
      def require_feature_and_capability_in!(organization, feature:, capability:, error_key: nil)
        require_capability_in!(organization, capability)
        verify_organization_feature!(organization, feature, error_key: error_key)
      end

      def verify_organization_feature!(organization, feature, error_key:)
        raise ArgumentError, "Unknown plan feature: #{feature}" unless Onetime::Authorization::Registry.feature?(feature)
        return true if organization.has_feature?(feature)

        raise_missing_entitlement!(organization, feature.to_s, error_key)
      end
      private :verify_organization_feature!

      # Check a role-scoped plan entitlement in the target organization.
      def require_entitlement_in!(organization, entitlement, error_key: nil)
        entitlement = entitlement.to_s
        membership  = target_membership!(organization)
        return true if membership.nil? || membership.can?(entitlement)

        raise_missing_entitlement!(organization, entitlement, error_key)
      end

      def raise_missing_entitlement!(organization, entitlement, error_key)
        error_key  ||= "api.entitlements.errors.#{entitlement}_required"
        current_plan = organization.planid
        upgrade_to   = if defined?(Billing::PlanHelpers)
                         Billing::PlanHelpers.upgrade_path_for(entitlement, current_plan)
                       end

        raise Onetime::EntitlementRequired.new(
          entitlement,
          current_plan: current_plan,
          upgrade_to: upgrade_to,
          error_key: error_key,
          args: { entitlement: entitlement },
        )
      end
      private :raise_missing_entitlement!

      # Safely extract session ID when the session object might be a Hash
      # (e.g. from BasicAuth) rather than a proper session with an #id method.
      def safe_session_id
        sess.id if sess.respond_to?(:id)
      end

      # What a log line carries in place of the session id (#4461). The id is
      # the bearer credential: read out of a log it can be replayed as the
      # cookie. The handle is the keyed digest every session-store line and
      # the colonel session view already use, so a line still joins to a
      # session an operator can see and revoke. {#safe_session_id} stays for
      # the callers that need the id itself, never for a log payload.
      #
      # @return [String, nil]
      def session_log_handle
        sid = safe_session_id
        sid = sid.public_id if sid.respond_to?(:public_id)
        Onetime::SessionMetadata.handle_for(sid)
      rescue StandardError
        nil
      end

      def custom_domain?
        domain_strategy.to_s == 'custom'
      end

      # Extract domain context from StrategyResult metadata
      #
      # @param strategy_result [Otto::Security::Authentication::StrategyResult]
      def extract_domain_context(strategy_result)
        return unless strategy_result

        @domain_strategy      = strategy_result.metadata[:domain_strategy]
        @display_domain       = strategy_result.metadata[:display_domain]
        @custom_domain_id     = strategy_result.metadata[:custom_domain_id]
        @custom_domain_lookup = strategy_result.metadata[:custom_domain_lookup]
        @ip_match             = strategy_result.metadata[:ip_match]
      end

      # Request rotation of the live Rack session. Logic paths that cross an
      # authentication or credential boundary use this helper so a missing
      # rack.session.options lever is always visible rather than silently
      # leaving the existing session id in place.
      #
      # The CSRF secrets stay behind with the old id. The response carries a
      # token for the new one (Onetime::Session::CsrfToken).
      #
      # @param security_warning [String] consequence of failing to rotate in the
      #   caller's security context
      # @param customer_id [String, nil] account identifier for log correlation
      # @return [Boolean] whether rotation was requested
      def rotate_session!(security_warning:, customer_id: cust&.extid)
        options = sess.respond_to?(:options) ? sess.options : nil
        if options.nil?
          auth_logger.error '[session] rotation unavailable',
            {
              customer_id: customer_id,
              logic: self.class.name,
              security_warning: security_warning,
            }
          return false
        end

        options[:renew] = true
        Onetime::Session::CsrfToken.drop!(sess)
        true
      end

      # The Rack env keys Onetime::Session::Surface.for_env reads, rebuilt from
      # the strategy metadata (logic classes never see the env). For a logic
      # class that mints an authenticated session itself rather than through
      # a login path, this is what `Onetime::Session::Surface.record(sess, surface_env)`
      # takes so the session carries the same marker a login would stamp.
      #
      # @return [Hash]
      def surface_env
        {
          'onetime.domain_strategy' => domain_strategy,
          'onetime.display_domain' => display_domain,
          'onetime.custom_domain_id' => custom_domain_id,
        }
      end

      # Send (or resend) a verification email.
      #
      # @param customer [Onetime::Customer] the recipient. Defaults to the
      #   request-context `cust`. Unauthenticated flows (e.g. the public
      #   password-reset request) have a nil `cust`, so they MUST pass the
      #   looked-up customer explicitly — otherwise the verification secret binds
      #   to nil and the request 500s.
      #
      # Used by:
      #   - AccountAPI::Logic::Account::CreateAccount (implicit cust)
      #   - Core::Logic::Authentication::AuthenticateSession (implicit cust)
      #   - AccountAPI::Logic::Authentication::ResetPasswordRequest (explicit)
      #
      # The email is sent outside the request: queued for the worker, or handed
      # to a thread when jobs are off. A sign-up that waited for the mail server
      # took longer than one for a registered address, which sends nothing, and
      # so told the caller which addresses are registered (review finding
      # R3-07). A failed delivery is therefore not known here. The worker logs
      # it, and for the thread Onetime::Jobs::Publisher does.
      #
      # @return [true, false, :throttled] true when the email was handed over
      #   for delivery; false when that failed; :throttled when the address
      #   already got its verification email for the window, so nothing was
      #   attempted. :throttled is truthy: a caller that reports a mail failure
      #   compares with false.
      def send_verification_email(_token = nil, customer: cust)
        # One verification email per address per window, whichever path
        # asks (Onetime::Security::VerificationEmailWindow). Checked before
        # the secret is minted, so a skipped send rotates nothing.
        return :throttled unless Onetime::Security::VerificationEmailWindow.claim?(customer&.email)

        msg = format("Thanks for verifying your account. We got you a secret fortune cookie!\n\n\"%s\"", OT::Utils.random_fortune)

        # Not on the expiration timeline: the owner is never warned that their
        # own verification link is about to expire.
        _receipt, secret = Onetime::Receipt.spawn_pair(
          customer&.objid, 24.days, msg, expiration_notifications: false, account_mechanics: true
        )

        secret.verification    = true
        secret.kind            = 'account_verification' # mailbox proof for the owner's current address (#4735)
        secret.custid          = customer.custid
        # The address the welcome email below goes to. Following the link
        # proves that mailbox, which stays the account's own only until the
        # account's address changes (Secret#delivered_to?, #4754 review,
        # round 3).
        secret.delivery_digest = Onetime::Secret.delivery_digest_for(customer.email)
        secret.save

        # The reset_secret field is a related standalone dbkey, writes
        # immediately. e.g. customer:abcd1234:reset_secret
        #
        # The pointer is shared with password recovery. A duplicate signup or
        # an unverified sign-in can resend verification while the holder has a
        # live recovery link out; overwriting the pointer here would fail that
        # link at redemption (ResetPassword checks the pointer). Leave an
        # outstanding recovery pointer alone, and write only while the pointer
        # still holds what was checked: the new link is mailbox proof by its
        # kind and needs no pointer (Customer#mailbox_proof_secret?).
        customer.record_verification_pointer!(secret)

        # @locale can arrive blank ("") from params (see #initialize): an empty
        # string is truthy, so a bare `||` would let it through. (#3812)
        email_locale = locale.to_s.strip.empty? ? OT.default_locale : locale

        begin
          # The secret goes by its identifier: the message can travel as JSON.
          # enqueue_email answers false when it used the thread, which is a
          # hand-over like any other, so its answer is not returned.
          Onetime::Jobs::Publisher.enqueue_email(
            :welcome,
            {
              email_address: customer.email,
              secret: secret.identifier,
              locale: email_locale,
            },
            fallback: :async_thread,
          )
          true
        rescue StandardError => ex
          OT.le "Error sending verification email: #{ex.message}", ex.backtrace
          false
        end
      end

      module ClassMethods
        def normalize_password(password, max_length = 128)
          password.to_s.strip.slice(0, max_length)
        end
      end

      extend ClassMethods
    end
  end
end
