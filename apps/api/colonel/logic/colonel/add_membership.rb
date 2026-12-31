# apps/api/colonel/logic/colonel/add_membership.rb
#
# frozen_string_literal: true

require_relative '../base'
require_relative 'membership_resolvers'
require 'onetime/operations/memberships/add'

module ColonelAPI
  module Logic
    module Colonel
      # Add a member to an organization (Colonel) — #3731.
      #
      # POST /api/colonel/organizations/:org_id/members
      # Body: { "customer": "user@example.com", "role": "admin" }
      #
      # Thin adapter over {Onetime::Operations::Memberships::Add} — the single,
      # audited, entitlement-materializing implementation. The OP owns the
      # ColonelAuditEvent (do NOT audit here).
      #
      # The customer must already have an account (this endpoint does not create
      # invitations — that is the invite flow's job).
      #
      # Security invariant: BOTH the router (role=colonel) AND this logic
      # (verify_one_of_roles!) enforce the colonel role.
      class AddMembership < ColonelAPI::Logic::Base
        include MembershipResolvers

        attr_reader :org, :customer, :role, :result

        def process_params
          @org_id      = sanitize_identifier(params['org_id'])
          # Email-tolerant: the docstring above advertises
          # {"customer": "user@example.com"} and sanitize_identifier would strip
          # the '@' and '.' out of it. See AccountIdentifier.
          @customer_id = sanitize_account_identifier(params['customer'])
          @role        = sanitize_plain_text(params['role']).to_s.downcase
          @role        = 'member' if @role.empty?
        end

        def raise_concerns
          verify_one_of_roles!(colonel: true)

          raise_form_error('Organization ID is required', field: :org_id) if @org_id.to_s.empty?
          raise_form_error('Customer is required', field: :customer) if @customer_id.to_s.empty?

          @org = resolve_org(@org_id)
          raise_not_found('Organization not found') unless @org&.exists?

          @customer = resolve_customer(@customer_id)
          raise_not_found('Customer not found') unless @customer

          # TIER 1 (#4326), as SetMembershipRole is: it hands an account access
          # to that org's data, with any role up to owner. The URL carries the
          # org id; the confirmation is its NAME.
          guard_destructive_action!(
            tier: :destructive,
            confirm_with: org_confirm_token(org),
            confirm_subject: "the organization's name",
            field: :org_id,
          )
          charge_destructive_budget!
        end

        def process
          @result = Onetime::Operations::Memberships::Add.new(
            org: org,
            customer: customer,
            role: role,
            actor: cust.extid, # acting colonel's PUBLIC id (never an objid)
          ).call

          handle_result_status

          OT.info "[AddMembership] org=#{org.extid} member=#{customer.extid} " \
                  "status=#{result.status} role=#{result.role}"

          success_data
        end

        def success_data
          {
            record: {
              org_id: org.extid,
              member_id: customer.extid,
              status: result.status.to_s,
              role: result.role,
            },
          }
        end

        private

        def handle_result_status
          case result.status
          when :anonymous_owner
            raise_form_error('Cannot grant ownership to an anonymous customer', field: :customer)
          when :invalid_role
            raise_form_error(
              "Invalid role '#{role}'. Must be one of: #{Onetime::Operations::Memberships::Add::VALID_ROLES.join(', ')}",
              field: :role,
            )
          end
        end
      end
    end
  end
end
