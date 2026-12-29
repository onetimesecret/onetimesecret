# try/unit/models/organization_membership/stale_role_write_try.rb
#
# frozen_string_literal: true

#
# A role change and a materialization work on a copy of the membership that
# was loaded earlier. Each case loads the copy, lets another request remove
# the member or change the role, and then writes from the old copy.

require_relative '../../../support/test_helpers'

OT.boot! :test

@model = Onetime::OrganizationMembership
@owner = Onetime::Customer.create!(email: generate_unique_test_email('stale_role_owner'))
@org   = Onetime::Organization.create!('Stale Role Org', @owner, generate_unique_test_email('stale_role_contact'))

# Adds a member and returns two copies of the membership: the one a slow
# request has loaded, and the one another request works with.
def two_copies(role)
  customer = Onetime::Customer.create!(email: generate_unique_test_email('stale_role_member'))
  @model.ensure_membership(@org, customer, role: role)
  Array.new(2) { @model.find_by_org_customer(@org.objid, customer.objid) }
end

def stored(copy) = @model.load(copy.objid)

def attempt
  yield
rescue Onetime::Problem => ex
  ex.class
end

# ============================================================================
# The member was removed
# ============================================================================

## A role change on a removed member is refused
@old, @other = two_copies('member')
@other.destroy_with_index_cleanup!
attempt { @old.change_role!('admin') }
#=> Onetime::RecordNotFound

## The membership is not stored again
stored(@old)
#=> nil

## Nor are its entitlements
[@old.entitlements_plan, @old.materialized_entitlements].map(&:to_a)
#=> [[], []]

## The refused copy keeps its role
@old.role
#=> 'member'

## A materialization of a removed member answers nil and stores nothing
@old, @other = two_copies('admin')
@other.destroy_with_index_cleanup!
[@old.materialize_for_role!, stored(@old), @old.materialized_entitlements.to_a]
#=> [nil, nil, []]

## A plan change that listed the members before the removal does not count a failure
@old, @other = two_copies('admin')
@other.destroy_with_index_cleanup!
@org.send(:materialize_membership_for_role, @old)
#=> true

## and does not store the membership again
stored(@old)
#=> nil

# ============================================================================
# The role was changed
# ============================================================================

## A materialization keeps a role that was changed after the copy was loaded
@old, @other = two_copies('admin')
@other.change_role!('member')
@old.materialize_for_role!
stored(@old).role
#=> 'member'

## and publishes the entitlements of the stored role
stored(@old).materialized_entitlements.to_a.sort == stored(@other).entitlements.sort &&
  !stored(@old).can?('manage_members')
#=> true

## The copy takes over the stored role
@old.role
#=> 'member'

## A role change made for another role than the stored one is refused
@old, @other = two_copies('member')
@other.change_role!('owner')
attempt { @old.change_role!('admin') }
#=> Onetime::OrganizationMembership::RoleChanged

## and the stored role stays
stored(@old).role
#=> 'owner'

# ============================================================================
# Ordinary changes
# ============================================================================

## A role change stores the role, the time and the entitlements
@copy, _ = two_copies('member')
@before  = @copy.updated_at.to_f
@copy.change_role!('admin')
@after   = stored(@copy)
[@after.role, @after.updated_at.to_f > @before, @after.can?('custom_domains') || @after.can?('manage_members') || @org.entitlements.empty?]
#=> ['admin', true, true]

## Fields that another request stored are left alone
@old, @other = two_copies('member')
@other.domain_scope_id = 'domain-1'
@other.save
@old.change_role!('admin')
[stored(@old).domain_scope_id, stored(@old).role]
#=> ['domain-1', 'admin']

## Grants and revokes survive a role change
@copy, _ = two_copies('member')
@copy.grant_entitlement('audit_logs')
@copy.revoke_entitlement('api_access')
@copy.change_role!('admin')
[stored(@copy).can?('audit_logs'), stored(@copy).can?('api_access')]
#=> [true, false]

## A role and a status stored as plain text are read, and stored as JSON
@copy, _ = two_copies('admin')
@copy.dbclient.hset(@copy.dbkey, 'role', 'admin', 'status', 'active')
[@copy.materialize_for_role!, @copy.role, stored(@copy).has_capability?('manage_members')]
#=> [true, 'admin', true]

## An empty role is read as member and can be changed
@copy, _ = two_copies('member')
@copy.dbclient.hset(@copy.dbkey, 'role', '')
@copy = stored(@copy)
[@copy.materialize_for_role!, @copy.change_role!('admin'), stored(@copy).role]
#=> [true, true, 'admin']

@org.destroy!
@owner.destroy!
