# apps/web/core/views/serializers/authentication_serializer.rb
#
# frozen_string_literal: true

require 'onetime/utils'
require 'onetime/tenant_sso_resolution'
require 'onetime/session/impersonation'
require 'onetime/session/auth_status'

module Core
  module Views
    # Serializes authentication-related data for the frontend
    #
    # Responsible for transforming customer authentication state and
    # associated customer data into a consistent format for frontend consumption.
    module AuthenticationSerializer
      # Serializes authentication data from view variables
      #
      # @param view_vars [Hash] The view variables containing authentication state
      # @return [Hash] Serialized authentication data including customer information
      def self.serialize(view_vars)
        output = output_template

        cust = view_vars['cust']

        # `auth_status` is the statement; `authenticated` and `awaiting_mfa`
        # are compatibility projections computed FROM it, so the three can
        # never disagree (#4462). A client that reads only the booleans sees
        # nothing more permissive than the status says.
        output['auth_status']   = resolve_auth_status(view_vars)
        output['authenticated'] = output['auth_status'] == Onetime::Session::AuthStatus::AUTHENTICATED
        output['awaiting_mfa']  = output['auth_status'] == Onetime::Session::AuthStatus::MFA_PENDING

        # The customerCanonical schema requires either a valid object or null.
        # Never serialize a supplied customer unless the evaluator projection is
        # also authenticated; this is the final defense against stale view inputs.
        output['cust'] = cust.safe_dump if output['authenticated']

        # Only a successful evaluator verdict provides full customer data.
        if output['authenticated']
          sess                     = view_vars['sess']
          output['custid']         = cust.custid
          output['email']          = cust.email
          # customer_since: Formatted date string (e.g., "Mar 21, 2026") - matches Zod schema z.string()
          output['customer_since'] = OT::Utils::TimeUtils.epochdom(cust.created) if cust.created
          output['has_password']   = account_has_password?(sess, cust)

          # Policy axis, independent of credential presence (#3886): whether
          # this account is ALLOWED to hold a local password. Credential
          # presence (has_password) says what exists; this says what policy
          # permits. The frontend combines both: no password + permitted =>
          # "Set password" affordance; no password + not permitted =>
          # SSO-managed empty state.
          output['password_auth_permitted'] = password_auth_permitted?(view_vars)

          # Whether the colonel role is in force for this account, not merely
          # assigned. The server grants system roles only with mailbox proof
          # (AuthorizationPolicies#has_system_role?, #4735), so an account whose
          # role is 'colonel' but whose address lacks that proof gets 403 from
          # every colonel endpoint, as does a request from a host or network
          # that the admin pages refuse (Onetime::AdminReach). The frontend
          # reads this instead of cust.role so it does not offer an Admin area
          # that cannot load. A sign-in past the bound of an admin session does
          # not hide it: the console loads and asks for the password there.
          output['colonel_authority'] = cust.role?(:colonel) && cust.mailbox_verified? &&
                                        Onetime::AdminReach.admin_pages_reachable?

          # Add entitlement preview state for colonels. The planid comes from
          # the request-scoped context (ADR-020) — the same source the
          # entitlement chokepoints consult — so the banner cannot disagree
          # with the entitlements actually served.
          preview_planid = Onetime::EntitlementPreview.context&.dig(:planid)
          if cust.role?(:colonel) && preview_planid
            test_plan_name = resolve_test_plan_name(preview_planid)

            if test_plan_name
              output['entitlement_preview_planid']    = preview_planid
              output['entitlement_preview_plan_name'] = test_plan_name
            end
          end

          # Colonel impersonation banner state. Read from the request-scoped
          # context published by Middleware::ImpersonationContext — the SAME
          # marker that decided which customer `cust` above is — so the banner
          # can never disagree with the session actually being served. Reading
          # the session again here could show a banner for an overlay the
          # resolver had already invalidated (or hide one that is live).
          #
          # Not gated on cust.role?(:colonel): `cust` is the TARGET during an
          # impersonation, so a role gate here would suppress the banner in
          # exactly the case it exists for.
          output['impersonation'] = Onetime::Session::Impersonation.context

        end

        output
      end

      class << self
        # Provides the base template for authentication serializer output
        #
        # @return [Hash] Template with all possible authentication output fields
        def output_template
          {
            'auth_status' => Onetime::Session::AuthStatus::ANONYMOUS,
            'authenticated' => false,
            'awaiting_mfa' => false,
            'has_password' => false,
            'password_auth_permitted' => true,
            'colonel_authority' => false,
            'custid' => nil,
            'cust' => nil,
            'email' => nil,
            'customer_since' => nil,
            'entitlement_preview_planid' => nil,
            'entitlement_preview_plan_name' => nil,
            # nil unless a colonel impersonation is active on this request.
            # Absence is the safe state: no block, no banner, ordinary session.
            'impersonation' => nil,
          }
        end

        # The wire `auth_status` for these view vars.
        #
        # The status comes from Core::Views::InitializeViewVars (the verdict's
        # projection). A caller that supplies no valid status gets one derived
        # from the legacy booleans. Either way `authenticated` is a claim that
        # must be backed by BOTH the verdict projection and its effective
        # customer: a claim missing either degrades to `unavailable`, never to
        # a serialized identity. Compatibility inputs can only withhold.
        #
        # @param view_vars [Hash]
        # @return [String] one of Onetime::Session::AuthStatus::VALUES
        def resolve_auth_status(view_vars)
          status = view_vars['auth_status']
          unless Onetime::Session::AuthStatus::VALUES.include?(status)
            status = if view_vars['authenticated'] == true
                       Onetime::Session::AuthStatus::AUTHENTICATED
                     elsif view_vars['awaiting_mfa'] == true
                       Onetime::Session::AuthStatus::MFA_PENDING
                     else
                       Onetime::Session::AuthStatus::ANONYMOUS
                     end
          end
          return status unless status == Onetime::Session::AuthStatus::AUTHENTICATED
          return status if view_vars['authenticated'] == true && !view_vars['cust'].nil?

          Onetime::Session::AuthStatus::UNAVAILABLE
        end

        # Checks whether the authenticated account has a password: a row in
        # account_password_hashes, or a password from simple mode that is
        # still on the customer record and moves at its first use. The account
        # routes ask for either one before a change
        # (apps/web/auth/config/overrides/password_migration.rb), so the
        # frontend has to show the field for either one. SSO-only accounts
        # have neither.
        #
        # Returns nil (unknown) when the lookup hits a transient database
        # failure rather than a fabricated false — on the wire, false means
        # "SSO-only account" and drives the frontend to hide password/MFA
        # settings. The bootstrap store treats nil as "no information" so a
        # blipped refresh never clobbers a known-good value. Only Sequel
        # errors degrade; programming errors propagate.
        #
        # @param sess [Hash, nil] Session hash containing account_id
        # @param cust [Onetime::Customer, nil] The signed-in customer
        # @return [Boolean, nil] true if account has a password, false if not
        #   (or no session account / auth DB not in this mode), nil when the
        #   lookup failed
        def account_has_password?(sess, cust = nil)
          account_id = sess&.[]('account_id')
          return false unless account_id
          return false unless defined?(Auth::Database)

          db = Auth::Database.connection
          return false unless db

          db[:account_password_hashes].where(id: account_id).any? || !!cust&.has_passphrase?
        rescue Sequel::DatabaseError, Sequel::PoolTimeout => ex
          OT.le "[AuthenticationSerializer] account_has_password? query failed: #{ex.class} account_id=#{account_id}"
          nil
        end

        # Whether policy permits this account to hold a local password (#3886).
        #
        # Password auth is permitted when the install runs full auth mode
        # (Rodauth; simple mode has no password management surface) AND
        # nothing enforces SSO for this request context — neither the
        # app-level restrict_to='sso' mode nor a per-domain enforce_sso_only
        # flag. Consumer accounts on the canonical domain therefore default
        # to true. A domain with SSO configured but NOT enforced also yields
        # true: enforcement is the opt-in, per the issue's decision.
        #
        # Never keyed on "is SSO" — an account may hold a password AND SSO
        # identities (hybrid), and the two axes stay independent.
        #
        # @param view_vars [Hash] View variables with request context
        # @return [Boolean] true if the account may set/keep a local password
        def password_auth_permitted?(view_vars)
          auth_config = Onetime.auth_config
          return false unless auth_config&.full_enabled?
          return false if auth_config.restrict_to == 'sso'

          !tenant_sso_enforced?(view_vars)
        end

        # Per-domain SSO enforcement, mirroring the tenant resolution in
        # ConfigSerializer#build_sso_config (which emits the same signal to
        # the frontend as features.sso.enforce_sso_only). Enforcement only
        # counts when the tenant SSO config is actually available — a
        # disabled or unavailable config cannot lock accounts to an IdP.
        #
        # Fails CLOSED on resolution errors: a custom-domain request whose
        # policy cannot be read reports "enforced", so the affordance is not
        # advertised where it may be forbidden (Greptile review, PR #3938).
        # Operator hosts are NOT exempt from the lookup — DomainStrategy
        # publishes display_domain unconditionally (canonical fallback), so a
        # canonical request walks the same ladder, and a record keyed on the
        # operator's own host must still narrow (ADR-024). What they are
        # exempt from is the SENTINEL: TenantSsoResolution answers nil, not
        # DOMAIN_READ_FAILED, when the read fails on :canonical/:subdomain,
        # so a storage blip cannot hide the password form from consumer
        # accounts on the canonical /signin. Note this flag
        # only gates UI affordances — actual sign-in enforcement lives in the
        # signin routes (restrict_to resolution / Base#signin_enabled?).
        #
        # @param view_vars [Hash] View variables with request context
        # @return [Boolean] true if this request's domain enforces SSO-only
        # Resolution is the request-scoped Onetime::TenantSsoResolution — the
        # SAME object ConfigSerializer#resolve_tenant_sso_config answers from,
        # so the password affordance and the SSO button cannot be computed
        # from two different reads of the tenant's SsoConfig.
        def tenant_sso_enforced?(view_vars)
          resolution = Onetime::TenantSsoResolution.from_view_vars(view_vars)
          # Tri-state handling (#4157): failed domain read → enforce (below).
          return true if resolution.domain_read_failed?

          config = resolution.sso_config
          return false unless config

          config.enforce_sso_only?
        rescue Redis::BaseError
          # Tri-state handling (#4157): failed read → enforce SSO (narrowest
          # surface for password_auth_permitted?). This hides the password
          # form during a blip rather than showing it on a tenant that may
          # have disabled local passwords.
          true
        end

        # Resolve test plan name from Billing::Plan cache or config
        #
        # Uses centralized fallback loader to try Stripe cache first,
        # then billing.yaml config for development/standalone environments.
        #
        # @param test_planid [String] Plan ID to resolve
        # @return [String, nil] Plan name or nil if not found
        def resolve_test_plan_name(test_planid)
          result = ::Billing::Plan.load_with_fallback(test_planid)
          result[:plan]&.name || result[:config]&.dig(:name)
        end
      end

      SerializerRegistry.register(self)
    end
  end
end
