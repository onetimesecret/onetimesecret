# lib/onetime/models/organization_membership/features/with_materialized_entitlements.rb
#
# frozen_string_literal: true

require_relative '../../features/entitlement_set_operations'

module Onetime
  module Models
    module Features
      # Membership-Level Materialized Entitlement Feature (ADR-012 Stage 3)
      #
      # Extends OrganizationMembership with the same materialization storage
      # that organizations use, enabling role-aware entitlement checks.
      #
      # Materialization formula:
      #   membership.entitlements = org.materialized_entitlements ∩ ROLE_ENTITLEMENTS[role]
      #
      # The intersection ensures a membership never exceeds its org's plan,
      # while ROLE_ENTITLEMENTS restricts which plan entitlements the role
      # template permits.
      #
      # Fields (same as Organization's WithMaterializedEntitlements):
      # - entitlements_plan: Set populated by materialize_for_role!
      # - entitlements_grants: Operator-added entitlements (per-member overrides)
      # - entitlements_revokes: Operator-removed entitlements (per-member overrides)
      # - materialized_entitlements: Effective set after reconciliation
      # - materialized_entitlements_at: Timestamp + content hash
      #
      # Reconciliation order: entitlements_plan + grants - revokes
      #
      # Usage:
      #   membership.materialize_for_role!         # computes from org + role
      #   membership.can?('custom_domains')        # => true/false
      #   membership.entitlements                  # => ["api_access", ...]
      #
      module MembershipMaterializedEntitlements
        Familia::Base.add_feature self, :membership_materialized_entitlements

        # Compute content hash for entitlement set (for staleness detection)
        # Defined at module level for testability.
        #
        # @param entitlements [Array<String>] Entitlement strings
        # @return [String] Short hash of sorted, joined entitlements
        def self.entitlements_content_hash(entitlements)
          content = entitlements.sort.join(',')
          Digest::SHA256.hexdigest(content)[0, 12]
        end

        def self.included(base)
          OT.ld "[features] #{base}: #{name}" if defined?(OT)

          base.include InstanceMethods
          base.extend ClassMethods

          # Role-derived entitlements (computed from org ∩ role template)
          base.set :entitlements_plan

          # Operator overrides (grants add, revokes remove at membership level)
          base.set :entitlements_grants
          base.set :entitlements_revokes

          # Effective entitlements after reconciliation
          base.set :materialized_entitlements

          # Materialization metadata: "timestamp:content_hash"
          base.field :materialized_entitlements_at
        end

        module ClassMethods
          # Forward to module-level method for consistency
          def entitlements_content_hash(entitlements)
            MembershipMaterializedEntitlements.entitlements_content_hash(entitlements)
          end
        end

        module InstanceMethods
          include EntitlementSetOperations

          # Materialize entitlements for this membership based on role.
          #
          # Computes: org.materialized_entitlements ∩ ROLE_ENTITLEMENTS[role]
          # Writes to entitlements_plan, then reconciles via apply_entitlements.
          #
          # Called from:
          # - activate! (invite acceptance)
          # - ensure_membership (SSO first-auth)
          # - Role change
          # - Org plan change (via background job re-materializing all members)
          #
          # @param org [Organization, nil] Pre-loaded org to avoid N+1 Redis lookup
          # @return [Boolean] True if materialization succeeded
          def materialize_for_role!(org = nil)
            org ||= organization
            return false unless org

            current_role  = role || 'member'
            role_template = Onetime::OrganizationMembership::ROLE_ENTITLEMENTS[current_role]
            return false unless role_template

            # Intersection: org's entitlements ∩ role template
            # Uses org.entitlements (which has plan/free-tier fallback chain) instead of
            # org.materialized_entitlements (which may be empty for unmaterialized orgs).
            # This ensures membership never exceeds org's plan (ADR-012 Stage 3)
            org_entitlements       = org.entitlements.to_set
            effective_entitlements = (org_entitlements & role_template).to_a

            # Compute content hash and set metadata
            content_hash                      = self.class.entitlements_content_hash(effective_entitlements)
            self.materialized_entitlements_at = "#{Familia.now.to_i}:#{content_hash}"

            # Save scalar, then execute collection operations
            save_with_collections do
              entitlements_plan.clear
              effective_entitlements.each { |e| entitlements_plan.add(e) }
              apply_entitlements
            end
          end

          # Check if entitlements are materialized
          #
          # @return [Boolean] True if entitlements have been materialized
          def entitlements_materialized?
            !materialized_entitlements_at.to_s.empty?
          end

          # Get effective entitlements for this membership.
          #
          # When a request-scoped preview is active (ADR-020), the
          # materialized set is deliberately ignored and entitlements are
          # recomputed as org ∩ role — the org side resolves through the
          # preview-aware Organization#entitlements, and the role
          # intersection is preserved so preview simulates a different plan,
          # never a different role. Materialized and unmaterialized
          # memberships behave identically during preview.
          #
          # Otherwise: if materialized, returns from
          # materialized_entitlements; else computes on-the-fly from
          # (org ∩ role ∪ grants) − revokes (fallback for memberships
          # created before materialization was wired in).
          #
          # @return [Array<String>] List of entitlement strings
          def entitlements
            return compute_entitlements_from_role if Onetime::EntitlementPreview.active?

            if entitlements_materialized?
              return materialized_entitlements.to_a
            end

            # Fallback: compute from org + role without persisting, then apply
            # the operator overrides the materialized set would carry.
            # Grant/revoke write those sets whether or not the membership was
            # ever materialized; without this, a revoke on such a membership
            # was reported applied while #entitlements still answered org ∩
            # role (OTS-LOGIC-entitlement-revoke-silent-noop). Same order as
            # publish_entitlement_sets: (plan ∪ grants) − revokes.
            (compute_entitlements_from_role | entitlements_grants.to_a) - entitlements_revokes.to_a
          end

          # Check if membership has a specific entitlement
          #
          # @param entitlement [String, Symbol] Entitlement to check
          # @return [Boolean] True if membership has the entitlement
          def can?(entitlement)
            entitlements.include?(entitlement.to_s)
          end

          # Parse materialized_entitlements_at into components
          #
          # @return [Hash, nil] { timestamp:, content_hash: } or nil if not set
          def materialized_entitlements_at_parsed
            return nil if materialized_entitlements_at.to_s.empty?

            parts = materialized_entitlements_at.to_s.split(':')
            return nil unless parts.length == 2

            {
              timestamp: parts[0].to_i,
              content_hash: parts[1],
            }
          end

          private

          # Compute entitlements from org + role without persisting.
          # Used as fallback for unmaterialized memberships.
          #
          # @return [Array<String>] Computed entitlements
          def compute_entitlements_from_role
            org = organization
            return [] unless org

            current_role  = role || 'member'
            role_template = Onetime::OrganizationMembership::ROLE_ENTITLEMENTS[current_role]
            return [] unless role_template

            # Uses org.entitlements (which has plan/free-tier fallback chain) instead of
            # org.materialized_entitlements (which may be empty for unmaterialized orgs).
            org_entitlements = org.entitlements.to_set
            (org_entitlements & role_template).to_a
          end
        end
      end
    end
  end
end
