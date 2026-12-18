# apps/api/colonel/logic/colonel/get_custom_domain.rb
#
# frozen_string_literal: true

require 'onetime/domain_validation/features'
require_relative '../base'
require_relative 'domain_resolver'
require_relative 'domain_detail_presenter'

module ColonelAPI
  module Logic
    module Colonel
      # Get Custom Domain detail (Colonel)
      #
      # @api Full read-out for a single custom domain, resolved globally by its
      #   PUBLIC id (extid) or internal objid (domain_id) — see DomainResolver.
      #   Backs the admin DNS-details panel and the refresh
      #   after a colonel re-verify. Same response shape as CreateCustomDomain:
      #   { record: safe_dump (+ DNS fields), details: { cluster, validation } }.
      #   Requires the colonel role. details.validation reports the strategy
      #   in effect for the domain and where each validation step stands.
      #
      # Colonel access is cross-organization: like VerifyCustomDomain / ProbeDomain,
      # any domain resolves by extid with NO ownership/membership gate.
      #
      # READ-ONLY: emits NO ColonelAuditEvent (CONTRACT 4 — audit is for mutations),
      # matching ProbeDomain / GetSessionDetail.
      #
      # Security invariant (epic #20): BOTH the router (role=colonel) AND this
      # logic (verify_one_of_roles!(colonel: true)) enforce the colonel role.
      class GetCustomDomain < ColonelAPI::Logic::Base
        include DomainResolver
        include DomainDetailPresenter

        attr_reader :extid, :custom_domain

        def process_params
          @extid = sanitize_identifier(params['extid'])
        end

        def raise_concerns
          verify_one_of_roles!(colonel: true)

          raise_form_error('Domain ID is required', field: :extid) if extid.to_s.empty?

          @custom_domain = resolve_custom_domain(extid)
          raise_not_found('Domain not found') unless custom_domain
        end

        def process
          success_data
        end

        def success_data
          { record: domain_record, details: domain_details }
        end

        private

        def domain_record
          domain_detail_record(custom_domain)
        end

        # validation: the strategy in effect for this domain and the state of
        # each validation step (DomainDetailPresenter#domain_validation_status).
        def domain_details
          {
            cluster: Onetime::DomainValidation::Features.safe_dump_for(custom_domain),
            validation: domain_validation_status(custom_domain),
          }
        end
      end
    end
  end
end
