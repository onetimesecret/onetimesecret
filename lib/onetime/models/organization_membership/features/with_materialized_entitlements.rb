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

        # Publishes a membership's entitlements for its stored role, and
        # optionally changes that role, in one step. The stored record decides:
        # a copy loaded before a removal or a role change writes nothing back.
        # KEYS: the record, then its plan, grants, revokes and effective sets.
        # ARGV: for each role, its stamp and its entitlements as stored values;
        # then, for a role change, the role the caller expects, the new role,
        # and the new role and updated_at as stored values.
        # Returns the outcome, the role and the stamp.
        STORE_ROLE_SCRIPT = <<~LUA
          if redis.call('EXISTS', KEYS[1]) == 0 then return {'removed'} end

          -- Read a field as Familia does: empty or null is no value, and text
          -- that is not JSON is the value itself. The second result says that
          -- it was such text.
          local function field(name)
            local raw = redis.call('HGET', KEYS[1], name)
            if not raw or raw == '' then return nil end
            local ok, value = pcall(cjson.decode, raw)
            if not ok then return raw, true end
            if value == cjson.null then return nil end
            return tostring(value)
          end

          local role = field('role') or 'member'

          local changes = ARGV[2] ~= nil
          if changes then
            if role ~= ARGV[2] then return {'role_changed', role} end
            role = ARGV[3]
          end

          local template = cjson.decode(ARGV[1])[role]
          if not template then return {'no_template', role} end

          if changes then
            redis.call('HSET', KEYS[1], 'role', ARGV[4], 'updated_at', ARGV[5])
          end
          -- The capability checks compare stored values, so store plain text as
          -- JSON. After a role change the role is JSON already.
          for _, name in ipairs({'role', 'status'}) do
            local value, plain = field(name)
            if plain then redis.call('HSET', KEYS[1], name, cjson.encode(value)) end
          end
          redis.call('HSET', KEYS[1], 'materialized_entitlements_at', template.stamp)
          redis.call('DEL', KEYS[2])
          for _, entitlement in ipairs(template.entitlements) do
            redis.call('SADD', KEYS[2], entitlement)
          end
          redis.call('SUNIONSTORE', KEYS[5], KEYS[2], KEYS[3])
          redis.call('SDIFFSTORE', KEYS[5], KEYS[5], KEYS[4])
          return {'stored', role, template.stamp}
        LUA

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
          # Writes to entitlements_plan, then applies grants and revokes.
          #
          # The role is the stored one, not this copy's, and only the
          # entitlements are written. This copy may be old: a plan change
          # loads all members first and then materializes them one by one. A
          # membership removed in the meantime is not stored again, and a role
          # changed in the meantime stays.
          #
          # Called from:
          # - activate! (invite acceptance)
          # - ensure_membership (SSO first-auth)
          # - Org plan change (via background job re-materializing all members)
          #
          # @param org [Organization, nil] Pre-loaded org to avoid N+1 Redis lookup
          # @return [Boolean, nil] True if materialization succeeded, false if
          #   there is no org or no template for the role, nil if the
          #   membership is not stored (removed, or never saved)
          def materialize_for_role!(org = nil)
            org ||= organization
            return false unless org

            case store_role_entitlements(org)
            when :stored then true
            when :removed then nil
            else false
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
            # role. Same order as publish_entitlement_sets:
            # (plan ∪ grants) − revokes.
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

          # Run STORE_ROLE_SCRIPT and bring this copy in line with the result.
          #
          # Uses org.entitlements (which has plan/free-tier fallback chain)
          # instead of org.materialized_entitlements (which may be empty for
          # unmaterialized orgs). Every role's set goes to the script, which
          # picks by the stored role.
          #
          # @param org [Organization]
          # @param new_role [String, nil] change the role from this copy's to
          #   this one; nil keeps the stored role
          # @return [Symbol] :stored, :removed, :role_changed or :no_template
          def store_role_entitlements(org, new_role: nil)
            now              = Familia.now
            org_entitlements = org.entitlements.to_set
            templates        = Onetime::OrganizationMembership::ROLE_ENTITLEMENTS.transform_values do |template|
              effective = (org_entitlements & template).to_a
              {
                stamp: serialize_value("#{now.to_i}:#{self.class.entitlements_content_hash(effective)}"),
                entitlements: effective.map { |name| entitlements_plan.serialize_value(name) },
              }
            end

            argv = [JSON.generate(templates)]
            argv.push(role || 'member', new_role, serialize_value(new_role), serialize_value(now.to_f)) if new_role

            outcome, stored_role, stamp = dbclient.eval(
              STORE_ROLE_SCRIPT,
              keys: [dbkey, entitlements_plan.dbkey, entitlements_grants.dbkey,
                     entitlements_revokes.dbkey, materialized_entitlements.dbkey],
              argv: argv,
            )
            return outcome.to_sym unless outcome == 'stored'

            self.role                         = stored_role
            self.materialized_entitlements_at = deserialize_value(stamp)
            self.updated_at                   = now.to_f if new_role
            clear_dirty!(:role, :materialized_entitlements_at, *(:updated_at if new_role))
            :stored
          end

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
