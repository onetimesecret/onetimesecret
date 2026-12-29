# lib/onetime/models/organization_membership.rb
#
# frozen_string_literal: true

require 'securerandom'
require_relative '../authorization/registry'

module Onetime
  # OrganizationMembership - Through model for Organization/Customer participation
  #
  # This model is auto-created/destroyed by Familia's participates_in :through option.
  # It stores rich membership data (roles, invitations, audit trails) beyond what
  # the sorted set membership tracking provides.
  #
  # Key Structure:
  #   Redis key: organization:{org.objid}:customer:{cust.objid}:org_membership
  #   The key is deterministic, enabling direct lookup without scanning.
  #
  # Usage:
  #   # Auto-created when adding member with :through
  #   membership = org.add_members_instance(customer, through_attrs: { role: 'admin' })
  #   membership.role  #=> 'admin'
  #
  #   # Chaining pattern
  #   membership = org.add_members_instance(customer)
  #   membership.role = 'owner'
  #   membership.save
  #
  #   # Auto-destroyed when removing member
  #   org.remove_members_instance(customer)  # Destroys membership too
  #
  # Invitation Flow (pending status):
  #   # Create invite for non-existent user
  #   membership = OrganizationMembership.new(
  #     organization_objid: org.objid,
  #     invited_email: 'user@example.com',
  #     status: 'pending',
  #     token: SecureRandom.urlsafe_base64(32)
  #   )
  #   membership.save
  #
  #   # Accept invite (customer_objid nil -> filled, status -> active)
  #
  # Opaque Identifier Pattern:
  # API responses return organization.extid (not objid) to prevent enumeration.
  # See safe_dump_fields for serialization details.
  #
  # rubocop:disable-next Metrics/ClassLength
  class OrganizationMembership < Familia::Horreum
    include Familia::Features::Autoloader

    using Familia::Refinements::TimeLiterals

    INVITATION_TTL_SECONDS = 7.days.to_i

    # The stored role is not the one the caller's copy was loaded with; see
    # #change_role!. Load the membership and check it again before a retry.
    class RoleChanged < Onetime::Problem; end

    # The stored invitation is gone or no longer pending: somebody revoked or
    # declined it after the caller's copy was loaded. See #activate!.
    class InvitationNotPending < Onetime::Problem; end

    # Replaces the token of a stored, pending invitation; see #rotate_token!.
    # KEYS: the record, its organization's staging set, the token index.
    # ARGV: the invitation's objid as the index stores it (plain) and as the
    # staging set does (JSON), the new token as an index field, the new token
    # and invited_at as stored fields, and '1' to count a resend. Returns
    # false without a write when the invitation is not pending, else
    # resend_count.
    #
    # It reads what Familia reads. A field that is not JSON is the value
    # itself. Either form of the objid is this invitation: Familia before 2.10
    # wrote index entries as JSON, and HashKey#release_field accepts both too.
    # An entry left behind here would keep the old link in the index.
    ROTATE_TOKEN_SCRIPT = <<~LUA
      local function field(name)
        local raw = redis.call('HGET', KEYS[1], name)
        if not raw then return nil end
        local ok, value = pcall(cjson.decode, raw)
        if ok then return value end
        return raw
      end

      if field('status') ~= 'pending' then return false end
      if not (redis.call('ZSCORE', KEYS[2], ARGV[1]) or redis.call('ZSCORE', KEYS[2], ARGV[2])) then
        return false
      end

      local old = field('token')
      if type(old) == 'string' then
        local owner = redis.call('HGET', KEYS[3], old)
        if owner == ARGV[1] or owner == ARGV[2] then
          redis.call('HDEL', KEYS[3], old)
        end
      end

      local resends = tonumber(field('resend_count')) or 0
      if ARGV[6] == '1' then
        resends = resends + 1
        redis.call('HSET', KEYS[1], 'resend_count', resends)
      end
      redis.call('HSET', KEYS[1], 'token', ARGV[4], 'invited_at', ARGV[5])
      redis.call('HSET', KEYS[3], ARGV[3], ARGV[1])
      return resends
    LUA

    # Deletes a stored invitation only while it is pending and was last sent
    # before the cutoff; see #delete_expired!. KEYS: the record. ARGV: the
    # cutoff in epoch seconds. Returns the number of records deleted.
    DELETE_EXPIRED_SCRIPT = <<~LUA
      local function field(name)
        local raw = redis.call('HGET', KEYS[1], name)
        if not raw then return nil end
        local ok, value = pcall(cjson.decode, raw)
        if ok then return value end
        return raw
      end

      if field('status') ~= 'pending' then return 0 end
      local sent_at = tonumber(field('invited_at'))
      if not sent_at or sent_at >= tonumber(ARGV[1]) then return 0 end
      return redis.call('DEL', KEYS[1])
    LUA

    # Role -> Entitlement Templates (ADR-012 Stage 3)
    #
    # Defines which entitlements each role template permits. The hierarchy
    # composes via set union: owner includes admin, admin includes member.
    #
    # At materialization, effective entitlements are:
    #   org.materialized_entitlements ∩ ROLE_ENTITLEMENTS[role]
    #
    # Legacy entitlement checks use this role-scoped result. Capability checks
    # use ROLE_CAPABILITIES and the membership's grants and revokes.
    #
    # Categories mirror billing.example.yaml entitlement definitions:
    # - owner: org-level management, billing, SSO, IP rules, workspace branding
    # - admin: member management, custom domains, audit, secret display/branding
    # - member: core usage entitlements
    #
    MEMBER_ENTITLEMENTS = Set[
      'create_secrets',
      'view_receipt',
      'api_access',
      'extended_default_expiration',
      'notifications',
    ].freeze

    ADMIN_ENTITLEMENTS = Set[
      'audit_logs',
      'manage_members',
      'custom_domains',
      'homepage_secrets',
      'incoming_secrets',
      'custom_branding',
      'custom_privacy_defaults',
    ].freeze

    OWNER_ENTITLEMENTS = Set[
      'ip_access_rules',
      'homepage_network_rules',
      'workspace_branding',
      'custom_mail_sender',
      'flexible_from_domain',
      'custom_signin_config',
      'custom_signup_validation',
      'base_domain_signup',
      'manage_sso',
      'manage_org',
      'manage_billing',
    ].freeze

    ROLE_ENTITLEMENTS = {
      'owner' => (OWNER_ENTITLEMENTS | ADMIN_ENTITLEMENTS | MEMBER_ENTITLEMENTS).freeze,
      'admin' => (ADMIN_ENTITLEMENTS | MEMBER_ENTITLEMENTS).freeze,
      'member' => MEMBER_ENTITLEMENTS.freeze,
    }.freeze

    # Defaults for active memberships, independent of the plan entitlement templates.
    ROLE_CAPABILITIES = Onetime::Authorization::Registry.role_capabilities
    CAPABILITIES      = Onetime::Authorization::Registry.capabilities

    # REQUIRED: Through models must have object_identifier for deterministic keys
    feature :object_identifier
    feature :relationships
    feature :safe_dump
    feature :housekeeping
    feature :membership_materialized_entitlements
    feature :membership_capabilities

    prefix :org_membership
    identifier_field :objid

    # API serialization fields
    # Use safe_dump for consistent API responses across all invitation endpoints
    safe_dump_fields(
      { id: ->(obj) { obj.objid } },
      { organization_id: ->(obj) { obj.organization&.extid } },
      { email: ->(obj) { obj.invited_email } },
      :role,
      :status,
      :invited_by,
      :invited_at,
      { expires_at: ->(obj) { obj.invitation_expires_at } },
      { expired: ->(obj) { obj.expired? } },
      :resend_count,
      :domain_scope_id,
      { domain_scoped: ->(obj) { obj.domain_scoped? } },
      :provisioning_source,
    )

    # Foreign keys - auto-set by ThroughModelOperations
    # Pattern: {prefix}_objid matches Familia's auto-set convention
    field :organization_objid  # FK to Organization (always set)
    field :customer_objid      # FK to Customer (nil for pending invites)

    # Role hierarchy: owner > admin > member
    # - owner: Full access, billing, delete org
    # - admin: Manage members, settings (no billing/delete)
    # - member: Use features, view members
    field :role

    # Status: active, pending, declined, expired
    field :status

    # Invitation tracking
    field :invited_by       # Customer objid who sent invite
    field :invited_email    # Email for pending invites (before account exists)
    field :invited_at       # Timestamp of invitation
    field :resend_count     # Number of times invite was resent

    # Membership timestamps
    field :joined_at        # When membership became active

    # Cache invalidation - auto-set by ThroughModelOperations
    field :updated_at

    # Secure token for invitation links
    # Format: /invite/:token
    field :token

    field :domain_scope_id

    # How this membership was provisioned. Lifecycle attribution, independent
    # of role. Expected values: 'invited', 'sso', 'scim' (future). Nil for
    # self-created owner rows (no upstream provisioning).
    field :provisioning_source

    # Indexes for fast lookups
    unique_index :token, :token_lookup

    def init
      @status       ||= 'active'
      @role         ||= 'member'
      @joined_at    ||= Familia.now.to_f if @status == 'active'
      @resend_count ||= 0
      nil
    end

    # Check if this is an active membership
    def active?
      status == 'active'
    end

    # Check if this is a pending invitation
    def pending?
      status == 'pending'
    end

    # Check if invitation has expired (7 days by default)
    def expired?(ttl_seconds = INVITATION_TTL_SECONDS)
      return false unless pending?
      return false unless invited_at

      (Familia.now.to_f - invited_at.to_f) > ttl_seconds
    end

    # Calculate invitation expiration timestamp (for API responses)
    # Returns nil for non-pending invitations
    def invitation_expires_at
      return nil unless invited_at

      invited_at.to_f + INVITATION_TTL_SECONDS
    end

    # Get the organization this membership belongs to
    # Memoized to avoid repeated Redis lookups within same request
    def organization
      return nil unless organization_objid

      @organization ||= Onetime::Organization.load(organization_objid)
    end

    # Get the customer (member) this membership belongs to
    # Memoized to avoid repeated Redis lookups within same request
    def customer
      return nil unless customer_objid

      @customer ||= Onetime::Customer.load(customer_objid)
    end

    # Get the customer who sent this invitation
    # Memoized to avoid repeated Redis lookups within same request
    def inviter
      return nil unless invited_by

      @inviter ||= Onetime::Customer.load(invited_by)
    end

    # Role checks
    def owner?
      role == 'owner'
    end

    def admin?
      role == 'admin' || owner?
    end

    def member?
      role == 'member' || admin?
    end

    # Change the membership's role and re-materialize entitlements.
    #
    # ADR-012 Stage 3: Role changes trigger re-materialization so the effective
    # entitlement set reflects the new role template. This is the canonical way
    # to change a membership's role — direct assignment (self.role = 'admin')
    # does not trigger re-materialization.
    #
    # The role, updated_at and the entitlement sets are written in one atomic
    # step, and only if the stored membership still has the role this copy was
    # loaded with. The caller's checks (not an owner, not the last owner) were
    # made on that role. A save would write the whole copy: it would store a
    # removed membership again, which grants access without an entry in the
    # member list, and undo another role change.
    #
    # @param new_role [String] The new role ('owner', 'admin', or 'member')
    # @return [Boolean] True if role change and materialization succeeded
    # @raise [Onetime::Problem] If new_role is invalid, or the organization is
    #   gone; nothing was written
    # @raise [Onetime::RecordNotFound] If the membership was removed since this
    #   copy was loaded; nothing was written
    # @raise [RoleChanged] If another request changed the role since this copy
    #   was loaded; nothing was written
    def change_role!(new_role)
      new_role = new_role.to_s
      unless ROLE_ENTITLEMENTS.key?(new_role)
        raise Onetime::Problem, "Invalid role: #{new_role}. Must be one of: #{ROLE_ENTITLEMENTS.keys.join(', ')}"
      end

      return true if role == new_role # No-op if unchanged

      org = organization
      raise Onetime::Problem, "Materialization failed for role change to #{new_role}" unless org

      case store_role_entitlements(org, new_role: new_role)
      when :removed
        raise Onetime::RecordNotFound, 'The membership no longer exists'
      when :role_changed
        raise RoleChanged, 'The role was changed by another request'
      end

      true
    end

    def org_scoped?
      domain_scope_id.to_s.empty?
    end

    def domain_scoped?
      !org_scoped?
    end

    # Fail-closed: nil domain = no access (either a bug upstream
    # or a legitimate "no domain context" case — deny either way).
    def can_access_domain?(domain)
      return false if domain.nil?

      org_scoped? || domain_scope_id == domain.objid
    end

    # Accept a pending invitation (invitee consent step)
    #
    # Records the recipient's intent to join. Consumes the one-shot token and
    # pending-state lookup indexes so the invite URL stops resolving — even
    # if final activation is deferred for admin approval. When the
    # organization does not require approval (the default), accept! auto-
    # promotes via activate! and the membership becomes active in one call.
    #
    # State transitions:
    #   pending → accepted (when organization.requires_admin_approval?)
    #   pending → active   (when no approval required; via activate!)
    #
    # Side-effect placement matrix:
    #   activate! — token consumed, invitation removed, joined_at set, customer
    #     added to members (one step), then entitlements materialized
    #   accept!   — consumes the token itself only when approval is required
    #
    # @param customer [Onetime::Customer] The customer accepting the invite
    # @param provisioning_source [String, nil] Lifecycle attribution forwarded
    #   to activate! for the activated membership (e.g. 'invited', 'sso').
    # @return [Boolean] true if acceptance succeeded
    # @raise [Onetime::Problem] if invitation is expired, declined, or
    #   the accepting customer's email does not match the invited email
    # @raise [InvitationNotPending] if the invitation was revoked or declined
    #   since this copy was loaded; nothing was written
    def accept!(customer, provisioning_source: nil)
      # Idempotency guard: if the customer was concurrently added to the org
      # (e.g. by another process calling add_members_instance), return the
      # existing membership rather than attempting a second activation that
      # could corrupt indexes or fail on the already-destroyed staged model.
      if active? || organization&.member?(customer)
        OT.info "[accept!] Customer #{customer.custid} already active in org #{organization_objid} — skipping activation"
        return true
      end

      raise Onetime::Problem, 'Invitation expired' if expired?
      raise Onetime::Problem, 'Invitation declined' if status == 'declined'

      # Defense-in-depth email match. The primary check happens earlier in
      # the request lifecycle (apps/web/auth/config/hooks/account.rb
      # before_create_account and apps/api/invite/logic/invites/*#raise_concerns)
      # so account creation aborts before partial Redis state lands.
      emails_match = invited_email.nil? ||
                     OT::Utils.normalize_email(customer.email) ==
                     OT::Utils.normalize_email(invited_email)
      raise Onetime::Problem, 'Email mismatch' unless emails_match

      org = organization
      raise Onetime::Problem, 'Organization not found' unless org

      if org.requires_admin_approval?
        await_approval(customer)
      else
        # Auto-promote: no approval required, activate inline. This consumes
        # the token in the same step, so a failure leaves the link usable.
        activate!(customer, provisioning_source: provisioning_source)
      end

      true
    end

    # Promote a staged or accepted membership to active.
    #
    # Owns the staged → active transition via activate_members_instance.
    # Invoked inline from accept! for orgs that do not require admin approval,
    # and (in a follow-up iteration) from an explicit /approve endpoint when
    # approval is required.
    #
    # In one atomic step, and only while the stored invitation is pending:
    # - Add customer to org.members (active sorted set)
    # - Add org to customer's participation reverse index
    # - Remove from org.pending_invitations (staging set)
    # - Create composite-keyed through model
    # - Delete UUID-keyed staged model and its token
    #
    # So an invitation that is revoked at the same moment is either revoked or
    # accepted, never both. Familia's activate_members_instance adds the member
    # first and looks for the invitation afterwards: a revoked one left an
    # entry in org.members without a membership, which no member list shows and
    # no removal finds.
    #
    # @param customer [Onetime::Customer] The customer becoming active
    # @param provisioning_source [String, nil] Lifecycle attribution stored
    #   on the activated membership.
    # @return [Boolean] true if activation succeeded
    # @raise [InvitationNotPending] if the invitation was revoked or declined
    #   since this copy was loaded; nothing was written
    def activate!(customer, provisioning_source: nil)
      org = organization
      raise Onetime::Problem, 'Organization not found' unless org

      if active? || org.member?(customer)
        OT.info "[activate!] Customer #{customer.custid} already active in org #{organization_objid} — skipping"
        return true
      end

      activated = store_activated(org, customer, provisioning_source)
      # Another request accepted this invitation for the same customer.
      return true unless activated

      # Materialize entitlements for the activated membership (ADR-012 Stage 3).
      # Computes org.entitlements ∩ ROLE_ENTITLEMENTS[role] and persists to Redis.
      # Uses the activated model (composite-keyed) which has the correct org reference.
      begin
        activated.materialize_for_role!
      rescue StandardError => ex
        # Materialization is degradable — the fallback path in entitlements()
        # computes on-the-fly from org + role. Log and continue.
        OT.le '[activate!] entitlement materialization failed, fallback applies',
          exception: ex,
          membership_objid: activated.objid
      end

      # Update in-memory state so callers see the activated state.
      # The UUID-keyed Redis entry is already destroyed by activate.
      # Setting objid to the composite key ensures that refresh! and
      # load(objid) work correctly post-activate.
      self.objid          = activated.objid
      self.customer_objid = customer.objid
      self.status         = 'active'
      self.joined_at      = activated.joined_at
      self.token          = nil

      true
    end

    # Decline a pending invitation
    #
    # Cleans up indexes to prevent stale entries from accumulating:
    #   - token_lookup: removed (token is cleared anyway)
    #   - pending_invitations: removed from staging set (quota accuracy)
    #
    # The record itself is preserved with status='declined' for audit purposes.
    # Does NOT use unstage_members_instance because that destroys the model.
    #
    def decline!
      raise Onetime::Problem, 'Cannot decline active membership' if active?

      # Capture old token before clearing (needed for index cleanup)
      old_token = token

      self.status = 'declined'
      self.token  = nil
      save

      # Clean up token index AFTER save (save re-adds indexes via auto_update_class_indexes)
      self.class.token_lookup.remove_field(old_token) if old_token

      # Remove from org's pending_invitations staging set (preserves the record)
      organization&.pending_invitations&.remove(objid)
    end

    # Separate from the staged record, which both activation and revocation
    # delete. A replacement invitation has its own id and its own key.
    def invitation_revocation_key
      "#{dbkey}:revoked"
    end

    # Revoke a pending invitation (by org owner/admin)
    #
    # The delete of the stored invitation decides against an acceptance at the
    # same moment: #activate! writes only while that record is there, and
    # deletes it in the same step. Whoever deletes it has the invitation.
    #
    # @return [Boolean] false when the invitation was already gone: accepted,
    #   or revoked by another request
    def revoke!
      raise Onetime::Problem, 'Can only revoke pending invitations' unless pending?

      org = organization

      # Another request may already have consumed our copy. Record the
      # withdrawal before cleanup so a concurrent rollback either sees it
      # or finishes first and is undone by the cleanup below.
      dbclient.set(invitation_revocation_key, '1', ex: INVITATION_TTL_SECONDS)

      revoked = dbclient.del(dbkey).to_i.positive?

      # What is left of it: the token, the staging set entry and the indexes.
      # After an acceptance these are gone already.
      self.class.token_lookup.remove_field(token) if token
      org&.pending_invitations&.remove(objid)
      destroy!

      revoked
    end

    # Delete a pending invitation whose period has ended.
    #
    # The stored record decides, in the same step as the delete: a resend
    # (#rotate_token!) restarts the period, and an invitation that was resent
    # since this copy was loaded stays with its new link.
    #
    # @return [Boolean] false when the stored invitation is not expired, no
    #   longer pending or gone; nothing was deleted
    def delete_expired!(ttl_seconds = INVITATION_TTL_SECONDS)
      cutoff  = Familia.now.to_f - ttl_seconds
      deleted = dbclient.eval(DELETE_EXPIRED_SCRIPT, keys: [dbkey], argv: [cutoff.to_s])
      return false unless deleted.to_i.positive?

      # What is left of it: the token, the staging set entry and the indexes.
      destroy_with_index_cleanup!
      true
    end

    # Destroy the membership with proper index cleanup
    #
    # Member removal must cascade all derived state in a single operation:
    #   1. Delete the membership join (org.members + customer.participations)
    #   2. Cascade derived state (materialized entitlements, role caches)
    #   3. The caller logs an audit event
    #   4. The customer's account/login is never modified
    #
    # DESIGN NOTE: This method exists because Familia's base destroy! only
    # deletes the object's Redis hash. It intentionally doesn't know about
    # application-level indexes (pending_invitations, unique lookups) because:
    #
    #   1. Familia is ORM-layer; indexes are application-layer concerns
    #   2. Different operations need different cleanup (accept vs decline vs revoke)
    #   3. Follows ORM patterns where relationship cleanup is opt-in
    #
    # Always use semantic methods (revoke!, decline!, accept!) for business
    # operations. Use this method for safe deletion in tests/migrations.
    # Only use raw destroy! when you explicitly want no cleanup.
    #
    # Cleans up:
    #   - org.members sorted set (ZREM customer from org's active members)
    #   - customer.participations reverse index (SREM org collection key)
    #   - materialized_entitlements, entitlements_plan, entitlements_grants,
    #     entitlements_revokes (Redis SETs from MembershipMaterializedEntitlements)
    #   - token_lookup
    #   - pending_invitations staging set (prevents stale quota counts)
    #   - the customer's default_org_id when it names the org (#4860; the
    #     outcome is kept in #default_org_cleanup)
    #
    def destroy_with_index_cleanup!
      org  = organization
      cust = customer

      # Clear materialized entitlement sub-keys (Redis SETs) before the
      # through model is destroyed — destroy! only deletes the hash key.
      materialized_entitlements.clear
      entitlements_plan.clear
      entitlements_grants.clear
      entitlements_revokes.clear

      # Remove OTS application-level indexes
      self.class.token_lookup.remove_field(token) if token
      organization&.pending_invitations&.remove(objid) if pending?

      # Delegate the three-structure invariant to Familia's remove_members_instance:
      #   1. ZREM customer from org.members sorted set
      #   2. SREM org collection key from customer.participations reverse index
      #   3. Destroy the through model (this object's Redis hash)
      if org && cust
        result               = org.remove_members_instance(cust)
        @default_org_cleanup = org.last_default_org_cleanup
        result
      else
        destroy!
      end
    end

    # Organization#clear_default_org_pointer's outcome from the last
    # destroy_with_index_cleanup! on this object; nil when it has not run or
    # took the destroy!-only path. A caller that repeats the clear on its own
    # copy of the customer passes this as `prior:`.
    attr_reader :default_org_cleanup

    # Replace the token of a pending invitation and restart its period, in
    # one atomic step with the check that it is still pending.
    #
    # An invitation that was revoked, accepted or declined since this copy was
    # loaded stays as it is: a save would write the whole copy back as
    # pending, with a working link. The stored record must say pending and be
    # in the organization's staging set, which revoke! and accept! take it out
    # of. Only the fields of the new link are written. The token index entry
    # of the old link goes, and the new one is added, in the same step.
    #
    # @param resend [Boolean] count this as a resend (resend_count)
    # @return [Boolean] false when the invitation is no longer pending;
    #   nothing was written, and this copy is unchanged
    def rotate_token!(resend: false)
      staged = organization&.pending_invitations
      return false unless staged

      lookup    = self.class.token_lookup
      new_token = SecureRandom.urlsafe_base64(32)
      sent_at   = Familia.now.to_f
      resends   = dbclient.eval(
        ROTATE_TOKEN_SCRIPT,
        keys: [dbkey, staged.dbkey, lookup.dbkey],
        argv: [
          lookup.serialize_value(objid),
          staged.serialize_value(objid),
          new_token,
          serialize_value(new_token),
          serialize_value(sent_at),
          resend ? '1' : '0',
        ],
      )
      return false if resends.nil?

      self.token        = new_token
      self.invited_at   = sent_at
      self.resend_count = resends.to_i
      clear_dirty!(:token, :invited_at, :resend_count)
      true
    end

    # Records the consent for an organization that approves members first.
    #
    # NOTE: the approval endpoint and an `awaiting_approval` staging set ship
    # in a follow-up. While requires_admin_approval? stays hardcoded false,
    # this is unreachable in production.
    def await_approval(customer)
      # Consume the one-shot token so the invite URL stops resolving.
      old_token = token
      self.class.token_lookup.remove_field(old_token) if old_token

      self.status         = 'accepted'
      self.customer_objid = customer.objid
      self.token          = nil
      save
    rescue Familia::Problem, Redis::BaseError, Onetime::Problem
      # Restore token so the invitation remains discoverable.
      self.class.token_lookup[old_token] = objid if old_token
      raise
    end
    private :await_approval

    # The atomic step of #activate!.
    #
    # Watches the stored invitation: #revoke! deletes it and #decline! writes
    # it, so either one before the commit discards the whole step, and the
    # check runs again.
    #
    # @return [OrganizationMembership, nil] the active membership; nil when
    #   another request made the customer a member with this invitation
    # @raise [InvitationNotPending]
    def store_activated(org, customer, provisioning_source)
      objid_active = self.class.composite_objid(org.objid, customer.objid)
      activated    = self.class.load(objid_active) || self.class.new(objid: objid_active)
      now          = Familia.now.to_f

      {
        organization_objid: org.objid,
        customer_objid: customer.objid,
        role: role,
        status: 'active',
        invited_email: invited_email,
        invited_by: invited_by,
        joined_at: now,
        updated_at: now,
        domain_scope_id: domain_scope_id,
        provisioning_source: provisioning_source,
        token: nil, # The invitation's token opens nothing from here on
      }.each { |name, value| activated.public_send(:"#{name}=", value) }

      score        = customer.calculate_participation_score(org.class, :members)
      stored_token = nil
      check        = -> do
        stored = self.class.load(objid)
        raise InvitationNotPending, 'Invitation is no longer pending' unless stored&.pending?

        # What a resend may have changed since this copy was loaded.
        stored_token           = stored.token
        activated.invited_at   = stored.invited_at
        activated.resend_count = stored.resend_count
      end

      Onetime.with_pinned_dbclient do
        activated.atomic_write(watch_keys: [dbkey], pre_check: check) do
          org.members.add(customer, score)
          customer.track_participation_in(org.members.dbkey)
          org.pending_invitations.remove(objid)
          self.class.token_lookup.remove_field(stored_token) if stored_token
          delete!
        end
      end || raise(Familia::Problem, 'The membership was not written')

      drop_index_entries
      activated
    rescue InvitationNotPending
      raise unless org.member?(customer)

      OT.info "[activate!] Customer #{customer.custid} already active in org #{organization_objid} — skipping"
      nil
    ensure
      Onetime::MembershipSnapshot.forget(customer)
    end
    private :store_activated

    # Familia's index entries of the invitation that #store_activated deleted.
    # They lead to no record. The membership is stored by now, so a failure
    # here is not one of the acceptance.
    def drop_index_entries
      destroy!
    rescue Redis::BaseError => ex
      OT.le '[activate!] index entries of an accepted invitation were left behind',
        exception: ex,
        membership_objid: objid
    end
    private :drop_index_entries

    class << self
      # Create a new invitation for an organization
      #
      # Uses Familia's staged relationships to create a UUID-keyed through model
      # in the pending_invitations staging set. The model is NOT in the active
      # members set until accept! is called (which triggers activate_members_instance).
      #
      # @param organization [Organization] the organization inviting
      # @param email [String] the email address to invite
      # @param role [String] the role to assign ('member', 'admin')
      # @param inviter [Customer] the customer creating the invite
      # @return [OrganizationMembership] the created invitation (UUID-keyed staged model)
      # @raise [Onetime::Problem] if invitation already exists for this email
      def create_invitation!(organization:, email:, inviter:, role: 'member')
        email = OT::Utils.normalize_email(email)

        # Check for existing pending invitation
        existing = find_pending_by_email(organization, email)
        raise Onetime::Problem, 'Invitation already pending for this email' if existing

        # Generate token before staging so it's included in index population
        token = SecureRandom.urlsafe_base64(32)

        # Use Familia staged relationship: creates UUID-keyed through model
        # and adds its objid to the org's pending_invitations staging sorted set.
        # The stage method sets organization_objid automatically via target FK.
        organization.stage_members_instance(
          through_attrs: {
            invited_email: email,
            role: role,
            status: 'pending',
            invited_by: inviter.objid,
            invited_at: Familia.now.to_f,
            joined_at: nil,
            resend_count: 0,
            token: token,
          },
        )
      end

      # Find an invitation by its secure token
      #
      # The index only says where to look. The invitation has to carry the
      # token itself, so an entry left behind by a replaced or cleared token
      # opens nothing.
      #
      # @param token [String] the invitation token
      # @return [OrganizationMembership, nil] the invitation or nil if not found
      def find_by_token(token)
        return nil if token.nil? || token.empty?

        objid = token_lookup[token]
        return nil unless objid

        invitation = load(objid)
        return nil unless invitation
        return nil unless Rack::Utils.secure_compare(invitation.token.to_s, token)

        invitation
      end

      # Find a pending invitation by organization and email.
      #
      # Scans the org's pending_invitations staged set (with ghost cleanup)
      # instead of maintaining a separate class-level index. The set is
      # org-scoped and small (low tens), so the O(n) scan is acceptable.
      #
      # @param org [Organization] the organization to search
      # @param email [String] the invited email address
      # @return [OrganizationMembership, nil] the pending invitation or nil
      def find_pending_by_email(org, email)
        return nil if org.nil? || email.nil?

        normalized = OT::Utils.normalize_email(email)
        org.list_pending_invitations.find do |m|
          m.pending? && OT::Utils.normalize_email(m.invited_email) == normalized
        end
      end

      # Find a membership by organization and customer.
      #
      # Derives the composite objid directly — no secondary index needed.
      # The active membership's objid matches Familia's build_key output:
      #   "organization:{org_objid}:customer:{cust_objid}:org_membership"
      #
      # @param org_objid [String] the organization's objid
      # @param customer_objid [String] the customer's objid
      # @return [OrganizationMembership, nil] the membership or nil if not found
      def find_by_org_customer(org_objid, customer_objid)
        return nil if org_objid.nil? || customer_objid.nil?

        objid = composite_objid(org_objid, customer_objid)
        load(objid)
      end

      # Find all memberships scoped to a specific custom domain.
      #
      # Used for cascade cleanup when a domain is deleted — all memberships
      # whose access was granted by that domain's IdP should be removed.
      #
      # Scans the organization's active members and filters by domain_scope_id.
      # This is O(n) over the org's member count, which is acceptable because:
      # - Domain deletion is rare (admin action)
      # - Per-org member counts are small (tens to low hundreds)
      # - Avoids maintaining an additional global index
      #
      # @param domain_objid [String] the custom domain's objid
      # @param organization [Organization, nil] optional — if not provided,
      #   loads the domain to find its primary organization
      # @return [Array<OrganizationMembership>] memberships scoped to this domain
      def find_all_by_domain_scope(domain_objid, organization: nil)
        return [] if domain_objid.nil? || domain_objid.to_s.empty?

        org = organization
        unless org
          domain = Onetime::CustomDomain.find_by_identifier(domain_objid)
          org    = domain&.primary_organization
        end
        return [] unless org

        active_for_org(org).select { |m| m.domain_scope_id == domain_objid }
      end

      # Ensure a customer has an active membership in an organization.
      #
      # Convergence point for all "add a known customer" paths (SSO, CLI,
      # join request approval). Checks for a pending invitation first --
      # if one exists, activates it (staged -> active). Otherwise creates
      # a new membership directly.
      #
      # Familia provides four primitives: stage, activate, unstage, add.
      # This method composes activate + add with a staged set scan
      # (find_pending_by_email) -- matching a staged model's invited_email
      # against the participant's email is OTS domain knowledge.
      #
      # Race safety: Between the member? check (ZSCORE) and mutation
      # (accept! or add_members_instance), another process may complete
      # the same work. Both code paths handle this:
      # - accept! may raise if the invitation was revoked or declined in the
      #   meantime; the customer is then added as if it had not been there.
      # - add_members_instance is idempotent (Familia find_or_create).
      # - revoke! returns false if another process activated or revoked the
      #   invitation between our check and revoke; we fall through.
      #
      # @param organization [Organization]
      # @param customer [Customer]
      # @param role [String] 'member' or 'admin' (only used for direct add;
      #   when activating a pending invitation, the invitation's role is used)
      # @param domain_scope_id [String, nil] Set once at first join. Re-login
      #   returns existing membership unchanged — scope is immutable short of
      #   explicit admin upgrade to org-scope.
      # @param provisioning_source [String, nil] Lifecycle attribution recorded
      #   on the resulting membership (e.g. 'sso' for JoinDomainOrganization).
      #   Applied to both the activate-pending path and direct-add path so the
      #   caller's intent is preserved regardless of prior invitation state.
      # @param use_invitation [Boolean] false when nobody has shown that the
      #   customer's address is theirs. An invitation is for whoever reads that
      #   mailbox, so it is then neither activated nor cleaned up, and the
      #   customer is added with the given role and scope.
      # @return [OrganizationMembership] the active membership (composite-keyed)
      def ensure_membership(organization, customer, role: 'member', domain_scope_id: nil, provisioning_source: nil,
                            use_invitation: true)
        return find_by_org_customer(organization.objid, customer.objid) if organization.member?(customer)

        pending = find_pending_by_email(organization, customer.email) if use_invitation

        handled = false
        if pending&.pending? && !pending.expired?
          begin
            pending.accept!(customer, provisioning_source: provisioning_source)
            handled = true
          rescue InvitationNotPending
            # Withdrawn or declined since it was loaded, so there is no
            # invitation to use or to clean up.
            pending = nil
          rescue Onetime::Problem, Familia::Problem
            # The customer may be a member now — fall through to the final
            # lookup below.
            handled = true
          end
        end

        unless handled
          # Clean up expired/declined pending invitation before direct add
          # to prevent stale entries from counting against quotas.
          if pending&.pending?
            begin
              pending.revoke!
            rescue Onetime::Problem
              # No longer pending. No cleanup needed.
              nil
            end
          end

          membership = organization.add_members_instance(
            customer,
            through_attrs: {
              role: role,
              status: 'active',
              joined_at: Familia.now.to_f,
              domain_scope_id: domain_scope_id,
              provisioning_source: provisioning_source,
            },
          )

          # Materialize entitlements for the new direct-add membership (ADR-012 Stage 3).
          # The accept! path materializes in activate!; this handles SSO first-auth
          # and other direct-add scenarios.
          begin
            membership.materialize_for_role! if membership
          rescue StandardError => ex
            OT.le '[ensure_membership] entitlement materialization failed, fallback applies',
              exception: ex,
              membership_objid: membership&.objid
          end
        end

        # Final convergence lookup: regardless of which path succeeded
        # (this process or a concurrent one), the membership now exists.
        find_by_org_customer(organization.objid, customer.objid)
      end

      # Find pending invitations for an organization
      #
      # Uses the organization's pending_invitations sorted set for O(n) lookup
      # where n is only the number of pending invitations for this org,
      # not all OrganizationMembership instances globally.
      #
      # @param org [Organization] the organization to query
      # @return [Array<OrganizationMembership>] pending invitations
      def pending_for_org(org)
        org.list_pending_invitations.select(&:pending?)
      end

      # Find active memberships for an organization.
      #
      # Derives composite objids directly from org.members, then bulk loads
      # via load_multi (single pipelined HGETALL).
      #
      # @param org [Organization] the organization to query
      # @return [Array<OrganizationMembership>] active memberships
      def active_for_org(org)
        customer_objids = org.members.to_a
        return [] if customer_objids.empty?

        membership_objids = customer_objids.map { |cust_objid| composite_objid(org.objid, cust_objid) }
        load_multi(membership_objids).compact.select(&:active?)
      end

      # Derive the deterministic objid for an active membership.
      # Mirrors Familia::ThroughModelOperations.build_key:
      #   "{target_prefix}:{target_objid}:{participant_prefix}:{participant_objid}:{through_prefix}"
      def composite_objid(org_objid, customer_objid)
        "organization:#{org_objid}:customer:#{customer_objid}:org_membership"
      end
    end
  end
end
