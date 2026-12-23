# try/unit/models/customer/unverified_expiration_try.rb
#
# frozen_string_literal: true

# Customer::Features::UnverifiedExpiration: a new customer that never
# verifies its address gets a deadline in Customer.unverified_expirations
# instead of being kept forever, and verifying removes it. Runs against the
# REAL test datastore.
#
# We test:
# 1. The period comes from site.authentication.unverified_signups.account_ttl,
#    seven days when missing or invalid, and 0 turns expiry off
# 2. expire_unless_verified! records a deadline for an unverified record and
#    puts no TTL on its keys
# 3. It leaves a verified record, and a disabled period, alone
# 4. Customer.unverified_expirations_due lists the records past their deadline
# 5. clear_unverified_expiration! removes the deadline
# 5a. A removal that is put off waits for its next attempt and leaves the
#    deadline where it was (review finding G05-C1)
# 6. SetCustomerVerification removes the deadline when it verifies the record
# 7. A key TTL left by 0.27.0 is removed on verification, and
#    adopt_key_expiration! replaces it with a deadline (reset_secret keeps
#    its own 24-hour TTL either way)
# 8. destroy_unless_verified! removes the record and its index entries in one
#    step, and removes nothing once the stored record is verified, also when
#    that happens after it read the flag (review finding G04-V1-4)
#
# RUN (always via the lane runner, see AGENTS.md):
#   tests/lanes/run unit --only try/unit/models/customer/unverified_expiration_try.rb

require_relative '../../../support/test_helpers'
require 'auth/operations/set_customer_verification'

OT.boot! :test, false

@run   = SecureRandom.hex(6)
@redis = Familia.dbclient
@day   = 24 * 60 * 60

# Tryout files share one process and OT.conf is global; snapshot the booted
# config so the teardown can restore it for later files.
@saved_conf = YAML.load(YAML.dump(OT.conf))

def set_unverified_account_ttl(value)
  new_conf = YAML.load(YAML.dump(@saved_conf))
  new_conf['site'] ||= {}
  new_conf['site']['authentication'] ||= {}
  new_conf['site']['authentication']['unverified_signups'] = { 'account_ttl' => value }
  OT.send(:conf=, new_conf)
end

@pending = Onetime::Customer.create!(email: "unverified-ttl-#{@run}@example.com")
@pending.secrets.add('secret-for-ttl-check', Familia.now.to_i)
@pending.reset_secret = 'reset-secret-for-ttl-check'

@verified = Onetime::Customer.create!(email: "verified-ttl-#{@run}@example.com")
@verified.verified    = true
@verified.verified_by = 'email'
@verified.save

@via_op = Onetime::Customer.create!(email: "via-op-ttl-#{@run}@example.com")

# What 0.27.0 did to an unverified record: a key TTL on the hash and on the
# related keys that inherit it.
@legacy = Onetime::Customer.create!(email: "legacy-ttl-#{@run}@example.com")
@legacy.secrets.add('secret-for-ttl-check', Familia.now.to_i)
@legacy.reset_secret = 'reset-secret-for-ttl-check'

@legacy_verified = Onetime::Customer.create!(email: "legacy-verified-ttl-#{@run}@example.com")

@now = Familia.now.to_i

## a missing setting is seven days
set_unverified_account_ttl(nil)
Onetime::Customer.unverified_account_ttl
#=> 604800

## the configured period replaces the default
set_unverified_account_ttl(3600)
Onetime::Customer.unverified_account_ttl
#=> 3600

## 0 turns expiry off
set_unverified_account_ttl(0)
Onetime::Customer.unverified_account_ttl
#=> 0

## a negative or non-numeric value falls back to seven days
set_unverified_account_ttl(-5)
neg = Onetime::Customer.unverified_account_ttl
set_unverified_account_ttl('a week')
[neg, Onetime::Customer.unverified_account_ttl]
#=> [604800, 604800]

## a new customer has no deadline before the signup path sets one
@pending.unverified_expiration_at
#=> nil

## with expiry off, expire_unless_verified! leaves the record alone
set_unverified_account_ttl(0)
[@pending.expire_unless_verified!, @pending.unverified_expiration_at]
#=> [false, nil]

## an unverified customer gets a deadline the configured period ahead
set_unverified_account_ttl(@day)
[@pending.expire_unless_verified!(now: @now), @pending.unverified_expiration_at]
#=> [true, @now + @day]

## the deadline is a registry entry: no key gets a TTL
[@pending.ttl, @redis.ttl(@pending.secrets.dbkey)]
#=> [-1, -1]

## a verified customer is left alone
[@verified.expire_unless_verified!, @verified.unverified_expiration_at]
#=> [false, nil]

## a record is not due before its deadline
Onetime::Customer.unverified_expirations_due(now: @now + @day - 1).include?(@pending.objid)
#=> false

## and is due from its deadline on
Onetime::Customer.unverified_expirations_due(now: @now + @day).include?(@pending.objid)
#=> true

## the due list is capped at the limit
Onetime::Customer.unverified_expirations_due(now: @now + @day, limit: 1).size
#=> 1

