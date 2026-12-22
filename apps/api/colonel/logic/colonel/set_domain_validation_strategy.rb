# apps/api/colonel/logic/colonel/set_domain_validation_strategy.rb
#
# frozen_string_literal: true

require_relative '../base'
require_relative 'domain_resolver'
require_relative 'domain_detail_presenter'
require 'onetime/domain_validation/features'
require 'onetime/operations/domains/set_validation_strategy'

module ColonelAPI
  module Logic
    module Colonel
      # Set or clear one custom domain's validation strategy (Colonel) — the
      # console counterpart of `bin/ots domains strategy` (ADR-015).
      #
      # Thin adapter over {Onetime::Operations::Domains::SetValidationStrategy},
      # the only code that writes CustomDomain#validation_strategy. The op owns
      # the rules (which strategies a domain may have, the three refusals) and
      # the audit events; this class resolves the domain and threads the
      # flags.
      #
      # Params:
      #   strategy           approximated | caddy_on_demand (alias: caddy).
      #                      Required. Null or blank clears the domain's own
      #                      strategy, so the install's applies again. A
      #                      request without the parameter is refused: an
      #                      omitted or misspelled name must not read as a
      #                      clear.
      #   dry_run            defaults to TRUE, as on RepairDomain: the screen
      #                      previews the change, then re-POSTs with
      #                      `dry_run: false` behind a typed confirmation. A
      #                      preview writes nothing to the domain.
      #   allow_unconfirmed  defaults to false. Permits a move onto
      #                      caddy_on_demand for a verified domain with no TXT
      #                      pass on record (see the op's :unconfirmed refusal).
      #
      # A refusal is DATA, not an error: details.status carries the op's
      # status (planned, changed, unchanged, invalid_strategy,
      # install_passthrough, unconfirmed) and details.refused says whether it
      # was one of the three refusals. The response also carries the domain's
      # record and validation read-out (same shape as GetCustomDomain), after
      # the change, so the page refreshes in one call.
      #
      # A change does not refresh ownership, resolving or the edge status. The
      # next verify (or the scheduled refresh) does that under the new
      # strategy.
      #
      # Security invariant (epic #20): BOTH the router (role=colonel) AND this
      # logic (verify_one_of_roles!(colonel: true)) enforce the colonel role.
      class SetDomainValidationStrategy < ColonelAPI::Logic::Base
        include DomainResolver
        include DomainDetailPresenter

        # Longer than any strategy name; the op refuses anything it does not
        # know, this only keeps a pasted blob out of the audit detail.
        MAX_STRATEGY_LENGTH = 64

        attr_reader :extid, :strategy, :dry_run, :allow_unconfirmed, :custom_domain, :result

        def process_params
          @extid = sanitize_identifier(params['extid'])
          raise_form_error('Domain ID is required', field: :extid) if extid.to_s.empty?

          raise_form_error('Strategy is required', field: :strategy) unless params.key?('strategy')

          raw                = params['strategy'].to_s.strip
          @strategy          = raw.empty? ? nil : raw[0, MAX_STRATEGY_LENGTH]
          # Default to a safe dry-run unless the caller explicitly opts into applying.
          @dry_run           = params.key?('dry_run') ? truthy?(params['dry_run']) : true
          @allow_unconfirmed = truthy?(params['allow_unconfirmed'])
        end

        def raise_concerns
          verify_one_of_roles!(colonel: true)

          @custom_domain = resolve_custom_domain(extid)
          raise_not_found('Domain not found') unless custom_domain

          # PREVIEW EXEMPTION (#4326): a dry run writes nothing to the domain.
          # dry_run defaults to TRUE here.
          return if dry_run

          # TIER 2: moving a domain between edges changes how it is served and
          # which ownership check applies to it. Reversible. The URL carries
          # the extid; the confirmation is the hostname.
          guard_destructive_action!(
            tier: :sensitive,
            confirm_with: custom_domain.display_domain,
            confirm_subject: 'the domain name',
            field: :extid,
          )
        end

        def process
          @result = Onetime::Operations::Domains::SetValidationStrategy.new(
            domain: custom_domain,
            strategy: strategy,
            actor: cust.extid, # acting colonel's PUBLIC id (never an objid)
            dry_run: dry_run,
            allow_unconfirmed: allow_unconfirmed,
          ).call

          # The op wrote only validation_strategy and updated. Read the record
          # back so the response shows what is stored now.
          @custom_domain = resolve_custom_domain(custom_domain.extid) || custom_domain if result.status == :changed

          OT.info "[SetDomainValidationStrategy] #{custom_domain.display_domain} -> " \
                  "status=#{result.status}, requested=#{result.requested.inspect}, dry_run=#{dry_run}"

          success_data
        end

        def success_data
          {
            record: domain_detail_record(custom_domain),
            details: {
              status: result.status.to_s,
              refused: result.refused?,
              previous: result.previous,
              requested: result.requested,
              effective_before: result.effective_before,
              effective_after: result.effective_after,
              install_strategy: result.install_strategy,
              dry_run: result.dry_run,
              cluster: Onetime::DomainValidation::Features.safe_dump_for(custom_domain),
              validation: domain_validation_status(custom_domain),
            },
          }
        end
      end
    end
  end
end
