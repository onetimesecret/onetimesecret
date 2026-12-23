# try/unit/models/organization_membership/index_lifecycle_try.rb
#
# frozen_string_literal: true

#
# Tests OTS-specific index transitions during the staged relationship lifecycle.
#
# The invitation flow moves through three phases (staged -> active or revoked),
# and each phase has different index expectations:
#
#   STAGED (pending invitation):
#     - token_lookup: populated (enables find_by_token for accept links)
#     - find_pending_by_email: discoverable via staged set scan
#
#   ACTIVE (accepted invitation):
#     - token_lookup: removed (token cleared for security)
#     - find_pending_by_email: no longer discoverable (status is active)
#     - find_by_org_customer: discoverable via direct composite key load
#
#   REVOKED (via unstage):
#     - token_lookup: removed
#     - find_pending_by_email: no longer discoverable (model destroyed)
#     - model destroyed
#
# This complements accept_participation_try.rb which
# tests the three-structure invariant (members set, reverse index, staging set).
# Here we verify the OTS application-level indexes are correctly managed.

require_relative '../../../support/test_helpers'

OT.boot! :test

@owner = Onetime::Customer.create!(email: generate_unique_test_email("idx_lifecycle_owner"))
@org = Onetime::Organization.create!("Index Lifecycle Test Org", @owner, generate_unique_test_email("idx_lifecycle_contact"))

# ============================================================================
# Phase 1: Staged (pending invitation) index state
# ============================================================================

## Create invitation via staged relationship
@invitee_email = generate_unique_test_email("idx_lifecycle_invitee")
@invitation = Onetime::OrganizationMembership.create_invitation!(
  organization: @org,
  email: @invitee_email,
  role: 'member',
  inviter: @owner
)
@invitation.pending?
#=> true

## Staged: token_lookup is populated (find_by_token works)
@staged_token = @invitation.token
Onetime::OrganizationMembership.find_by_token(@staged_token).nil?
#=> false

## Staged: find_by_token returns the correct invitation
Onetime::OrganizationMembership.find_by_token(@staged_token).objid == @invitation.objid
#=> true

## Staged: find_pending_by_email discovers the invitation
Onetime::OrganizationMembership.find_pending_by_email(@org, @invitee_email).nil?
#=> false

# ============================================================================
# Phase 2: Active (accepted invitation) index state
# ============================================================================

## Create invitee customer and accept the invitation
@invitee = Onetime::Customer.create!(email: @invitee_email)
@invitation.accept!(@invitee)
@invitation.active?
#=> true

## Active: token_lookup is removed (token cleared for security)
Onetime::OrganizationMembership.find_by_token(@staged_token)
#=> nil

## Active: find_pending_by_email no longer discovers the membership (not pending)
Onetime::OrganizationMembership.find_pending_by_email(@org, @invitee_email)
#=> nil

## Active: find_by_org_customer works (direct composite key load)
@active_via_customer = Onetime::OrganizationMembership.find_by_org_customer(@org.objid, @invitee.objid)
@active_via_customer.nil?
#=> false

## Active: find_by_org_customer returns an active membership
@active_via_customer.active?
#=> true

## Active: the in-memory invitation objid was updated to the composite key
@invitation.objid == @active_via_customer.objid
#=> true

# ============================================================================
# Phase 3: Revoked invitation index state
# ============================================================================

## Create a second invitation to test revoke index cleanup
@revoke_email = generate_unique_test_email("idx_lifecycle_revoke")
@revoke_invitation = Onetime::OrganizationMembership.create_invitation!(
  organization: @org,
  email: @revoke_email,
  role: 'member',
  inviter: @owner
)
@revoke_token = @revoke_invitation.token
@revoke_invitation.pending?
#=> true

## Pre-revoke: token_lookup is populated
Onetime::OrganizationMembership.find_by_token(@revoke_token).nil?
#=> false

## Pre-revoke: find_pending_by_email discovers the invitation
Onetime::OrganizationMembership.find_pending_by_email(@org, @revoke_email).nil?
#=> false

## Revoke the invitation (unstage)
@revoke_invitation.revoke!
#=> true

## Post-revoke: token_lookup is removed
Onetime::OrganizationMembership.find_by_token(@revoke_token)
#=> nil

## Post-revoke: find_pending_by_email no longer discovers the invitation
Onetime::OrganizationMembership.find_pending_by_email(@org, @revoke_email)
#=> nil

## Post-revoke: model is destroyed
Onetime::OrganizationMembership.load(@revoke_invitation.objid)
#=> nil

## Post-revoke: can re-invite the same email (staged set cleared)
@reinvite = Onetime::OrganizationMembership.create_invitation!(
  organization: @org,
  email: @revoke_email,
  role: 'admin',
  inviter: @owner
)
@reinvite.pending?
#=> true

# ============================================================================
# Phase 4: Token rotation (resend, and migrations rotate-pending-invitations)
# ============================================================================