## a removal that is put off leaves the deadline where it was
Onetime::Customer.defer_unverified_expiration(@pending.objid, @now + (2 * @day))
[@pending.unverified_expiration_at, Onetime::Customer.unverified_expiration_retry_at(@pending.objid)]
#=> [@now + @day, @now + (2 * @day)]

## the record is past its deadline and not listed for removal while it waits
Onetime::Customer.unverified_expirations_due(now: @now + (2 * @day) - 1).include?(@pending.objid)
#=> false

## it is listed again from the time of the next attempt
Onetime::Customer.unverified_expirations_due(now: @now + (2 * @day)).include?(@pending.objid)
#=> true

## a waiting entry does not use up the limit: the one behind it is listed
# Deadlines at epoch seconds 1 and 2 put these two at the front of the queue.
front  = "front-#{@run}"
behind = "behind-#{@run}"
Onetime::Customer.schedule_unverified_expiration(front, 1)
Onetime::Customer.schedule_unverified_expiration(behind, 2)
Onetime::Customer.defer_unverified_expiration(front, @now + @day)
listed = Onetime::Customer.unverified_expirations_due(now: @now, limit: 1)
[front, behind].each { |objid| Onetime::Customer.cancel_unverified_expiration(objid) }
listed == [behind]
#=> true

## a new deadline starts over, and adopting an existing one (only_if_missing) does not
restart = "restart-#{@run}"
Onetime::Customer.schedule_unverified_expiration(restart, 1)
Onetime::Customer.defer_unverified_expiration(restart, @now + @day)
Onetime::Customer.schedule_unverified_expiration(restart, 5)
replaced = Onetime::Customer.unverified_expiration_retry_at(restart)
Onetime::Customer.defer_unverified_expiration(restart, @now + @day)
Onetime::Customer.schedule_unverified_expiration(restart, 9, only_if_missing: true)
adopted = Onetime::Customer.unverified_expiration_retry_at(restart)
Onetime::Customer.cancel_unverified_expiration(restart)
[replaced, adopted == @now + @day, Onetime::Customer.unverified_expiration_retry_at(restart)]
#=> [nil, true, nil]

## clear_unverified_expiration! removes the deadline
[@pending.clear_unverified_expiration!, @pending.unverified_expiration_at]
#=> [true, nil]

## and the wait for a next attempt with it
Onetime::Customer.unverified_expiration_retry_at(@pending.objid)
#=> nil

## no wait is kept for a record that has no deadline
[Onetime::Customer.defer_unverified_expiration(@pending.objid, @now + @day), Onetime::Customer.unverified_expiration_retry_at(@pending.objid)]
#=> [false, nil]

## clearing a record that has no deadline is harmless
@pending.clear_unverified_expiration!
#=> false

## SetCustomerVerification removes the deadline when it verifies the record
# 'sso' is not mailbox proof, so no federation claim runs after the write.
@via_op.expire_unless_verified!
before = @via_op.unverified_expiration_at.nil?
result = Auth::Operations::SetCustomerVerification.new(
  customer: @via_op, verified: true, verified_by: 'sso',
).call
[before, result, Onetime::Customer.load(@via_op.objid).unverified_expiration_at]
#=> [false, :success, nil]

## and when it un-verifies a record that kept one (review finding G27-V1-1)
@via_op.class.schedule_unverified_expiration(@via_op.objid, @now + @day)
result = Auth::Operations::SetCustomerVerification.new(
  customer: @via_op, verified: false, verified_by: nil,
).call
[result, Onetime::Customer.load(@via_op.objid).account_verified?, @via_op.unverified_expiration_at]
#=> [:success, false, nil]

## but not when the record was never verified
@via_op.expire_unless_verified!
result = Auth::Operations::SetCustomerVerification.new(
  customer: @via_op, verified: false, verified_by: nil,
).call
[result, @via_op.unverified_expiration_at.nil?]
#=> [:no_change, false]

## adopt_key_expiration! replaces a 0.27.0 key TTL with a deadline for the same moment
@legacy.update_expiration(expiration: @day)
before = @legacy.ttl.between?(@day - 5, @day)
adopted = @legacy.adopt_key_expiration!(now: @now)
[before, adopted, @legacy.ttl, @redis.ttl(@legacy.secrets.dbkey), (@legacy.unverified_expiration_at - (@now + @day)).abs <= 5]
#=> [true, true, -1, -1, true]

## but reset_secret keeps its 24-hour TTL
@redis.ttl(@legacy.reset_secret.dbkey).positive?
#=> true

## adopting a record that has no key TTL changes nothing
deadline = @legacy.unverified_expiration_at
[@legacy.adopt_key_expiration!(now: @now + 60), @legacy.unverified_expiration_at == deadline]
#=> [false, true]

## a verified record that still carries a key TTL only loses the TTL
@legacy_verified.update_expiration(expiration: @day)
@legacy_verified.verified    = true
@legacy_verified.verified_by = 'email'
@legacy_verified.save
[@legacy_verified.adopt_key_expiration!(now: @now), @legacy_verified.ttl, @legacy_verified.unverified_expiration_at]
#=> [true, -1, nil]

