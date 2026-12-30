# apps/web/auth/operations/audit_tenant_email_domains.rb
#
# frozen_string_literal: true

require 'auth/lib/logging'
require_relative 'tenant_signup_provenance'

module Auth
  module Operations
    # Operator audit, and on request repair, of tenant SSO identities whose
    # account address lies outside every email domain the tenant organization
    # has proven (RISK-2026-10-10-01, #4734).
    #
    # THE PROBLEM
    # -----------
    # Before #4734 a tenant's identity provider could mint a verified account
    # for any address that had no OTS account yet; the allowlist did not help
    # (the tenant sets it, and an empty list is allow-all). The gate added by
    # #4734 runs in before_omniauth_create_account, so it refuses NEW
    # creations only. An identity bound before the gate keeps signing in, and
    # hooks/login.rb records it as `omniauth_tenant_email_domain_unverified`
    # with `outcome: signed_in` — which lists only the accounts that sign in
    # again. This operation walks the identity table instead, so an operator
    # sees every such binding, including the dormant ones.
    #
    # WHAT IT READS
    # -------------
    # The account_identities rows keyed by THIS domain's provider route and the
    # issuer the live callback writes for it (the same derivation as
    # BackfillTenantIssuer, plus SAML: "<domain_id>|<EntityID>"). The scan is
    # issuer-exact: rows that BackfillTenantIssuer stamped through its issuer
    # override are read only when the same value is given as issuer_override,
    # which replaces the derived issuer and nothing else. For each row the
    # account's address is compared with the proven set by the rule that the
    # login gate uses (Organization#owns_email_domain_through?). The proven
    # set is read once per run (#proven_email_domains), so every row of a run
    # is judged against the same set and the organization's domain records
    # are loaded once rather than once per row.
    #
    # WHAT UNLINK CHANGES, AND WHAT IT DOES NOT
    # -----------------------------------------
    # `unlink: true` deletes the identity row and nothing else. The account and
    # its Customer stay: the address owner can still claim the account through
    # a canonical-host password reset, and the tenant identity can no longer
    # sign in to it. A later tenant sign-in asserting that address is refused:
    # the account exists, and an unauthenticated tenant callback never links
    # by email (H-3). No Customer verification field is touched; that is the
    # subject of #4735.
    #
    # PROVENANCE GATE (never bypassed for an unlink)
    # ----------------------------------------------
    # For oidc and entra_id the identity key (provider, issuer, uid) is shared
    # by every tenant that names the same IdP, and by the platform surface when
    # the install-wide provider is that IdP. A row under this tenant's issuer
    # may therefore have been bound somewhere else. Only a row whose Customer
    # carries signup_domain_id == this domain's identifier (set once when the
    # account is created, never rewritten) and does not come from a password
    # sign-up is unlinked. A password sign-up on this domain records the same
    # identifier (#4980), so there it does not say that the tenant's SSO
    # created the account (TenantSignupProvenance). Any other outside row is
    # reported as :skipped_ambiguous_origin for manual review. SAML keys are
    # domain-scoped by construction, but the gate is applied uniformly.
    #
    # Dry-run by default; idempotent; one Result per row, never raising on a
    # per-row problem.
    #
    class AuditTenantEmailDomains
      include Onetime::LoggerMethods

      IDENTITIES_TABLE = :account_identities

      # provider_type values whose live tenant callback resolves a tenant-scoped
      # issuer, and therefore the only ones this operation reads rows for. Any
      # other value (a pre-#3902 github/google record) resolves to the ''
      # sentinel at callback time and is refused on tenant surfaces
      # (refuse_issuerless_on_tenant?), so there is nothing to audit — with or
      # without an issuer override. One branch of resolve_issuer per entry.
      AUDITABLE_PROVIDER_TYPES = %w[oidc entra_id saml].freeze

      # Statuses an unlink run may leave a row in, for callers that tally.
      STATUSES = [
        :inside, :outside, :would_unlink, :unlinked, :skipped_ambiguous_origin, :skipped_no_account, :error
      ].freeze

      Result = Struct.new(
        :status,
        :account_id,
        :uid,
        :customer_extid,
        :email_obscured,
        :asserted_domain,
        :provider,
        :issuer,
        :organization_extid,
        :message,
        keyword_init: true,
      )

      attr_reader :domain, :organization, :provider, :issuer, :dry_run, :unlink, :sso_enabled

      # Which setting requires a verified email domain for new accounts on
      # this domain (SsoConfig#verified_email_domain_requirement): :install,
      # :domain, or nil when the rule is off. With the rule off, rows
      # reported outside are not refused at sign-in and more can be created.
      attr_reader :requirement

      def sso_enabled?
        @sso_enabled
      end

      # @param domain [Onetime::CustomDomain] the tenant domain whose identities
      #   are audited
      # @param unlink [Boolean] when true, outside rows that pass the provenance
      #   gate are deleted (subject to dry_run)
      # @param dry_run [Boolean] when true (default), writes nothing and reports
      #   what WOULD happen
      # @param issuer_override [String, nil] operator override for the issuer
      #   half of the identity key. When present and non-blank it is used in
      #   place of the derived value, for every auditable provider type
      #   (AUDITABLE_PROVIDER_TYPES; any other is refused either way), so the rows
      #   that BackfillTenantIssuer stamped through its own override can be
      #   read; pass the value given there. It selects which rows are read
      #   and relabels nothing.
      def initialize(domain:, unlink: false, dry_run: true, issuer_override: nil)
        @domain  = domain
        @unlink  = unlink
        @dry_run = dry_run
        @db      = Auth::Database.connection
        raise Onetime::Problem, 'Auth database unavailable (simple auth mode?)' unless @db

        @organization = domain.primary_organization
        raise Onetime::Problem, "Domain #{domain.display_domain} has no primary organization" unless @organization

        sso_config = domain.sso_config
        raise Onetime::Problem, "Domain #{domain.display_domain} has no SSO config" unless sso_config

        @provider    = resolve_provider(sso_config)
        @issuer      = resolve_issuer(sso_config, issuer_override)
        @sso_enabled = sso_config.enabled?
        @requirement = sso_config.verified_email_domain_requirement
      end

      # The identity rows this tenant's callback would match: provider route +
      # issuer, ordered by id for stable, resumable runs.
      #
      # @return [Array<Hash>] Sequel row hashes (symbol keys)
      def candidate_identities
        identities_ds
          .where(provider: provider, issuer: issuer)
          .order(:id)
          .all
      end

      # The proven set the login gate on this domain consults
      # (Organization#proven_email_domains_through: the audited domain, while
      # its own ownership is proven, plus the organization's verified
      # domains), read on first use and kept for the run. An address is
      # judged with Organization#owns_email_domain? over this set. The login
      # gate gives the same answer, except for a domain that the domain name
      # indexes do not lead to: this set has it and the gate refuses it
      # (Organization#verified_domains_covering).
      #
      # @return [Array<Onetime::CustomDomain>]
      def proven_email_domains
        @proven_email_domains ||= organization.proven_email_domains_through(domain)
      end

      # Classify one row and, when asked and allowed, unlink it.
      #
      #   no accounts row / blank email          -> :skipped_no_account
      #   address inside the proven set          -> :inside
      #   outside, provenance != this domain's SSO -> :skipped_ambiguous_origin
      #   outside, not unlinking                 -> :outside
      #   outside, unlinking, dry run            -> :would_unlink
      #   outside, unlinking, live               -> :unlinked (or :error)
      #
      # @param row [Hash] a candidate row from candidate_identities
      # @return [Result]
      def process_identity(row)
        account_id = row[:account_id]
        uid        = row[:uid]
        email      = account_email(account_id)

        if email.nil?
          return result(
            :skipped_no_account,
            account_id,
            uid,
            nil,
            nil,
            'No accounts row (or no address) for account_id — orphan identity row',
          )
        end

        asserted_domain = email.split('@').last.to_s
        customer        = resolve_customer(account_id)
        obscured        = OT::Utils.obscure_email(email)

        if organization.owns_email_domain?(asserted_domain, domains: proven_email_domains)
          return result(
            :inside,
            account_id,
            uid,
            customer,
            asserted_domain,
            'Address lies inside a domain the organization has proven',
            obscured: obscured,
          )
        end

        objection = TenantSignupProvenance.objection(customer, domain)
        if objection
          return result(
            :skipped_ambiguous_origin,
            account_id,
            uid,
            customer,
            asserted_domain,
            "Address is outside the proven set and #{objection}; the row may have been linked " \
            'later, or bound by the platform or another tenant on the same issuer — left ' \
            'untouched for manual review',
            obscured: obscured,
          )
        end

        unless unlink
          return result(
            :outside,
            account_id,
            uid,
            customer,
            asserted_domain,
            'Address is outside every domain the organization has proven (bound before #4734); ' \
            're-run with --unlink to remove the identity',
            obscured: obscured,
          )
        end

        unlink_identity(row, account_id, uid, customer, asserted_domain, obscured)
      end

      # @yield [scanned, total] optional progress callback
      # @return [Array<Result>]
      def call
        rows  = candidate_identities
        total = rows.size

        rows.each_with_index.map do |row, idx|
          yield(idx + 1, total) if block_given?
          process_identity_safely(row)
        end
      end

      private

      def identities_ds
        @db[IDENTITIES_TABLE]
      end

      # The provider column the live tenant callback writes is the platform
      # ROUTE NAME (see BackfillTenantIssuer#resolve_provider).
      def resolve_provider(sso_config)
        provider = sso_config.platform_route_name.to_s
        raise Onetime::Problem, "SSO config for #{domain.display_domain} has no provider route name" if provider.empty?

        provider
      end

      # The issuer half of this tenant's identity key, as resolve_issuer
      # (features/omniauth.rb) writes it at callback time:
      #   oidc     -> sso_config.issuer, byte-exact
      #   entra_id -> https://login.microsoftonline.com/{tenant_id}/v2.0
      #   saml     -> "<domain_id>|<IdP EntityID>" (Saml.tenant_issuer), with
      #               the domain's ownership generation once it was transferred
      # Any other provider_type is refused first, override or not (as the
      # issuer backfill refuses saml): the live callback resolves no
      # tenant-scoped issuer for it, so no row under this domain's key exists.
      # A non-blank override wins over all three, stripped and otherwise
      # byte-exact, so the rows BackfillTenantIssuer stamped through --issuer
      # can be read under the same value. SAML is eligible here, unlike the
      # issuer backfill: nothing is relabelled, the rows under the tenant's
      # own key are read and, at most, deleted.
      def resolve_issuer(sso_config, override = nil)
        provider_type = sso_config.provider_type.to_s
        unless AUDITABLE_PROVIDER_TYPES.include?(provider_type)
          raise Onetime::Problem,
            "provider_type '#{provider_type}' has no tenant-scoped issuer; nothing to audit"
        end

        override = override.to_s.strip
        return override unless override.empty?

        resolved =
          case provider_type
          when 'oidc'
            sso_config.issuer.to_s
          when 'entra_id'
            tenant_id = sso_config.tenant_id.to_s
            raise Onetime::Problem, "Entra SSO config for #{domain.display_domain} has no tenant_id" if tenant_id.empty?

            "https://login.microsoftonline.com/#{tenant_id}/v2.0"
          when 'saml'
            entity_id = sso_config.reveal_saml_field(:idp_entity_id)
            raise Onetime::Problem, "SAML SSO config for #{domain.display_domain} has no IdP EntityID" if entity_id.empty?

            Onetime::SsoProvider::Saml.tenant_issuer(domain.identifier, entity_id, generation: domain.ownership_generation)
          end

        if resolved.to_s.strip.empty?
          raise Onetime::Problem,
            "Could not resolve an issuer for #{domain.display_domain} (provider_type=#{provider_type})"
        end

        resolved
      end

      def process_identity_safely(row)
        process_identity(row)
      rescue StandardError => ex
        OT.le "[AuditTenantEmailDomains] Error processing identity #{row[:id]}: #{ex.message}"
        result(:error, row[:account_id], row[:uid], nil, nil, ex.message)
      end

      def unlink_identity(row, account_id, uid, customer, asserted_domain, obscured)
        if dry_run
          return result(
            :would_unlink,
            account_id,
            uid,
            customer,
            asserted_domain,
            "Would delete identity row #{row[:id]} (account keeps its address and credentials)",
            obscured: obscured,
          )
        end

        deleted = @db.transaction do
          identities_ds.where(id: row[:id], provider: provider, issuer: issuer, uid: uid).delete
        end

        unless deleted == 1
          OT.le "[AuditTenantEmailDomains] Expected to delete 1 row for identity #{row[:id]} " \
                "but deleted #{deleted} (concurrent change?); re-run"
          return result(
            :error,
            account_id,
            uid,
            customer,
            asserted_domain,
            "Unlink affected #{deleted} rows (expected 1) — concurrent change on identity row #{row[:id]}; re-run",
            obscured: obscured,
          )
        end

        Auth::Logging.log_auth_event(
          :omniauth_tenant_identity_unlinked,
          level: :warn,
          domain_id: domain.identifier,
          org_id: organization.objid,
          account_id: account_id,
          customer_extid: customer&.extid,
          provider: provider,
          email: obscured,
          asserted_domain: asserted_domain,
          reason: :email_domain_unverified,
          actor: 'cli',
        )
        OT.info "[AuditTenantEmailDomains] Unlinked identity #{row[:id]} " \
                "(account #{account_id}, #{obscured}) from #{domain.display_domain}"

        result(
          :unlinked,
          account_id,
          uid,
          customer,
          asserted_domain,
          "Deleted identity row #{row[:id]}; the account keeps its address and credentials",
          obscured: obscured,
        )
      end

      # The address on the accounts row: what the gate would have judged, and
      # what the Customer mirror was created from. Nil for an orphan row.
      def account_email(account_id)
        email = @db[:accounts].where(id: account_id).get(:email).to_s.strip.downcase
        email.empty? ? nil : email
      end

      def resolve_customer(account_id)
        extid = @db[:accounts].where(id: account_id).get(:external_id)
        return nil if extid.to_s.empty?

        Onetime::Customer.find_by_extid(extid)
      rescue StandardError => ex
        OT.le "[AuditTenantEmailDomains] Failed to resolve customer for account #{account_id}: #{ex.message}"
        nil
      end

      def result(status, account_id, uid, customer, asserted_domain, message, obscured: nil)
        Result.new(
          status: status,
          account_id: account_id,
          uid: uid,
          customer_extid: customer&.extid,
          email_obscured: obscured,
          asserted_domain: asserted_domain,
          provider: provider,
          issuer: issuer,
          organization_extid: organization.extid,
          message: message,
        )
      end
    end
  end
end
