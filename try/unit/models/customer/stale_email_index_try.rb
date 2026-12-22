# try/unit/models/customer/stale_email_index_try.rb
#
# frozen_string_literal: true

# Customer.release_stale_email_index: an email_index entry whose customer
# record is gone does not hold the address, so Customer.create! can use it
# again. Runs against the REAL test datastore.
#
# We test:
# 1. An entry whose record exists is never released
# 2. An entry with no record is left alone while its objid is younger than
#    STALE_EMAIL_INDEX_GRACE (a sign-up still being written looks the same)
# 3. Past the grace period the entry is released and create! succeeds
# 4. An entry is left alone when its objid carries no creation time
# 5. The release removes only the entry it read
#
# RUN (always via the lane runner, see AGENTS.md):
#   tests/lanes/run unit --only try/unit/models/customer/stale_email_index_try.rb

require_relative '../../../support/test_helpers'

OT.boot! :test, false

@run   = SecureRandom.hex(6)
@grace = Onetime::Customer::STALE_EMAIL_INDEX_GRACE
@index = Onetime::Customer.email_index

# What an expired key leaves behind: the hash is gone and the class-level
# index entry is not.
def expire_record(customer)
  Onetime::Customer.dbclient.del(customer.dbkey)
end

@live_email  = "stale-index-live-#{@run}@example.com"
@live        = Onetime::Customer.create!(email: @live_email)
@gone_email  = "stale-index-gone-#{@run}@example.com"
@gone        = Onetime::Customer.create!(email: @gone_email)
@gone_objid  = @gone.objid
@past_grace  = Familia.now.to_f + @grace + 1
@other_email = "stale-index-other-#{@run}@example.com"

## the objid of a new customer carries its creation time
(Familia.now.to_f - Onetime::Customer.objid_timestamp(@live.objid)).abs < 5
#=> true

## an identifier that is not a UUIDv7 carries none
[Onetime::Customer.objid_timestamp('a1b2c3'), Onetime::Customer.objid_timestamp(SecureRandom.uuid_v4), Onetime::Customer.objid_timestamp(nil)]
#=> [nil, nil, nil]

## an entry whose record exists is not released, at any age
[Onetime::Customer.release_stale_email_index(@live_email, now: @past_grace), @index[@live_email]]
#=> [false, @live.objid]

## create! still refuses an address a live record uses
begin
  Onetime::Customer.create!(email: @live_email)
rescue Familia::RecordExistsError => ex
  ex.message.include?('Customer exists')
end
#=> true

## an address with no entry has nothing to release
Onetime::Customer.release_stale_email_index("stale-index-none-#{@run}@example.com", now: @past_grace)
#=> false

## inside the grace period an entry with no record is left alone
expire_record(@gone)
[Onetime::Customer.exists?(@gone_objid), Onetime::Customer.release_stale_email_index(@gone_email), @index[@gone_email]]
#=> [false, false, @gone_objid]

## and create! refuses the address, as it does for a sign-up in flight
begin
  Onetime::Customer.create!(email: @gone_email)
rescue Familia::RecordExistsError => ex
  ex.message.include?('Customer exists')
end
#=> true

## past the grace period the entry is released
[Onetime::Customer.release_stale_email_index(@gone_email, now: @past_grace), @index.key?(@gone_email)]
#=> [true, false]

## and create! gives the address a new record
@again = Onetime::Customer.create!(email: @gone_email)
[@again.objid == @gone_objid, @index[@gone_email] == @again.objid]
#=> [false, true]

## an entry whose objid has no readable time is left alone
@index[@other_email] = 'legacy-identifier'
[Onetime::Customer.release_stale_email_index(@other_email, now: @past_grace), @index[@other_email]]
#=> [false, 'legacy-identifier']

## the release removes only the entry it read
# Familia::HashKey#release_field deletes the field only while it still names
# the objid passed in; an entry another sign-up wrote since is kept.
[@index.release_field(@gone_email, @gone_objid), @index[@gone_email] == @again.objid]
#=> [0, true]

@index.remove_field(@other_email)
[@live, @again].each { |c| c.destroy! rescue nil }
Onetime::Customer.instances.remove(@gone_objid)
