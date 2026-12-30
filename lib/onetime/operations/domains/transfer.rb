# lib/onetime/operations/domains/transfer.rb
#
# frozen_string_literal: true

# Domain-owned (app-scoped) operation — see decision D3 in
# lib/onetime/operations/README.md. Lives alongside the incumbent domain ops in
# lib/onetime/operations, under the Domains:: namespace. Loaded at the call site
# (colonel logic + CLI), so require the audit model explicitly.
require 'onetime/models/colonel_audit_event'
require 'onetime/audited_failure'
require 'onetime/operations/audit_attempt'
require 'onetime/operations/domains/adoption_report'
require 'onetime/operations/sender_identity_lease'

module Onetime
  module Operations
    module Domains
      # Transfer a custom domain between organizations — the SINGLE implementation
      # of the transfer verb (epic #43 / D3 / CONTRACT 4). This is the
      # highest-blast-radius toolbox verb: it reassigns domain OWNERSHIP across
      # organizations. The `bin/ots domains transfer` CLI and the colonel endpoint
      # (`POST /api/colonel/domains/:extid/transfer`) are thin adapters over it.
      #
      # ## Source of truth for "from" (parity with the CLI)
      #
      # The domain is ALWAYS removed from its CURRENT owner's collection (resolved
      # from `domain.org_id`), whether or not an explicit `from_org` was supplied —
      # this mirrors the CLI, which derives `from_org_id = --from-org || domain.org_id`
      # and removes from that org. `from_org` is an optional OWNERSHIP ASSERTION:
      # when supplied and its id does not equal the domain's current owner, the op
      # returns `:mismatch` and mutates nothing (the CLI's "org_id does not match
      # --from-org" guard). A domain with a blank `org_id` transfers from "orphaned"
      # (nothing to remove).
      #
      # ## From an orphan
      #
      # A transfer from orphaned is an adoption, the same as
      # `domains create` / `domains repair --org-id` on an orphan: it goes
      # through CustomDomain.claim_orphaned_domain, which writes org_id, the
      # destination's domains collection, the owners index and the
      # ASCII-name entry together, resets the domain's ownership
      # verification and issues a new TXT value. Result#adoption lists the
      # per-domain state the record kept. A transfer between two
      # organizations is not an adoption and keeps the domain's verification.
      #
      # ## SSO ends with the ownership
      #
      # Both kinds of transfer remove the domain's SSO configuration, end the
      # sessions that SSO opened on the domain and stop its SAML identities
      # from matching (CustomDomain#ownership_generation): the identity
      # provider belongs to the organization that gives the domain up. This
      # is so for two organizations of one customer too. They configure SSO
      # again. Memberships are not moved: a person with an account is added
      # to the receiving organization, then links the SAML identity again.
      # The other per-domain settings stay.
      #
      # ## Dry-run + exactly-once audit (CONTRACT 4)
      #
      # `dry_run: true` (the safe default) returns the transfer plan (from/to org
      # names + ids) and mutates/audits NOTHING. `dry_run: false` performs the
      # transfer (both listings, org_id and the CustomDomain.owners index
      # in a single transaction) and records EXACTLY ONE
      # {Onetime::ColonelAuditEvent}. A blocked run (`:mismatch`) and a transfer
      # that blows up mid-apply each record one `result: :failure` event: this is
      # the highest-blast-radius domain verb, and a half-applied transfer that
      # left no trace was the exact gap {Onetime::AuditedFailure} exists to close.
      class Transfer
        include Onetime::AuditedFailure
        include Onetime::Operations::AuditAttempt

        class Busy < Onetime::Problem; end

        # Audit verb recorded for every applied transfer.
        AUDIT_VERB = 'domain.transfer'

        # A privileged mutation was asked for and REFUSED. `:planned` is not a
        # refusal — a dry run attempts nothing.
        REFUSAL_STATUSES = [:mismatch].freeze

        # A failed apply records one `result: :failure` and re-raises.
        #
        # `dry_run` is in the detail because it defaults to TRUE and the success
        # event is applied-path-only — without it a blown-up preview is
        # indistinguishable from a blown-up transfer.
        audit_failures :call,
          verb: AUDIT_VERB,
          target: -> { @domain&.extid },
          detail: -> { { dry_run: @dry_run, to_org_id: @to_org&.org_id.to_s } }

        # @!attribute status [r] Symbol —
        #   :planned (dry-run), :transferred (applied),
        #   :mismatch (explicit from_org != current owner — blocked)
        # @!attribute adoption [r] AdoptionReport, nil — set when a transfer
        #   from orphaned was applied
        Result = Data.define(
          :status,
          :domain_id,
          :extid,
          :display_domain,
          :from_org_id,
          :from_org_name,
          :to_org_id,
          :to_org_name,
          :dry_run,
          :adoption,
        )

        # @param domain [Onetime::CustomDomain] target domain (caller ensures non-nil).
        # @param to_org [Onetime::Organization] destination org (caller resolves; required).
        # @param actor [String, #extid, #email] acting admin's PUBLIC identity.
        # @param from_org [Onetime::Organization, nil] optional source-org ASSERTION
        #   for the ownership check; nil = trust the domain's current org_id.
        # @param dry_run [Boolean] preview only when true (default). Applies when false.
        def initialize(domain:, to_org:, actor:, from_org: nil, dry_run: true)
          @domain   = domain
          @to_org   = to_org
          @actor    = actor
          @from_org = from_org
          @dry_run  = dry_run
        end

        # @return [Result]
        def call
          return perform_transfer if @dry_run

          lock  = Onetime::CustomDomain.vhost_lock(@domain.display_domain)
          lease = Onetime::Operations::SenderIdentityLease.new(lock, label: 'Domain ownership')
          unless lease.acquire
            raise Busy, "Another change to #{@domain.display_domain} is in progress. Try again."
          end

          result = nil
          begin
            lease.protect do
              # A failed read raises here: it does not say the domain is gone.
              case @domain.stored_state_for_org
              when :removed then raise Onetime::Problem, 'Custom domain not found'
              when :moved then raise Onetime::RecordNotFound, 'The custom domain moved to another organization'
              end

              result = perform_transfer(lease)
            end
          rescue Onetime::Operations::SenderIdentityLease::Lost => ex
            raise Busy, 'The domain changed during transfer. Try again.' unless result&.status == :transferred

            OT.le "[Domains::Transfer] Name lock lost after transfer of #{@domain.display_domain}: #{ex.message}"
          end
          result
        end

        private

        def perform_transfer(lease = nil)
          # Snapshot the CURRENT owner before any mutation — this is the real "from".
          original_from_id = @domain.org_id
          current_org      = original_from_id.to_s.empty? ? nil : Onetime::Organization.load(original_from_id)
          original_from_nm = current_org&.display_name

          # Ownership guard: an explicit from_org must match the current owner.
          if @from_org && @from_org.org_id.to_s != original_from_id.to_s
            return build(:mismatch, original_from_id, original_from_nm)
          end

          # A preview moves nothing, so it writes nothing to the OPERATOR
          # trail — but it names a customer's domain and the org it would move
          # to, so it is recorded as an OBSERVATION (#4337).
          if @dry_run
            record_preview_event(original_from_id)
            return build(:planned, original_from_id, original_from_nm)
          end

          removes_sso = original_from_id.to_s != @to_org.org_id.to_s &&
                        Onetime::CustomDomain::SsoConfig.exists_for_domain?(@domain.identifier)

          if original_from_id.to_s.empty?
            adopt_orphan(lease)
          else
            move_between_organizations(current_org, original_from_id, lease)
          end

          # Exactly one audit event per successful transfer. Non-secret detail only.
          detail = {
            from_org_id: original_from_id.to_s,
            to_org_id: @to_org.org_id.to_s,
            sso_config_removed: removes_sso,
          }
          if @adoption
            detail[:adopted_orphan]     = true
            detail[:verification_reset] = true
          end
          Onetime::ColonelAuditEvent.record(
            actor: @actor,
            verb: AUDIT_VERB,
            target: @domain.extid,
            result: :success,
            detail: detail,
          )

          build(:transferred, original_from_id, original_from_nm)
        end

        # From orphaned: the adoption shared with Create and Repair (see the
        # class comment). A failed claim writes nothing, so there is nothing
        # to roll back. The claim runs under the name lock #call took.
        def adopt_orphan(lease)
          Onetime::CustomDomain.claim_orphaned_domain(@domain, @to_org.org_id, name_lease: lease)
          @adoption = AdoptionReport.for(@domain).tap { |report| report.log('Domains::Transfer') }
        end

        # CustomDomain#move_to_organization watches the record and checks its
        # stored owner on every attempt. Watch the lease and reverse
        # membership index too. Queue both relationships alongside the owner
        # writes so an interrupted transfer never needs a second transaction
        # to undo the first.
        #
        # Only org_id and the timestamp are written to the record. The copy
        # in @domain was loaded before the name lock was taken, and a check
        # may have stored its result since (VerifyDomain, with the lock or,
        # while this transfer has it, without): the other fields of the
        # copy are not written back over it.
        def move_between_organizations(current_org, original_from_id, lease)
          listings = [current_org, @to_org].compact.map { |org| org.domains.dbkey }

          lease.with_write_guard do |key, check_token|
            keys  = [key, @domain.participations.dbkey, *listings]
            check = ->(conn) {
              check_token.call(conn)
              validate_listings!(original_from_id, listings)
            }

            @domain.move_to_organization(@to_org.org_id, watch_keys: keys, pre_check: check) do
              @domain.remove_from_organization_domains(current_org) if current_org
              add_destination_listing
              Onetime::CustomDomain.record_owner(@domain, @to_org.org_id)
            end
          end
        rescue Familia::OptimisticLockError => ex
          # Another writer changed a watched key at every attempt. Nothing
          # was written, so the caller gets the answer a busy lock gives.
          OT.lw "[Domains::Transfer] #{@domain.display_domain}: #{ex.message}"
          raise Busy, "#{@domain.display_domain} kept changing during the transfer. Try again."
        end

        def validate_listings!(original_from_id, listings)
          # Organization#add_domain reads memberships. Do that before
          # MULTI, allowing the source listing we are about to remove.
          other = @domain.organization_instances.find do |org|
            org.objid != original_from_id && org.objid != @to_org.org_id
          end
          raise Onetime::Problem, 'Domain already belongs to another organization' if other

          # A WRONGTYPE error during EXEC would leave the other commands
          # applied. Validate both watched sorted sets before queuing.
          listings.each do |key|
            next if %w[none zset].include?(@domain.dbclient.type(key))

            raise Onetime::Problem, 'Invalid organization domain listing'
          end
        end

        def add_destination_listing
          @domain.add_to_organization_domains(@to_org, Familia.now.to_f)
        rescue StandardError => ex
          raise "Failed to add domain to organization collection: #{ex.message}"
        end

        # The #4337 envelope's target hook: the domain's public id, same as the
        # applied event's. `audit_verb` defaults to AUDIT_VERB, `audit_actor`
        # to @actor.
        def audit_target = @domain.extid

        # One OBSERVATION per preview (#4337), on the budgeted access trail.
        # Same verb and target as the applied event so a preview and the
        # transfer that followed read as one sequence; `result: 'preview'` and
        # `dry_run: true` tell them apart.
        def record_preview_event(from_id)
          record_preview_observation(
            from_org_id: from_id.to_s,
            to_org_id: @to_org.org_id.to_s,
          )
        end

        # Same verb/target/actor as the success event. Best-effort: never break
        # the op.
        def record_refusal(status, from_id)
          Onetime::ColonelAuditEvent.record(
            actor: @actor,
            verb: AUDIT_VERB,
            target: @domain.extid,
            result: :failure,
            detail: {
              reason: status.to_s,
              from_org_id: from_id.to_s,
              to_org_id: @to_org.org_id.to_s,
              dry_run: @dry_run,
            },
          )
        rescue StandardError => ex
          OT.le "[Domains::Transfer] refusal audit failed: #{ex.class}: #{ex.message}"
        end

        # Single exit point for every non-applied status, so the refusal audit
        # cannot be forgotten at an early return.
        def build(status, from_id, from_name)
          record_refusal(status, from_id) if REFUSAL_STATUSES.include?(status)

          Result.new(
            status: status,
            domain_id: @domain.domainid,
            extid: @domain.extid,
            display_domain: @domain.display_domain,
            from_org_id: from_id,
            from_org_name: from_name,
            to_org_id: @to_org.org_id,
            to_org_name: @to_org.display_name,
            dry_run: @dry_run,
            adoption: @adoption,
          )
        end
      end
    end
  end
end
