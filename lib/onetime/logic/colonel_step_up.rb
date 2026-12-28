# lib/onetime/logic/colonel_step_up.rb
#
# frozen_string_literal: true

module Onetime
  module Logic
    # The check side of the colonel step-up (sudo) window (#4327).
    #
    # ColonelAPI::Logic::Colonel::Elevation grants and drops the window, and
    # its header describes where the window is stored and why it names an
    # account. The check is here because the colonel role also acts outside
    # /api/colonel: on the customer APIs it stands in for a membership in any
    # organization, and an action that asks for step-up in the console asks
    # for it there too.
    module ColonelStepUp
      # STRING key: the session stores its data under string keys.
      SESSION_KEY = 'elevated_until'

      # 10 minutes: long enough for a multi-step triage session, short enough
      # that an idle console is not a standing destructive capability.
      DEFAULT_WINDOW = 600

      def elevation_enabled?
        OT.conf.get('site.admin.elevation.enabled', true) != false
      end

      def elevation_window
        value = OT.conf.get('site.admin.elevation.window', nil).to_i
        value.positive? ? value : DEFAULT_WINDOW
      end

      # The stored capability, or nil. Identity-bound: a record naming a
      # different extid is IGNORED, never honoured.
      #
      # Tolerates both shapes the sidecar can hand back — a Hash (the codec
      # round-trips JSON objects natively) and a JSON string (a plaintext or
      # pre-decode read) — and treats anything else, including the bare epoch
      # an earlier draft would have written, as no elevation at all.
      def elevation_record
        raw = sess && sess[SESSION_KEY]
        raw = Familia::JsonSerializer.parse(raw) if raw.is_a?(String) && raw.start_with?('{')
        return nil unless raw.is_a?(Hash)

        holder = raw['extid'].to_s
        return nil if holder.empty? || holder != cust&.extid.to_s

        raw
      rescue StandardError
        nil
      end

      def elevated_until
        elevation_record&.fetch('exp', 0).to_i
      end

      def elevated?
        elevated_until > Familia.now.to_i
      end

      # Refuse unless the session holds a live, identity-matched step-up window
      # (#4327). No-op when elevation is disabled by config.
      #
      # Writes NO audit event: a Forbidden-family rejection is drivable on demand
      # by whoever holds the cookie, and the operator trail is count-capped with
      # no TTL.
      #
      # @param remedy [String] what the caller has to do first
      # @raise [Onetime::ElevationRequired] 403
      def require_elevation!(remedy: 'Re-authenticate to continue (POST /api/colonel/elevation)')
        return unless elevation_enabled?
        return if elevated?

        raise Onetime::ElevationRequired.new(
          "Step-up authentication required. #{remedy}, then retry within #{elevation_window / 60} minutes.",
          window: elevation_window,
        )
      end

      # For a customer API action whose console counterpart is a TIER 1 verb
      # (ColonelAPI::DestructiveActions): ask for step-up when the colonel role
      # is what permits it.
      #
      # Call it after the route's own authorization, so a caller without access
      # still gets that refusal. A colonel whose own active membership permits
      # the action through its role is an ordinary member of that organization
      # and is not asked. A per-member grant does not count: a colonel can give
      # one to any member, without step-up. A revoke does.
      #
      # A request without a session (an API key) has no window and is refused.
      #
      # @param organization [Onetime::Organization] the organization acted on
      # @param capabilities [Array<String>] what a member needs for the action
      # @param entitlement [String, nil] the entitlement a member needs for it
      # @yieldparam membership [Onetime::OrganizationMembership] the caller's
      #   own active membership, where the rule is about the role itself
      # @raise [Onetime::ElevationRequired] 403
      def require_operator_step_up!(organization, *capabilities, entitlement: nil)
        if capabilities.empty? && entitlement.nil? && !block_given?
          raise ArgumentError, 'Name the capabilities, the entitlement or give a block'
        end
        return unless has_system_role?('colonel')

        membership = membership_in(organization)
        if membership&.active? &&
           capabilities.all? { |capability| role_gives_capability?(membership, capability) } &&
           (entitlement.nil? || role_gives_entitlement?(membership, entitlement)) &&
           (!block_given? || yield(membership))
          return
        end

        require_elevation!(remedy: 'Confirm your password in the Admin area')
      end

      private

      def role_gives_capability?(membership, capability)
        defaults = Onetime::OrganizationMembership::ROLE_CAPABILITIES[membership.role]
        !!defaults&.include?(capability) && membership.has_capability?(capability)
      end

      # Reads the revokes as well: under an entitlement preview can? answers
      # for the previewed plan and leaves them out.
      def role_gives_entitlement?(membership, entitlement)
        defaults = Onetime::OrganizationMembership::ROLE_ENTITLEMENTS[membership.role]
        !!defaults&.include?(entitlement) &&
          membership.can?(entitlement) &&
          !membership.entitlements_revokes.member?(entitlement)
      end
    end
  end
end
