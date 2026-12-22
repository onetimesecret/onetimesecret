# try/unit/auth/operations/expire_unverified_try.rb
#
# frozen_string_literal: true

# Auth::Operations::Customers::ExpireUnverified: the accounts that were never
# verified are removed whole once their deadline has passed. Runs against the
# REAL test datastore, in simple auth mode.
#
# We test:
# 1. A dry run lists what is due and writes nothing
# 2. A live run removes a due, unverified account through the purge: the
#    customer record, its email index entry, its default workspace and the
#    workspace's contact email entry go together
# 3. Its events go to the security trail, never the operator trail
# 4. A verified record is kept and its deadline dropped
# 5. An entry with no record is dropped
# 6. A record that is not due yet is left alone
# 7. A record whose purge is refused is kept; the next attempt waits and its
#    deadline stays where it was (review finding G05-C1)
# 8. A 0.27.0 key TTL is replaced with a deadline, and a later run reads
#    only the records saved since the run before
# 9. The limit caps the entries settled in one run
# 10. A live run refuses while simple auth mode was resolved by default
#
# Every fixture's deadline is set in the past and the runs use the real
# clock, so a deadline another file set (days ahead) is never due here.
#
# RUN (always via the lane runner, see AGENTS.md):
#   tests/lanes/run unit --only try/unit/auth/operations/expire_unverified_try.rb

require_relative '../../../support/test_helpers'

OT.boot! :test

require 'securerandom'
require 'auth/operations/customers/expire_unverified'
require 'onetime/models/colonel_audit_event'

EXPIRE = Auth::Operations::Customers::ExpireUnverified
AUDIT  = Onetime::ColonelAuditEvent

@run = SecureRandom.hex(6)
@now = Familia.now.to_i

def unverified(tag)
  Onetime::Customer.create!(email: "expiry-#{tag}-#{@run}@example.com")
end

def overdue!(customer, seconds_ago = 60)
  Onetime::Customer.schedule_unverified_expiration(customer.objid, @now - seconds_ago)
end

def default_workspace(customer)
  Onetime::Organization.create!("Workspace #{SecureRandom.hex(3)}", customer, customer.email, is_default: true)
end

def statuses(result)
  result.results.to_h { |entry| [entry[:objid], entry[:status]] }
end

# 1-3: due, unverified, with the default workspace a sign-up creates.
@due       = unverified('due')
@due_email = @due.email
@due_org   = default_workspace(@due)
overdue!(@due, 300)

# 4: verified by a path that left the deadline behind.
@verified             = unverified('verified')
@verified.verified    = true
@verified.verified_by = 'email'
@verified.save
overdue!(@verified, 200)

# 5: a deadline whose record is gone.
@gone_objid = SecureRandom.uuid_v7
Onetime::Customer.schedule_unverified_expiration(@gone_objid, @now - 100)

# 6: not due for another day.
@later = unverified('later')
@later.expire_unless_verified!(86_400, now: @now)

# 7: owns an organization with another member, which the purge refuses.
@blocked     = unverified('blocked')
@teammate    = unverified('teammate')
@shared_org  = Onetime::Organization.create!("Shared #{SecureRandom.hex(3)}", @blocked, @blocked.email)
Onetime::OrganizationMembership.ensure_membership(@shared_org, @teammate, role: 'member', provisioning_source: 'invited')
overdue!(@blocked, 50)

# 8: a record 0.27.0 gave a key TTL, on an install where no scan for them
# has completed yet.
@legacy = unverified('legacy')
@legacy.update_expiration(expiration: 3600)
Onetime::Customer.dbclient.del(Onetime::Customer.unverified_adoption_scan.dbkey)

@operator_events = AUDIT.events.size
@security_events = AUDIT.security_events.size

## a dry run lists every due entry, earliest first
@dry = EXPIRE.new(dry_run: true).call
mine = [@due.objid, @verified.objid, @gone_objid, @blocked.objid]
@dry.results.map { |entry| entry[:objid] }.select { |objid| mine.include?(objid) }
#=> [@due.objid, @verified.objid, @gone_objid, @blocked.objid]

## it reports what a live run would do with each
statuses(@dry).slice(@due.objid, @verified.objid, @gone_objid, @blocked.objid).values
#=> [:due, :verified, :gone, :due]

## and writes nothing: records, deadlines and the 0.27.0 key TTL are as they were
[@dry.adopted, Onetime::Customer.exists?(@due.objid), @verified.unverified_expiration_at.nil?, @legacy.ttl.positive?]
#=> [0, true, false, true]

## nor does it count as a completed scan for 0.27.0 key TTLs
Onetime::Customer.unverified_adoption_scanned_at
#=> nil

## a live run settles the due entries
@live = EXPIRE.new(dry_run: false).call
statuses(@live).slice(@due.objid, @verified.objid, @gone_objid, @blocked.objid).values
#=> [:expired, :verified, :gone, :deferred]

## the expired account is gone: record, email index entry and deadline
[Onetime::Customer.exists?(@due.objid), Onetime::Customer.email_exists?(@due_email), @due.unverified_expiration_at]
#=> [false, false, nil]

