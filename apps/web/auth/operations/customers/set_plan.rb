# apps/web/auth/operations/customers/set_plan.rb
#
# frozen_string_literal: true

require 'onetime/models/colonel_audit_event'
require 'onetime/audited_failure'
require 'onetime/operations/audit_attempt'

module Auth
  module Operations
    module Customers
      # Change a customer's plan (planid).
      #
      # The ONE implementation of the plan-change verb. The colonel `UpdateUserPlan`
      # Logic class is a thin adapter over it (no CLI adapter today, but the verb
      # lives here so any future one shares the single implementation). This is a
      # MUTATING admin op, so it records exactly one ColonelAuditEvent per successful
      # change (epic #20 CONTRACT 4 / #21). An idempotent no-op mutates nothing
      # but is STILL audited, under the same verb with `outcome: 'no_change'`
      # (#4337): setting a customer's plan is a billing action, and "an
      # operator moved this account to plan X on Tuesday" should not vanish
      # from the trail because the account was already on X.
      #
      # Catalog validation (does `planid` exist in the billing catalog?) is the
      # adapter's job for good UX; this op treats the planid as already-validated
      # and only owns the mutation + audit, mirroring `SetRole` (whose VALID_ROLES
      # check is a backstop, not a catalog lookup this op can cheaply repeat).
      class SetPlan
        include Onetime::LoggerMethods
        include Onetime::AuditedFailure
        include Onetime::Operations::AuditAttempt

        AUDIT_VERB = 'customer.set_plan'

        # The write of the plan runs BEFORE the success-path record, so a plan change
        # that half-wrote (or blew up on a datastore error) would otherwise leave
        # the trail claiming nothing happened. Records one `result: :failure` and
        # re-raises. This op has no refusal STATUS — only :success/:no_change.
        audit_failures :call,
          verb: AUDIT_VERB,
          target: -> { @customer&.extid },
          detail: -> { { to: @planid } }

        # @!attribute status [r]
        #   @return [Symbol] :success (plan changed) or :no_change (already on plan)
        Result = Data.define(:status, :customer, :from, :to)

        # @param customer [Onetime::Customer] target (caller ensures non-nil,
        #   non-anonymous)
        # @param planid [String, Symbol] target plan id (caller validates against
        #   the billing catalog before calling)
        # @param actor [String, #extid, #email] acting admin's PUBLIC identity
        #   (colonel extid/email). Never an internal objid.
        def initialize(customer:, planid:, actor:)
          @customer = customer
          @planid   = planid.to_s
          @actor    = actor
        end

        # @return [Result]
        def call
          from = @customer.planid.to_s
          if from == @planid
            record_no_change_event(from)
            return Result.new(status: :no_change, customer: @customer, from: from, to: @planid)
          end

          @customer.planid = @planid
          @customer.persist_fields!(:planid)

          # One audit event per successful mutation, emitted from the op layer.
          Onetime::ColonelAuditEvent.record(
            actor: @actor,
            verb: AUDIT_VERB,
            target: @customer.extid,
            result: :success,
            detail: { from: from, to: @planid },
          )

          # debug level (not info): the audit event is the durable record, and an
          # info-level line here would surface in CLI stderr and break any future
          # CLI adapter's bit-for-bit output contract.
          auth_logger.debug "[customer.set_plan] #{@customer.extid} #{from} -> #{@planid} by #{actor_label}"
          Result.new(status: :success, customer: @customer, from: from, to: @planid)
        end

        private

        # The #4337 envelope's target hook: the customer's PUBLIC extid, the
        # same target the applied event carries. `audit_verb` defaults to
        # AUDIT_VERB and `audit_actor` to @actor.
        def audit_target = @customer.extid

        # A no-change attempt (#4337) — the OPERATOR trail, not the observation
        # trail. Same verb and target as the applied event, with
        # `outcome: 'no_change'` marking it. NOT fail-closed: nothing moved, so
        # there is nothing untraceable for a hard failure to surface.
        def record_no_change_event(from)
          record_no_change_attempt({ from: from, to: @planid })
        end

        # Loggable, non-secret actor label (mirrors the audit actor normalization).
        def actor_label
          return @actor if @actor.is_a?(String)
          return @actor.extid if @actor.respond_to?(:extid) && !@actor.extid.to_s.empty?
          return @actor.email if @actor.respond_to?(:email)

          @actor.to_s
        end
      end
    end
  end
end
