# apps/api/colonel/logic/colonel/override_domain_verification.rb
#
# frozen_string_literal: true

require_relative '../base'
require_relative 'domain_resolver'
require 'onetime/models/colonel_audit_event'

module ColonelAPI
  module Logic
    module Colonel
      # Override Domain Verification (Colonel)
      #
      # @api Manually override the verified/resolving flags on a custom domain
      #   without running DNS checks. This is an administrative escape hatch for
      #   situations where DNS verification cannot complete normally (e.g., private
      #   networks, DNS propagation delays, or manual verification by operator).
      #   Overriding `verified` to true is sticky: it sets verified_by_override,
      #   which stops later failed TXT checks from demoting the domain until DNS
      #   validates on its own or an operator overrides back to false.
      #
      # Security invariant (epic #20): BOTH the router (role=colonel) AND this logic
      # (verify_one_of_roles!(colonel: true)) enforce the colonel role. Unlike the
      # customer-facing DomainsAPI verify endpoint, the colonel resolves ANY domain
      # by its public extid with no organization-ownership check.
      #
      # Both params are optional: the colonel may flip only one flag, leaving the
      # other unchanged. The audit trail records the previous and new values.
      class OverrideDomainVerification < ColonelAPI::Logic::Base
        include DomainResolver

        AUDIT_VERB = 'domain.override_verification'

        attr_reader :extid,
          :custom_domain,
          :verified_param,
          :resolving_param,
          :previous_verified,
          :previous_resolving

        def process_params
          @extid = sanitize_identifier(params['extid'])
          raise_form_error('Domain ID is required', field: :extid) if extid.to_s.empty?

          # Both are optional; nil means "do not change"
          @verified_param  = parse_optional_boolean(params['verified'], field: :verified)
          @resolving_param = parse_optional_boolean(params['resolving'], field: :resolving)

          # At least one flag must be provided
          if verified_param.nil? && resolving_param.nil?
            raise_form_error('At least one of verified or resolving must be provided')
          end
        end

        def raise_concerns
          verify_one_of_roles!(colonel: true)

          @custom_domain = resolve_custom_domain(extid)
          raise_not_found('Domain not found') unless custom_domain

          # TIER 2 (#4326): this bypasses DNS proof of ownership. No preview arm
          # exists on this surface. The URL carries the extid; the confirmation
          # is the hostname.
          guard_destructive_action!(
            tier: :sensitive,
            confirm_with: custom_domain.display_domain,
            confirm_subject: 'the domain name',
            field: :extid,
          )
        end

        def process
          # Capture previous state for audit trail
          @previous_verified  = custom_domain.verified.to_s == 'true'
          @previous_resolving = custom_domain.resolving.to_s == 'true'

          apply_override

          record_audit_event

          OT.info "[OverrideDomainVerification] #{custom_domain.display_domain} -> " \
                  "verified=#{custom_domain.verified}, resolving=#{custom_domain.resolving} " \
                  "by #{cust.extid}"

          success_data
        end

        def success_data
          {
            record: {
              domain_id: custom_domain.domainid,
              extid: custom_domain.extid,
              display_domain: custom_domain.display_domain,
              verification_state: custom_domain.verification_state.to_s,
              verified: custom_domain.verified.to_s == 'true',
              verified_by_override: custom_domain.verified_by_override == true,
              resolving: custom_domain.resolving.to_s == 'true',
              ready: custom_domain.ready?,
              updated: custom_domain.updated,
            },
            details: {
              previous_verified: previous_verified,
              previous_resolving: previous_resolving,
              current_verified: custom_domain.verified.to_s == 'true',
              current_resolving: custom_domain.resolving.to_s == 'true',
              verified_changed: (custom_domain.verified.to_s == 'true') != previous_verified,
              resolving_changed: (custom_domain.resolving.to_s == 'true') != previous_resolving,
              message: 'Domain verification flags overridden',
            },
          }
        end

        private

        # Writes the flags the operator named and the timestamp, in one
        # guarded write (CustomDomain::IdentityGuard#save_fields). A domain
        # check can finish after this request read the record: a write of the
        # whole copy would put the earlier ownership result, status and
        # virtual host back. The record is read again after the write, so the
        # audit event and the answer give the flags as stored.
        #
        # @raise [Onetime::RecordNotFound] when the domain was removed or
        #   moved to another organization since it was read
        def apply_override
          fields = []
          unless verified_param.nil?
            custom_domain.verified             = verified_param
            # Marks the flag as operator-asserted so VerifyDomain (refresh
            # job, customer/colonel/CLI verify) does not demote it on the
            # next failed TXT check. Overriding to false clears the marker.
            custom_domain.verified_by_override = verified_param
            fields.push(:verified, :verified_by_override)
          end
          unless resolving_param.nil?
            custom_domain.resolving = resolving_param
            fields << :resolving
          end
          custom_domain.updated = OT.now.to_i
          custom_domain.save_fields(*fields, :updated)
          read_stored_flags
        end

        # The override is stored by now. When the record cannot be read again,
        # the audit event and the answer give this copy, which has the flags
        # the operator named.
        def read_stored_flags
          custom_domain.refresh!
        rescue StandardError => ex
          OT.le "[OverrideDomainVerification] #{custom_domain.display_domain} overridden, " \
                "but not read again: #{ex.class}: #{ex.message}"
        end

        def record_audit_event
          Onetime::ColonelAuditEvent.record(
            actor: cust.extid,
            verb: AUDIT_VERB,
            target: custom_domain.extid,
            result: :success,
            detail: {
              previous_verified: previous_verified,
              previous_resolving: previous_resolving,
              new_verified: verified_param.nil? ? '(unchanged)' : verified_param,
              new_resolving: resolving_param.nil? ? '(unchanged)' : resolving_param,
              current_state: custom_domain.verification_state.to_s,
            },
          )
        end

        # Parse an optional boolean parameter.
        # Returns true, false, or nil (when param is absent or blank).
        # Any other value is rejected loudly: silently coercing garbage
        # (e.g. "maybe") to false could clear a manually-verified domain.
        def parse_optional_boolean(value, field:)
          return nil if value.nil?
          return nil if value.to_s.strip.empty?

          return true  if OT::Utils.explicit_yes?(value)
          return false if OT::Utils.explicit_no?(value)

          raise_form_error("Invalid boolean value for #{field}: #{value.inspect}", field: field)
        end
      end
    end
  end
end
