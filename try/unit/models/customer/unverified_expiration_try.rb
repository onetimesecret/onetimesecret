# try/unit/models/customer/unverified_expiration_try.rb
#
# frozen_string_literal: true

# Customer::Features::UnverifiedExpiration: a new customer that never
# verifies its address expires instead of living forever, and verifying
# removes the expiry. Runs against the REAL test datastore.
#
# We test:
# 1. The TTL comes from site.authentication.unverified_signups.account_ttl,
#    seven days when missing or invalid, and 0 turns expiry off
# 2. expire_unless_verified! sets the TTL on an unverified record and on
#    the related keys that inherit it
# 3. It leaves a verified record, and a disabled TTL, alone
# 4. clear_unverified_expiration! removes the TTL from the record and the
#    inheriting keys, and keeps the 24-hour TTL of reset_secret
# 5. SetCustomerVerification removes the TTL when it verifies the record
#
# RUN (always via the lane runner — see AGENTS.md):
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

## a missing setting is seven days
set_unverified_account_ttl(nil)
Onetime::Customer.unverified_account_ttl
#=> 604800

## the configured TTL replaces the default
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

## a new customer has no TTL before the signup path sets one
@pending.ttl
#=> -1

## with expiry off, expire_unless_verified! leaves the record alone
set_unverified_account_ttl(0)
[@pending.expire_unless_verified!, @pending.ttl]
#=> [false, -1]

## an unverified customer gets the configured TTL
set_unverified_account_ttl(@day)
@pending.expire_unless_verified!
@pending.ttl.between?(@day - 5, @day)
#=> true

## related keys that inherit the parent TTL get it too
@redis.ttl(@pending.secrets.dbkey).between?(@day - 5, @day)
#=> true

## reset_secret keeps its own 24-hour TTL
@redis.ttl(@pending.reset_secret.dbkey).between?(@day - 5, @day)
#=> true

## a verified customer is left alone
[@verified.expire_unless_verified!, @verified.ttl]
#=> [false, -1]

## clear_unverified_expiration! removes the TTL from the record
@pending.clear_unverified_expiration!
@pending.ttl
#=> -1

## and from the related keys that inherited it
@redis.ttl(@pending.secrets.dbkey)
#=> -1

## but reset_secret keeps its 24-hour TTL
@redis.ttl(@pending.reset_secret.dbkey).positive?
#=> true

## clearing a record that has no TTL is harmless
@pending.clear_unverified_expiration!
#=> false

## SetCustomerVerification removes the TTL when it verifies the record
# 'sso' is not mailbox proof, so no federation claim runs after the write.
set_unverified_account_ttl(@day)
@via_op.expire_unless_verified!
before = @via_op.ttl.positive?
result = Auth::Operations::SetCustomerVerification.new(
  customer: @via_op, verified: true, verified_by: 'sso',
).call
[before, result, Onetime::Customer.load(@via_op.objid).ttl]
#=> [true, :success, -1]

OT.send(:conf=, @saved_conf)
[@pending, @verified, @via_op].each { |c| c.delete! rescue nil }