## an account its owner deleted keeps the key TTL that deletion gave it
# What destroy_requested! left behind (self-service deletion called it up
# to 0.26.11): unverified, role user_deleted_self, and a 365-day key TTL that
# ends the retention period. It is not a sign-up waiting for verification
# (review finding G04-V1-3).
tombstone = Onetime::Customer.create!(email: "deleted-ttl-#{@run}@example.com")
tombstone.destroy_requested!
kept = [
  tombstone.ttl > 300 * @day,
  tombstone.adopt_key_expiration!(now: @now),
  tombstone.ttl > 300 * @day,
  tombstone.unverified_expiration_at,
]
Onetime::Customer.cancel_unverified_expiration(tombstone.objid)
tombstone.destroy!
kept
#=> [true, false, true, nil]

## clear_unverified_expiration! removes a 0.27.0 key TTL as well
@legacy.update_expiration(expiration: @day)
[@legacy.clear_unverified_expiration!, @legacy.ttl, @redis.ttl(@legacy.secrets.dbkey), @legacy.unverified_expiration_at]
#=> [true, -1, -1, nil]

## destroy_unless_verified! removes an unverified record with every index entry it has
removable = Onetime::Customer.create!(email: "removable-#{@run}@example.com")
@scope  = Onetime::Organization.create!("Scope #{@run}", @verified, "scope-#{@run}@example.com")
removable.add_to_organization_email_index(@scope)
indexed = [@scope.email_index.key?(removable.email), Onetime::Customer.email_exists?(removable.email)]
removed = removable.destroy_unless_verified!
[
  indexed,
  removed,
  Onetime::Customer.exists?(removable.objid),
  @scope.email_index.key?(removable.email),
  Onetime::Customer.email_exists?(removable.email),
  Onetime::Customer.find_by_extid(removable.extid),
  Onetime::Customer.extid_lookup.key?(removable.extid),
  Onetime::Customer.objid_lookup.key?(removable.objid),
  Onetime::Customer.instances.member?(removable.objid),
  Onetime::Customer.role_index_for('customer').member?(removable.objid),
  @redis.keys("*#{removable.objid}*"),
]
#=> [[true, true], true, false, false, false, nil, false, false, false, false, []]

## a stored record that is verified is kept, whatever this copy says
stale = Onetime::Customer.load(@pending.objid)
fresh = Onetime::Customer.load(@pending.objid)
fresh.verified    = true
fresh.verified_by = 'email'
fresh.save
[stale.account_verified?, stale.destroy_unless_verified!, Onetime::Customer.load(@pending.objid)&.account_verified?]
#=> [false, false, true]

## a verification that is stored after the flag was read stops the deletion as well
# The first read of the flag answers "not verified"; the verification is
# stored right after it. A fiber with no storage of its own is not on the
# pinned connection, so the write comes from another one.
@race  = Onetime::Customer.create!(email: "destroy-race-#{@run}@example.com")
racing = Onetime::Customer.load(@race.objid)
racing.define_singleton_method(:stored_verified?) do
  super().tap do
    @race_reads = @race_reads.to_i + 1
    next unless @race_reads == 1

    Fiber.new(storage: {}) do
      other = Onetime::Customer.load(objid)
      other.verified    = true
      other.verified_by = 'email'
      other.save
    end.resume
  end
end
[
  racing.destroy_unless_verified!,
  racing.instance_variable_get(:@race_reads),
  Onetime::Customer.load(@race.objid)&.account_verified?,
  Onetime::Customer.find_by_extid(@race.extid)&.objid == @race.objid,
  Onetime::Customer.find_by_email(@race.email)&.objid == @race.objid,
  Onetime::Customer.objid_lookup.key?(@race.objid),
  Onetime::Customer.role_index_for('customer').member?(@race.objid),
]
#=> [false, 2, true, true, true, true, true]

## a change that leaves the record unverified does not stop it
@busy = Onetime::Customer.create!(email: "destroy-busy-#{@run}@example.com")
busy  = Onetime::Customer.load(@busy.objid)
busy.define_singleton_method(:stored_verified?) do
  super().tap do
    @busy_reads = @busy_reads.to_i + 1
    next unless @busy_reads == 1

    Fiber.new(storage: {}) { Onetime::Customer.dbclient.hset(dbkey, 'locale', '"nl"') }.resume
  end
end
[busy.destroy_unless_verified!, busy.instance_variable_get(:@busy_reads), Onetime::Customer.exists?(@busy.objid)]
#=> [true, 2, false]

@scope.destroy! rescue nil
OT.send(:conf=, @saved_conf)
[@pending, @verified, @via_op, @legacy, @legacy_verified, @race].each do |c|
  Onetime::Customer.cancel_unverified_expiration(c.objid)
  # destroy!, not delete!: delete! leaves the customer in the instances index,
  # and a later file in the same run that lists customers then counts five
  # entries it cannot load (try/unit/auth/operations/customers_ops_try.rb).
  c.destroy! rescue nil
end