## Rotation moves the index entry and writes only the fields of the new link
# This copy has an unsaved role, and another field was changed on another copy
# after this one was loaded: a save of this copy would write both.
@old_link = @reinvite.token
@stale    = Onetime::OrganizationMembership.load(@reinvite.objid)
@stale.role = 'member'
other = Onetime::OrganizationMembership.load(@reinvite.objid)
other.invited_by = 'someone-else'
other.save
rotated = @stale.rotate_token!
@stored = Onetime::OrganizationMembership.load(@reinvite.objid)
[
  rotated,
  @stored.token == @stale.token,
  @stored.token == @old_link,
  Onetime::OrganizationMembership.find_by_token(@old_link),
  Onetime::OrganizationMembership.find_by_token(@stored.token)&.objid == @reinvite.objid,
  (@stored.invited_at - @stale.invited_at).abs < 0.001 && @stored.invited_at > @reinvite.invited_at,
  @stored.invited_by,
  @stored.role,
  @stored.resend_count,
]
#=> [true, true, false, nil, true, true, 'someone-else', 'admin', 0]

## Rotation counts a resend from the stored count
@stale.resend_count = 40
[@stale.rotate_token!(resend: true), @stale.resend_count, Onetime::OrganizationMembership.load(@reinvite.objid).resend_count]
#=> [true, 1, 1]

## Rotation restores a missing index entry
Onetime::OrganizationMembership.token_lookup.remove_field(@stale.token)
[@stale.rotate_token!, Onetime::OrganizationMembership.find_by_token(@stale.token)&.objid == @reinvite.objid]
#=> [true, true]

## Rotation removes an old index entry that is stored as JSON
# Familia before 2.10 wrote index entries that way, and still reads them.
@lookup   = Onetime::OrganizationMembership.token_lookup
@redis    = @lookup.dbclient
@old_link = @stale.token
@redis.hset(@lookup.dbkey, @old_link, @reinvite.objid.to_json)
before = Onetime::OrganizationMembership.find_by_token(@old_link)&.objid == @reinvite.objid
[
  before,
  @stale.rotate_token!,
  @redis.hexists(@lookup.dbkey, @old_link),
  Onetime::OrganizationMembership.find_by_token(@old_link),
  @redis.hget(@lookup.dbkey, @stale.token) == @reinvite.objid,
]
#=> [true, true, false, nil, true]

## Rotation reads fields that are not stored as JSON the way Familia does
# A plain string is the value itself. The staging set entry is a plain
# identifier here as well.
@old_link = @stale.token
@redis.hset(@reinvite.dbkey, 'status', 'pending', 'token', @old_link)
@redis.zrem(@org.pending_invitations.dbkey, @reinvite.objid.to_json)
@redis.zadd(@org.pending_invitations.dbkey, Familia.now.to_f, @reinvite.objid)
[
  @stale.rotate_token!,
  @redis.hexists(@lookup.dbkey, @old_link),
  Onetime::OrganizationMembership.find_by_token(@stale.token)&.objid == @reinvite.objid,
]
#=> [true, false, true]

## Rotation leaves an index entry alone that belongs to another invitation
@old_link = @stale.token
@redis.hset(@lookup.dbkey, @old_link, 'another-invitation')
[@stale.rotate_token!, @redis.hget(@lookup.dbkey, @old_link)]
#=> [true, 'another-invitation']

## A leftover index entry does not open an invitation that has another token
@redis.hset(@lookup.dbkey, @old_link, @reinvite.objid)
[
  Onetime::OrganizationMembership.find_by_token(@old_link),
  Onetime::OrganizationMembership.find_by_token(@stale.token)&.objid == @reinvite.objid,
]
#=> [nil, true]

## Nor one that has no token any more
@redis.hset(@reinvite.dbkey, 'token', 'null')
opened = Onetime::OrganizationMembership.find_by_token(@old_link)
@redis.hset(@reinvite.dbkey, 'token', @stale.token.to_json)
@redis.hdel(@lookup.dbkey, @old_link)
opened
#=> nil

## Rotation writes nothing for a declined invitation that is still in the staging set
# decline! saves the record before it takes it out of the set.
@redis.hset(@reinvite.dbkey, 'status', '"declined"')
@old_link = @stale.token
before    = @redis.hgetall(@reinvite.dbkey)
refused   = [
  @stale.rotate_token!,
  @stale.token == @old_link,
  @redis.hgetall(@reinvite.dbkey) == before,
  @redis.hexists(@lookup.dbkey, @old_link),
]
@redis.hset(@reinvite.dbkey, 'status', '"pending"')
refused
#=> [false, true, true, true]

## Rotation writes nothing for an invitation that was taken out of the staging set
# revoke! removes it from the set before it deletes the record.
@redis.del(@org.pending_invitations.dbkey)
before = Onetime::OrganizationMembership.load(@reinvite.objid)
[
  @stale.rotate_token!,
  @stale.token == before.token,
  Onetime::OrganizationMembership.load(@reinvite.objid).token == before.token,
]
#=> [false, true, true]

@reinvite.destroy!
