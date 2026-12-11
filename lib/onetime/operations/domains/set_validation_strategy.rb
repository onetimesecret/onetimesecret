# lib/onetime/operations/domains/set_validation_strategy.rb
#
# frozen_string_literal: true

require 'onetime/models/colonel_audit_event'
require 'onetime/audited_failure'
require 'onetime/operations/audit_attempt'
require 'onetime/domain_validation/features'

module Onetime
  module Operations
    module Domains
      # Set or clear one domain's validation strategy override (ADR-015): the
      # only code that changes CustomDomain#validation_strategy. `bin/ots
      # domains strategy` is a thin adapter over it. (A full save of a
      # record writes the value its copy holds; see the field's comment in
      # custom_domain.rb for how long-held copies stay current.)
      #
      # An override moves one domain between the edge that serves it
      # (approximated, caddy_on_demand) while the rest of the install stays on
      # features.domains.validation_strategy. Clearing it returns the domain
      # to the install's strategy.
      #
      # ## What a change touches
      #
      # Only validation_strategy and updated. Ownership is not a property of
      # the edge, so ownership_verified, verified_by_override, the TXT fields
      # and the confirmation fields are left alone, and so is `resolving`: it
      # is refreshed by the next verify or refresh run under the new
      # strategy, and clearing it here would make the ACME permission
      # endpoint refuse the domain until that run. The stored `vhost` data is
      # left for the new strategy's next status check and for the
      # remove_orphaned_approximated_vhosts chore.
      #
      # ## Refusals (nothing is written)
      #
      #   :invalid_strategy     the value is not an overridable strategy.
      #                         passthrough is refused on purpose: it checks
      #                         nothing, and per-domain it would switch
      #                         ownership proof off for one name.
      #   :install_passthrough  the install strategy is passthrough. Its
      #                         customer pages show no TXT record or status,
      #                         so a domain moved to a checking strategy could
      #                         not be verified by its owner. Clearing an
      #                         override is still allowed.
      #   :unconfirmed          the move is onto caddy_on_demand and the
      #                         domain is verified with no TXT pass on record
      #                         (verified_confirmed_at) and no operator
      #                         override. Under caddy_on_demand such a domain
      #                         loses ownership_verified on its first
      #                         indeterminate lookup
      #                         (CaddyOnDemandStrategy#never_confirmed?), and
      #                         is then no longer served. Run `bin/ots domains
      #                         verify` on its current strategy first, or pass
      #                         allow_unconfirmed: true.
      #
      # ## Dry-run + exactly-once audit
      #
      # `dry_run: true` (the default) returns the plan and writes nothing but
      # one observation. `dry_run: false` writes the field and records exactly
      # one {Onetime::ColonelAuditEvent}. A refusal on the applied path
      # records one `result: :failure` event; a request that matches the
      # stored state records a no-change attempt.
      class SetValidationStrategy
        include Onetime::AuditedFailure
        include Onetime::Operations::AuditAttempt

        AUDIT_VERB = 'domain.validation_strategy.set'

        REFUSAL_STATUSES = [:invalid_strategy, :install_passthrough, :unconfirmed].freeze

        CADDY = 'caddy_on_demand'

        audit_failures :call,
          verb: AUDIT_VERB,
          target: -> { @domain&.extid },
          detail: -> { { dry_run: @dry_run, requested: @requested_raw.to_s } }

        # @!attribute status [r] Symbol — :planned (dry run), :changed,
        #   :unchanged, or one of REFUSAL_STATUSES
        # @!attribute previous [r] String, nil — the override before the call
        # @!attribute requested [r] String, nil — canonical override asked
        #   for; nil for a clear and for :invalid_strategy
        # @!attribute effective_before [r] String — strategy in effect before
        # @!attribute effective_after [r] String — strategy in effect once
        #   applied (also filled in for a plan)
        Result = Data.define(
          :status,
          :domain_id,
          :extid,
          :display_domain,
          :previous,
          :requested,
          :effective_before,
          :effective_after,
          :install_strategy,
          :dry_run,
        ) do
          def refused? = REFUSAL_STATUSES.include?(status)
        end

        # @param domain [Onetime::CustomDomain] target domain (caller ensures non-nil)
        # @param strategy [String, nil] strategy to set; nil or blank clears the override
        # @param actor [String, #extid, #email] acting operator's PUBLIC identity
        # @param dry_run [Boolean] preview only when true (default)
        # @param allow_unconfirmed [Boolean] permit a move onto caddy_on_demand
        #   for a verified domain with no TXT pass on record
        def initialize(domain:, strategy:, actor:, dry_run: true, allow_unconfirmed: false)
          @domain            = domain
          @requested_raw     = strategy
          @actor             = actor
          @dry_run           = dry_run
          @allow_unconfirmed = allow_unconfirmed
        end

        # @return [Result]
        def call
          @previous         = features.stored_override_name(@domain)
          @effective_before = features.effective_strategy_name_for(@domain)
          @install          = features.effective_strategy_name
          @requested        = nil

          unless clearing?
            @requested = features.canonical_strategy_name(@requested_raw)
            unless features::OVERRIDABLE_STRATEGIES.include?(@requested)
              @requested = nil
              return build(:invalid_strategy)
            end
            return build(:install_passthrough) if @install == features::DEFAULT_STRATEGY
          end

          return build(:unconfirmed) if unconfirmed_move?
          return unchanged if @requested == @previous && stored_matches?

          if @dry_run
            record_preview_observation(change_detail)
            return build(:planned)
          end

          apply
          Onetime::ColonelAuditEvent.record(
            actor: @actor,
            verb: AUDIT_VERB,
            target: @domain.extid,
            result: :success,
            detail: change_detail,
          )
          build(:changed)
        end

        private

        def features
          Onetime::DomainValidation::Features
        end

        def clearing?
          @requested_raw.to_s.strip.empty?
        end

        # The strategy in effect once the request is applied.
        def effective_after
          @requested || @install
        end

        # A stored value that is not an overridable strategy reads as "no
        # override", yet a clear should still remove it. Only an exact match
        # between the request and the stored field is a no-op.
        def stored_matches?
          @domain.validation_strategy.to_s == @requested.to_s
        end

        def unconfirmed_move?
          return false if @allow_unconfirmed
          return false unless effective_after == CADDY && @effective_before != CADDY
          return false unless @domain.ownership_verified == true
          return false if @domain.verified_by_override == true

          !@domain.txt_pass_recorded?
        end

        # save_fields writes only the named fields (a nil one is removed), so
        # a record loaded earlier cannot overwrite a verification result
        # written in the meantime.
        def apply
          @domain.validation_strategy = @requested
          @domain.updated             = OT.now.to_i
          @domain.save_fields(:validation_strategy, :updated)
        end

        def unchanged
          record_no_change_attempt(change_detail) unless @dry_run
          build(:unchanged)
        end

        def change_detail
          {
            previous: @previous.to_s,
            requested: @requested.to_s,
            effective_before: @effective_before,
            effective_after: effective_after,
          }
        end

        def audit_target = @domain.extid

        # Best-effort: a failed audit write never breaks the op.
        def record_refusal(status)
          Onetime::ColonelAuditEvent.record(
            actor: @actor,
            verb: AUDIT_VERB,
            target: @domain.extid,
            result: :failure,
            detail: change_detail.merge(
              effective_after: @effective_before, reason: status.to_s, requested_raw: @requested_raw.to_s[0, 64]
            ),
          )
        rescue StandardError => ex
          OT.le "[Domains::SetValidationStrategy] refusal audit failed: #{ex.class}: #{ex.message}"
        end

        # Single exit point, so the refusal audit cannot be forgotten at an
        # early return. A refused dry run attempted nothing and records
        # nothing.
        def build(status)
          record_refusal(status) if REFUSAL_STATUSES.include?(status) && !@dry_run

          Result.new(
            status: status,
            domain_id: @domain.domainid,
            extid: @domain.extid,
            display_domain: @domain.display_domain,
            previous: @previous,
            requested: @requested,
            effective_before: @effective_before,
            effective_after: REFUSAL_STATUSES.include?(status) ? @effective_before : effective_after,
            install_strategy: @install,
            dry_run: @dry_run,
          )
        end
      end
    end
  end
end
