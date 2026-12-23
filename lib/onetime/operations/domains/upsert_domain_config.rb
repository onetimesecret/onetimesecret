# lib/onetime/operations/domains/upsert_domain_config.rb
#
# frozen_string_literal: true

# Domain-owned (app-scoped) operation — see decision D3 in
# lib/onetime/operations/README.md. Lives alongside the incumbent domain ops in
# lib/onetime/operations, under the Domains:: namespace. Loaded at the call site
# (colonel logic), so require the audit model explicitly.
require 'onetime/models/colonel_audit_event'
require 'onetime/audited_failure'
require 'onetime/models/custom_domain/config_registry'

module Onetime
  module Operations
    module Domains
      # Upsert (create-if-missing, else partial-update) ONE editable per-domain
      # config record — the single implementation behind
      # `PUT /api/colonel/domains/:extid/configs/:kind` (v0.26.2 outage class:
      # absent config records fail closed with no admin-visible fix).
      #
      # The caller (colonel logic adapter) is responsible for kind validation
      # (editable kinds only — never sso/mailer) and for coercing `attrs` via
      # {Onetime::CustomDomain::ConfigRegistry.coerce_field!}; this op applies
      # them with the correct storage encoding and records EXACTLY ONE
      # {Onetime::ColonelAuditEvent} per successful mutation (CONTRACT 4). The
      # audit detail carries field NAMES only, never values (recipients /
      # allowlists are semi-sensitive).
      #
      # Create path: model defaults + provided fields (`Model.create!`). A
      # duplicate-create race falls back to the update path. Update path:
      # only the provided fields are applied, on the record re-read under
      # WATCH (GuardedConfigWrites#update_for_domain!), so fields this call
      # does not name keep a concurrent writer's values; `updated` is bumped.
      #
      # Both paths refuse a write that adds a validation error the record did
      # not already have (the model's #validation_errors, e.g. SignupConfig's
      # allowlist requirement), raising {InvalidConfig} before anything is
      # saved. Errors the record already had do not count, so a record that is
      # already invalid can still be disabled or repaired one field at a time.
      class UpsertDomainConfig
        include Onetime::AuditedFailure

        # A write that would add a validation error. The message lists the
        # added errors (model text, no values beyond what the model prints).
        class InvalidConfig < Onetime::Problem
          attr_reader :added_errors

          def initialize(added_errors)
            @added_errors = Array(added_errors)
            super("This change would leave the config invalid: #{@added_errors.join('; ')}")
          end
        end

        # Audit verb recorded for every applied upsert.
        AUDIT_VERB = 'domain.config_upsert'

        # This op has NO refusal STATUS — every non-success outcome RAISES
        # (model validation, a lost race whose record then vanished, a datastore
        # failure), and every one of those raises happens after `apply_update`
        # may already have written setters, so the success record never runs.
        # Records one `result: :failure` and re-raises.
        #
        # Field NAMES only in the detail, never values — same rule as the
        # success event (recipients / allowlists are semi-sensitive).
        audit_failures :call,
          verb: AUDIT_VERB,
          target: -> { @domain&.extid },
          detail: -> { { config: @kind, changed: @attrs.keys } }

        # @!attribute status [r] Symbol — :created | :updated
        # @!attribute config [r] the persisted config record
        # @!attribute changed [r] Array<String> — applied field NAMES
        Result = Data.define(:status, :kind, :config, :changed)

        # @param domain [Onetime::CustomDomain] target domain (caller ensures non-nil).
        # @param kind [String] editable config kind slug (caller validates).
        # @param attrs [Hash{String => Object}] coerced writable fields
        #   (ConfigRegistry.coerce_field! output; may be empty).
        # @param actor [String, #extid, #email] acting admin's PUBLIC identity.
        def initialize(domain:, kind:, attrs:, actor:)
          @domain = domain
          @kind   = kind.to_s
          @attrs  = attrs
          @actor  = actor
        end

        # @return [Result]
        # @raise [Onetime::Problem] on model-level validation failure
        #   (e.g. allowed_signup_domains PublicSuffix rejection)
        # @raise [InvalidConfig] when the attrs would add a validation error
        # @raise [Onetime::RecordNotFound] the domain was removed, or moved to
        #   another organization, after the copy given to this op was loaded;
        #   nothing was written
        def call
          model  = registry.model_for(@kind)
          guards = Onetime::Models::Features::GuardedConfigWrites

          status, config = guards.for_domain(@domain) { write_config(model, @domain.identifier) }

          # Exactly one audit event per successful mutation. Field names only.
          Onetime::ColonelAuditEvent.record(
            actor: @actor,
            verb: AUDIT_VERB,
            target: @domain.extid,
            result: :success,
            detail: { config: @kind, outcome: status.to_s, changed: @attrs.keys },
          )

          Result.new(status: status, kind: @kind, config: config, changed: @attrs.keys)
        end

        private

        def registry
          Onetime::CustomDomain::ConfigRegistry
        end

        # @return [Array(Symbol, Familia::Horreum)] :created or :updated, and
        #   the stored config
        def write_config(model, domain_id)
          return [:updated, apply_update(model, domain_id)] if model.exists_for_domain?(domain_id)

          # Checked on an unsaved instance first: create! saves as it goes.
          refuse_invalid_create!(model, domain_id)
          begin
            [:created, model.create!(domain_id: domain_id, **@attrs.transform_keys(&:to_sym))]
          rescue Onetime::Models::Features::GuardedConfigWrites::ConfigExistsError
            # Duplicate-create race ONLY: a concurrent writer created the
            # record between our check and create!. A model VALIDATION
            # failure raises the parent class, Onetime::Problem, and
            # propagates unchanged (422 form error at the logic layer):
            # taking the race path for it would re-apply invalid input to
            # a concurrent writer's valid record.
            [:updated, apply_update(model, domain_id)]
          end
        end

        # Partial update: only provided fields are applied (storage-encoded by
        # the registry), then `updated` is bumped. Setter failures and
        # refuse_added_errors! raise BEFORE the commit, so no partial state
        # persists. The before/after comparison runs on the re-read record,
        # the one the write applies to.
        #
        # @raise [InvalidConfig] the attrs would add a validation error
        # @raise [Familia::KeyNotFoundError] deleted concurrently
        # @raise [Familia::OptimisticLockError] still changing after the retries
        def apply_update(model, domain_id)
          config, = model.update_for_domain!(domain_id) do |stored|
            before = stored.validation_errors
            apply_attrs(stored)
            refuse_added_errors!(stored, before)

            stored.created ||= Familia.now.to_i # repair missing created from legacy records
            stored.updated   = Familia.now.to_i
          end
          config
        end

        # The create path's check: apply the attrs to an unsaved instance
        # carrying the model's defaults and refuse any error they add.
        def refuse_invalid_create!(model, domain_id)
          probe  = model.new(domain_id: domain_id)
          before = probe.validation_errors
          apply_attrs(probe)
          refuse_added_errors!(probe, before)
        end

        def apply_attrs(config)
          @attrs.each { |field, value| registry.apply_field(config, @kind, field, value) }
        end

        # @raise [InvalidConfig] when config reports an error not in before
        def refuse_added_errors!(config, before)
          added = config.validation_errors - before
          raise InvalidConfig, added unless added.empty?
        end
      end
    end
  end
end
