# apps/web/auth/operations/backfill_tenant_issuer.rb
#
# frozen_string_literal: true

require_relative 'tenant_signup_provenance'

module Auth
  module Operations
    # Operator-authoritative, one-time backfill of the `issuer` column on legacy
    # tenant SSO identities (#3840 Phase 1 / #3838 item 5).
    #
    # THE PROBLEM
    # -----------
    # Migration 008 re-keyed account_identities from (provider, uid) to
    # (provider, issuer, uid) and backfilled every pre-existing row to the
    # sentinel issuer '' (empty string, never NULL). `provider` is the SHARED
    # strategy route name ('oidc', 'entra') across every tenant, so issuer is the
    # only discriminator between tenants.
    #
    # The read path (features/omniauth.rb#lookup_identity, "Approach A") lets a
    # PLATFORM callback fall back to the '' row and self-heal it, but a TENANT
    # callback is issuer-EXACT and NEVER touches the '' row — that fallback IS the
    # item-5 takeover. Consequence: a tenant SSO user who existed BEFORE migration
    # 008 has only a (provider, '', uid) row, the tenant callback resolves a real
    # (non-'') issuer, the exact lookup misses, and they are LOCKED OUT
    # (account_from_omniauth finds the account by email and refuses to auto-link).
    #
    # THE FIX (this operation)
    # ------------------------
    # Stamp the authoritative issuer onto those legacy '' rows so the exact tenant
    # lookup matches — the sanctioned, operator-driven alternative to a read-path
    # grace. It NEVER weakens the tenant invariant; it just makes the pre-008 rows
    # look like rows a post-008 tenant login would have written.
    #
    # SECURITY: scoping is per-row and passes TWO fail-closed gates before any
    # write (a blanket "(provider, '') -> issuer" is a cross-tenant takeover
    # because `provider` is shared):
    #
    #   1. DOMAIN-SCOPE gate. The account's active OrganizationMembership must be
    #      permitted to access THIS domain (membership.can_access_domain?(domain)).
    #      One org can host many custom domains, each with its own SsoConfig/issuer;
    #      SSO members are domain-scoped by default (JoinDomainOrganization sets
    #      domain_scope_id = domain.objid unless grant_org_scope?). A plain
    #      organization.member? check ignores that scope and would stamp Domain B's
    #      issuer onto a Domain-A-scoped member's row — a scoped item-5 collision.
    #
    #   2. PROVENANCE gate. customer.signup_domain_id (set once at signup from
    #      custom_domain.identifier, never rewritten) must equal THIS domain's
    #      identifier, and the account must not come from a password sign-up
    #      (TenantSignupProvenance). Org membership alone cannot tell a tenant-IdP-minted '' row
    #      from a platform-IdP-minted one (same shared route, both issuer=''):
    #      stamping a platform-minted row with the tenant issuer would strip its
    #      '' self-heal and break that user's platform login. A blank/mismatched
    #      signup_domain_id fails closed -> :skipped_ambiguous_origin (operator
    #      follows up manually). So does a matching one on an account whose
    #      provisioning_origin is a password sign-up: that records the domain too
    #      (#4980), and the '' row was linked to it later, by this tenant or by
    #      another surface. provisioning_origin serves only to exclude: it is
    #      'sso_jit' for every SSO surface and blank on older SSO accounts, so it
    #      cannot be required.
    #
    #   0. MULTIPLE-CANDIDATES gate (checked FIRST in process_identity, alongside
    #      GATEs 1/2). Because `provider` is shared, one account can own MORE THAN
    #      ONE legacy '' row under it (e.g. a tenant-minted row AND a platform-minted
    #      one, both on the 'oidc' route). GATE 2 keys on the single per-customer
    #      signup_domain_id, so it passes ALL of that account's rows alike and cannot
    #      say which the tenant minted. Rather than stamp the wrong one (stripping a
    #      '' self-heal and breaking that login), every one of the account's rows is
    #      flagged :skipped_multiple_candidates and left for manual review — closing
    #      the last soft-spot where safety relied on an operator spotting a duplicate
    #      account_id in the dry-run.
    #
    # Only providers whose resolved issuer is non-'' (oidc, entra_id) can lock a
    # user out. Issuerless providers (google/github) resolved to the '' sentinel,
    # so a legacy '' row still matched the exact lookup — those users were never
    # locked out and this operation refuses to run for them. As of #3902 those
    # provider types are no longer configurable on the tenant surface at all
    # (SsoConfig::PROVIDER_TYPES is oidc/entra_id/saml only), so the eligibility
    # guard below is a defense-in-depth check against pre-#3902 stored records.
    #
    # saml (#4450) is refused outright, --issuer or not. See
    # ISSUER_BEARING_PROVIDER_TYPES: the uids this operation relabels are OAuth
    # `sub` values, and a SAML NameID is a different namespace, so stamping the
    # SAML issuer onto them would let a NameID that collides with an old `sub`
    # sign in as that account.
    #
    # Idempotent, dry-run by default (`run: false` previews and writes
    # nothing; `run: true` applies), reporting counts rather than raising on
    # per-row skips -- the conventions shared by the other operator-run
    # backfills under this namespace.
    #
    class BackfillTenantIssuer
      include Onetime::LoggerMethods

      # Sentinel issuer used by migration 008 for all pre-existing rows. Must stay
      # in lockstep with Auth::Config::Features::OmniAuth::ISSUER_SENTINEL.
      ISSUER_SENTINEL = ''

      IDENTITIES_TABLE = :account_identities

      # provider_type values this operation will stamp: the live callback
      # resolves a REAL (non-sentinel) issuer for them, so a pre-008 tenant
      # user can be locked out, AND the uid namespace of the legacy '' rows is
      # the same one the live callback writes. Issuerless OAuth2 providers
      # (google, github) resolved to '' — their legacy rows already matched —
      # and since #3902 they are no longer configurable tenant provider types.
      # Kept as an explicit local constant: the guard exists to refuse
      # pre-#3902 stored records, independent of what the model accepts.
      #
      # 'saml' (#4450) is deliberately ABSENT, and is refused even with an
      # --issuer override. It is issuer-bearing (its identities are keyed on
      # "<domain_id>|<EntityID>", never on ''), but that is not the question:
      # every legacy '' row on a shared route holds an OAuth/OIDC `sub` from
      # the provider the domain used BEFORE the switch, while a SAML identity's
      # uid is a NameID — a different namespace that the IdP, not this app,
      # assigns. Relabelling those rows with the SAML issuer would let any SAML
      # principal whose NameID happens to equal an old `sub` resolve to that
      # account: an account-takeover primitive minted by an ops command.
      # Tenant SAML postdates migration 008, so there are no legitimate SAML
      # '' rows to repair; a provider switch TO saml needs an explicit
      # per-account subject -> NameID mapping, which this tool is not.
      # Tripwire: domain_sso_config_spec asserts this list is
      # PROVIDER_TYPES - ['saml'] so a future provider type is classified here.
      ISSUER_BEARING_PROVIDER_TYPES = %w[oidc entra_id].freeze

      Result = Struct.new(
        :status,
        :account_id,
        :uid,
        :customer_extid,
        :email_obscured,
        :provider,
        :issuer,
        :organization_extid,
        :message,
        keyword_init: true,
      )

      attr_reader :domain, :organization, :provider, :issuer, :dry_run, :sso_enabled

      # Whether the domain's SsoConfig is currently enabled. Non-fatal: a disabled
      # config is a legitimate backfill target (operator may be repairing before
      # re-enabling), but callers should surface it so an operator can confirm
      # they meant to backfill an inactive domain.
      def sso_enabled?
        @sso_enabled
      end

      # @param domain [Onetime::CustomDomain] the tenant domain whose legacy SSO
      #   identities are being backfilled.
      # @param issuer [String, nil] operator OVERRIDE for the issuer to stamp.
      #   Needed for Entra, where the live `iss` is
      #   https://login.microsoftonline.com/{tenant_id}/v2.0 and may differ from
      #   any stored field. When present (and non-blank) it wins over the
      #   config-derived value for every provider this operation accepts; it
      #   does NOT make a saml domain eligible (see ISSUER_BEARING_PROVIDER_TYPES).
      # @param dry_run [Boolean] when true (default), writes nothing and reports
      #   what WOULD happen.
      def initialize(domain:, issuer: nil, dry_run: true)
        @domain  = domain
        @dry_run = dry_run
        @db      = Auth::Database.connection
        raise Onetime::Problem, 'Auth database unavailable (simple auth mode?)' unless @db

        @organization = domain.primary_organization
        raise Onetime::Problem, "Domain #{domain.display_domain} has no primary organization" unless @organization

        sso_config = domain.sso_config
        raise Onetime::Problem, "Domain #{domain.display_domain} has no SSO config" unless sso_config

        @provider    = resolve_provider(sso_config)
        @issuer      = resolve_issuer(sso_config, issuer)
        @sso_enabled = sso_config.enabled?

        unless @sso_enabled
          OT.li "[BackfillTenantIssuer] WARNING: SSO config for #{domain.display_domain} is DISABLED; " \
                'backfilling identities for an inactive domain.'
        end
      end

      # Enumerate the legacy '' identity rows for this domain's provider. These
      # are the candidates — scoping/conflict decisions happen per row in
      # process_identity. Ordered by id for stable, resumable runs.
      #
      # @return [Array<Hash>] Sequel row hashes (symbol keys)
      def candidate_identities
        identities_ds
          .where(provider: provider, issuer: ISSUER_SENTINEL)
          .order(:id)
          .all
      end

      # Process a single legacy identity row. All fail-closed gates (0/1/2) are
      # enforced HERE so the primitive is self-safe for any caller — #call, the
      # specs, and any future direct/resume caller alike.
      #
      # Decision order (every gate runs BEFORE any write):
      #   0. MULTIPLE-CANDIDATES gate: account owns >1 legacy '' row under the
      #      shared provider route                         -> :skipped_multiple_candidates
      #   1. No resolvable customer for account_id        -> :skipped_no_customer
      #   2. DOMAIN-SCOPE gate: no active membership scoped to this domain
      #                                                   -> :skipped_out_of_scope
      #   3. PROVENANCE gate: signup_domain_id != this domain's identifier, or
      #      the account came from a password sign-up      -> :skipped_ambiguous_origin
      #   4. Conflicting exact (provider, issuer, uid) row:
      #        - same account_id      -> dedupe the stale '' row (:deduped)
      #        - different account_id  -> :error (manual account merge required)
      #   5. Otherwise                                    -> stamp issuer (:stamped)
      #
      # @param row [Hash] a candidate row from candidate_identities
      # @return [Result]
      def process_identity(row)
        account_id = row[:account_id]
        uid        = row[:uid]

        # GATE 0 — multiple candidates. `provider` is the SHARED strategy route, so
        # one account can own more than one legacy '' row under it (e.g. a tenant-
        # minted row AND a platform-minted one). GATEs 1/2 below are account-level
        # facts (membership, signup_domain_id) and evaluate every one of the
        # account's '' rows identically — so they cannot tell which the tenant
        # minted. Refuse the whole account fail-closed rather than stamp the wrong
        # row and strip its '' self-heal. A LIVE count (not a #call snapshot) keeps
        # the check row-local so a direct caller can't bypass it; safe because a
        # stamp/dedupe only ever REMOVES a row from the '' set (never adds one), and
        # only for a single-candidate account, so counts never race upward mid-run.
        sentinel_candidates = identities_ds
          .where(provider: provider, issuer: ISSUER_SENTINEL, account_id: account_id)
          .count
        return skip_multiple_candidates(row, sentinel_candidates) if sentinel_candidates > 1

        customer = resolve_customer(account_id)
        unless customer
          return result(
            :skipped_no_customer,
            account_id,
            uid,
            nil,
            'No customer resolvable from account_id (orphan identity row)',
          )
        end

        obscured = OT::Utils.obscure_email(customer.email)

        # GATE 1 — domain scope. The account's membership must be active AND
        # permitted to access THIS domain (org-scoped members pass; a member
        # scoped to a DIFFERENT domain in the same org does not). Fail closed on
        # a missing/inactive membership.
        membership = Onetime::OrganizationMembership.find_by_org_customer(organization.objid, customer.objid)
        unless membership&.active? && membership.can_access_domain?(domain)
          return result(
            :skipped_out_of_scope,
            account_id,
            uid,
            customer,
            'No active membership scoped to this domain — left untouched',
            obscured: obscured,
          )
        end

        # GATE 2 — provenance. Only stamp rows minted by THIS domain's tenant IdP.
        # signup_domain_id is captured once from custom_domain.identifier and never
        # rewritten; a blank/mismatched value means the '' row may be platform- (or
        # other-domain-) minted, so stamping would break its self-heal. A password
        # sign-up on this domain records the same value, so it proves nothing about
        # the '' row either. Fail closed.
        objection = TenantSignupProvenance.objection(customer, domain)
        if objection
          return result(
            :skipped_ambiguous_origin,
            account_id,
            uid,
            customer,
            "#{objection} — origin ambiguous, left untouched for manual review",
            obscured: obscured,
          )
        end

        exact = identities_ds.first(provider: provider, issuer: issuer, uid: uid)
        if exact
          return dedupe_identity(row, exact, account_id, uid, customer, obscured) if exact[:account_id] == account_id

          return result(
            :error,
            account_id,
            uid,
            customer,
            "Conflict: exact (provider, issuer, uid) row #{exact[:id]} belongs to a DIFFERENT account " \
            "(#{exact[:account_id]}). Two accounts claim the same identity under this issuer; " \
            'manual account merge required — NOT auto-resolved.',
            obscured: obscured,
          )
        end

        stamp_identity(row, account_id, uid, customer, obscured)
      end

      # Iterate every candidate, returning one Result per row. Each mutation is
      # its own transaction, so one row's failure never rolls back prior successes
      # (a re-run is idempotent and recovers).
      #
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

      # The provider column value the live tenant callback writes is the platform
      # ROUTE NAME (omniauth_tenant.rb#inject_tenant_credentials deletes :name, so
      # the strategy keeps its platform-registered route). Not the domain extid.
      def resolve_provider(sso_config)
        provider = sso_config.platform_route_name.to_s
        raise Onetime::Problem, "SSO config for #{domain.display_domain} has no provider route name" if provider.empty?

        provider
      end

      # Resolve the issuer to stamp so it equals what resolve_issuer produces at
      # live callback time:
      #   - saml               -> REFUSED before anything else, override or
      #                           not: the legacy '' uids are OAuth `sub`s and
      #                           a NameID is a different namespace (see
      #                           ISSUER_BEARING_PROVIDER_TYPES).
      #   - override present   -> the override (wins for every accepted provider)
      #   - oidc               -> sso_config.issuer (injected into strategy
      #                           options; resolve_issuer precedence #1). NOT
      #                           normalized — must byte-match the live value.
      #   - entra_id           -> https://login.microsoftonline.com/{tenant_id}/v2.0
      #                           (the validated `iss`; resolve_issuer precedence
      #                           #2 via omniauth_token_issuer). DERIVED — verify
      #                           against IdP metadata before --confirm, or pass
      #                           --issuer.
      #   - anything else      -> a pre-#3902 issuerless record (google/github,
      #                           since removed from PROVIDER_TYPES) resolved to
      #                           '' at callback, so no lockout; refuse (nothing
      #                           to backfill).
      def resolve_issuer(sso_config, override)
        provider_type = sso_config.provider_type.to_s

        raise Onetime::Problem, saml_refusal_message if provider_type == 'saml'

        override = override.to_s.strip
        return override unless override.empty?

        unless ISSUER_BEARING_PROVIDER_TYPES.include?(provider_type)
          raise Onetime::Problem,
            "provider_type '#{provider_type}' resolves to the '' sentinel issuer at callback time, " \
            'so its legacy identity rows already match the exact lookup — these users are NOT locked ' \
            'out and there is nothing to backfill.'
        end

        resolved =
          case provider_type
          when 'oidc'
            sso_config.issuer.to_s
          when 'entra_id'
            tenant_id = sso_config.tenant_id.to_s
            if tenant_id.empty?
              raise Onetime::Problem,
                "Entra SSO config for #{domain.display_domain} has no tenant_id; pass --issuer explicitly " \
                '(live `iss` is https://login.microsoftonline.com/{tenant_id}/v2.0).'
            end
            "https://login.microsoftonline.com/#{tenant_id}/v2.0"
          end

        if resolved.to_s.strip.empty?
          raise Onetime::Problem,
            "Could not resolve a non-empty issuer for #{domain.display_domain} " \
            "(provider_type=#{provider_type}); pass --issuer explicitly."
        end

        resolved
      end

      # Why a saml domain is refused (with or without --issuer). Spelled out
      # for the operator because the refusal is a policy, not a missing field:
      # there is nothing they can pass to make it proceed.
      def saml_refusal_message
        "provider_type 'saml' is not eligible for this backfill (--issuer does not change that): " \
          "the legacy '' identity rows under route '#{provider}' hold OAuth/OIDC `sub` values from the " \
          "provider #{domain.display_domain} used before, and a SAML identity's uid is a NameID — a " \
          'different subject namespace. Stamping the SAML issuer onto those rows would let any SAML ' \
          'principal whose NameID equals an old `sub` sign in as that account. Tenant SAML postdates ' \
          "migration 008, so no legitimate saml '' rows exist; moving a domain to saml needs an explicit " \
          'per-account subject -> NameID mapping, which this command does not perform.'
      end

      def process_identity_safely(row)
        process_identity(row)
      rescue StandardError => ex
        OT.le "[BackfillTenantIssuer] Error processing identity #{row[:id]}: #{ex.message}"
        result(:error, row[:account_id], row[:uid], nil, ex.message)
      end

      # GATE 0 outcome: this account owns >1 legacy '' row under the shared provider
      # route, so no per-row gate can safely pick which to stamp (see the
      # MULTIPLE-CANDIDATES note in the class docs). Report and leave EVERY one of
      # its rows untouched; an operator disambiguates by inspecting each uid. Each
      # such row hits this independently, so all of the account's rows are refused.
      def skip_multiple_candidates(row, candidate_count)
        customer = resolve_customer(row[:account_id])
        obscured = customer && OT::Utils.obscure_email(customer.email)
        result(
          :skipped_multiple_candidates,
          row[:account_id],
          row[:uid],
          customer,
          "Account owns #{candidate_count} legacy '' rows under provider '#{provider}' (a shared " \
          'strategy route); the per-customer provenance gate cannot distinguish this tenant\'s row ' \
          'from a platform/other-domain row — left untouched for manual review (inspect each uid).',
          obscured: obscured,
        )
      end

      # Stamp the resolved issuer onto a legacy '' row. The issuer='' guard in the
      # WHERE makes the write idempotent (a concurrent stamp can't double-apply).
      def stamp_identity(row, account_id, uid, customer, obscured)
        if dry_run
          return result(
            :would_stamp,
            account_id,
            uid,
            customer,
            "Would stamp issuer '#{issuer}' onto legacy identity row #{row[:id]}",
            obscured: obscured,
          )
        end

        updated = @db.transaction do
          identities_ds
            .where(id: row[:id], issuer: ISSUER_SENTINEL)
            .update(issuer: issuer)
        end

        # Scan-to-write race guard: the '' row must have been updated exactly
        # once. Zero means it changed under us (already stamped/deduped) — do NOT
        # report :stamped for a no-op, which would corrupt the audit trail.
        unless updated == 1
          OT.le "[BackfillTenantIssuer] Expected to stamp 1 row for identity #{row[:id]} " \
                "but updated #{updated} (concurrent change?); left untouched — re-run"
          return result(
            :error,
            account_id,
            uid,
            customer,
            "Stamp affected #{updated} rows (expected 1) — concurrent change on identity row #{row[:id]}; re-run",
            obscured: obscured,
          )
        end

        OT.info "[BackfillTenantIssuer] Stamped issuer onto identity #{row[:id]} " \
                "(account #{account_id}, #{obscured}) for #{domain.display_domain}"
        result(
          :stamped,
          account_id,
          uid,
          customer,
          "Stamped issuer '#{issuer}' onto identity row #{row[:id]}",
          obscured: obscured,
        )
      end

      # A user who already re-linked has BOTH an exact (provider, issuer, uid) row
      # and a stale (provider, '', uid) row for the SAME account. Stamping the
      # legacy one would violate the composite unique index — drop the stale
      # duplicate instead; the exact row is authoritative.
      def dedupe_identity(row, exact, account_id, uid, customer, obscured)
        if dry_run
          return result(
            :would_dedupe,
            account_id,
            uid,
            customer,
            "Would drop stale legacy row #{row[:id]}; exact row #{exact[:id]} already carries issuer '#{issuer}'",
            obscured: obscured,
          )
        end

        dropped = false
        @db.transaction do
          # Re-verify the exact row still exists before dropping the '' dup.
          still = identities_ds.first(provider: provider, issuer: issuer, uid: uid)
          next unless still

          identities_ds.where(id: row[:id], issuer: ISSUER_SENTINEL).delete
          dropped = true
        end

        unless dropped
          return result(
            :error,
            account_id,
            uid,
            customer,
            "Exact row for uid vanished mid-operation; legacy row #{row[:id]} left untouched — re-run",
            obscured: obscured,
          )
        end

        OT.info "[BackfillTenantIssuer] Deduped stale legacy identity #{row[:id]} " \
                "(account #{account_id}, #{obscured}); exact row #{exact[:id]} authoritative"
        result(
          :deduped,
          account_id,
          uid,
          customer,
          "Dropped stale '' duplicate row #{row[:id]}; exact row #{exact[:id]} authoritative",
          obscured: obscured,
        )
      end

      # account_identities.account_id -> accounts.id -> accounts.external_id (=
      # customer.extid) -> Customer. Nil when the account row, external_id, or
      # customer is missing (orphan identity).
      def resolve_customer(account_id)
        extid = @db[:accounts].where(id: account_id).get(:external_id)
        return nil if extid.to_s.empty?

        Onetime::Customer.find_by_extid(extid)
      rescue StandardError => ex
        OT.le "[BackfillTenantIssuer] Failed to resolve customer for account #{account_id}: #{ex.message}"
        nil
      end

      def result(status, account_id, uid, customer, message, obscured: nil)
        Result.new(
          status: status,
          account_id: account_id,
          uid: uid,
          customer_extid: customer&.extid,
          email_obscured: obscured || (customer && OT::Utils.obscure_email(customer.email)),
          provider: provider,
          issuer: issuer,
          organization_extid: organization.extid,
          message: message,
        )
      end
    end
  end
end