## and so is its default workspace, with the workspace's contact email entry
[Onetime::Organization.load(@due_org.objid), Onetime::Organization.contact_email_index.get(@due_email)]
#=> [nil, nil]

## the address can sign up again at once
again = Onetime::Customer.create!(email: @due_email)
created = again.objid != @due.objid
again.destroy!
created
#=> true

## the removals are recorded on the security trail, not the operator trail
[AUDIT.events.size - @operator_events, AUDIT.security_events.size > @security_events]
#=> [0, true]

## a verified record is kept and its deadline dropped
[Onetime::Customer.exists?(@verified.objid), @verified.unverified_expiration_at]
#=> [true, nil]

## an entry with no record is dropped
Onetime::Customer.dbclient.zscore(Onetime::Customer.unverified_expirations.dbkey, @gone_objid)
#=> nil

## a record that is not due yet is left alone
[statuses(@live).key?(@later.objid), Onetime::Customer.exists?(@later.objid), @later.unverified_expiration_at]
#=> [false, true, @now + 86_400]

## a record whose purge is refused is kept, with its organization
[Onetime::Customer.exists?(@blocked.objid), Onetime::Organization.load(@shared_org.objid).nil?]
#=> [true, false]

## its deadline stays where it was: a retry does not make an expired key work again
@blocked.unverified_expiration_at
#=> @now - 50

## the next attempt waits RETRY_AFTER
(Onetime::Customer.unverified_expiration_retry_at(@blocked.objid) - (Familia.now.to_i + EXPIRE::RETRY_AFTER)).abs <= 60
#=> true

## a run before then leaves it alone, so it does not hold the front of the queue
EXPIRE.new(dry_run: true).call.results.any? { |entry| entry[:objid] == @blocked.objid }
#=> false

## a run after the wait tries again
retried = EXPIRE.new(dry_run: true, now: Familia.now.to_i + EXPIRE::RETRY_AFTER + 120).call
statuses(retried)[@blocked.objid]
#=> :due

## the deferred entry names where the purge stopped
deferred = @live.results.find { |entry| entry[:objid] == @blocked.objid }
[deferred[:stage].nil?, deferred[:blockers].empty?]
#=> [false, false]

## a 0.27.0 key TTL is replaced with a deadline for the same moment
[@live.adopted >= 1, @legacy.ttl, (@legacy.unverified_expiration_at - (@now + 3600)).abs <= 60]
#=> [true, -1, true]

## a later live run looks only at the records saved since the run before
# Looking at a record shows only when the record carries a key TTL, so one
# stands in here for the reading a full scan would repeat every hour. A
# 0.27.0 process is the only writer of a key TTL and its save moves the
# record's score in Customer.instances, so the run before has already dealt
# with everything saved before it began (review finding G04-V1-2).
earlier = unverified('adopt-earlier')
earlier.update_expiration(expiration: 3600)
Onetime::Customer.dbclient.zadd(Onetime::Customer.instances.dbkey, @now - (2 * 86_400), earlier.objid)
since = unverified('adopt-since')
since.update_expiration(expiration: 3600)
later_run = EXPIRE.new(dry_run: false).call
looked = [later_run.adopted, earlier.ttl.positive?, since.ttl]
earlier.destroy!
Onetime::Customer.cancel_unverified_expiration(since.objid)
since.destroy!
looked
#=> [1, true, -1]

## the moment a completed scan began is kept for the next run
(Onetime::Customer.unverified_adoption_scanned_at - Familia.now.to_i).abs <= 60
#=> true

## the limit caps the entries settled in one run
first  = unverified('limit-a')
second = unverified('limit-b')
overdue!(first, 30)
overdue!(second, 20)
capped = EXPIRE.new(dry_run: false, limit: 1).call
[capped.results.size, Onetime::Customer.exists?(first.objid), Onetime::Customer.exists?(second.objid)]
#=> [1, false, true]

## a live run refuses while simple auth mode was resolved by default
# The lane exports AUTHENTICATION_MODE; without it this simple-mode process
# cannot tell its install from a full-mode one.
saved = ENV.delete('AUTHENTICATION_MODE')
begin
  EXPIRE.new(dry_run: false).call
rescue EXPIRE::AuthModeError => ex
  refused = ex.message.include?('AUTHENTICATION_MODE is not set')
ensure
  ENV['AUTHENTICATION_MODE'] = saved
end
[refused, Onetime::Customer.exists?(second.objid)]
#=> [true, true]

## a dry run still lists in that state
saved = ENV.delete('AUTHENTICATION_MODE')
begin
  listed = EXPIRE.new(dry_run: true).call.results.any? { |entry| entry[:objid] == second.objid }
ensure
  ENV['AUTHENTICATION_MODE'] = saved
end
listed
#=> true

EXPIRE.new(dry_run: false).call
[@verified, @later, @blocked, @teammate, @legacy].each do |customer|
  Onetime::Customer.cancel_unverified_expiration(customer.objid)
end
begin
  @shared_org.destroy!
rescue StandardError
  nil
end
[@verified, @later, @blocked, @teammate, @legacy].each do |customer|
  customer.destroy!
rescue StandardError
  nil
end
