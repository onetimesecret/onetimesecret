# try/integration/billing/subscription_federation_try.rb
#
# frozen_string_literal: true

# Integration tests for subscription federation flow (#2471).
#
# Tests the complete flow:
# 1. Create org with contact_email
# 2. Compute and store email_hash
# 3. Simulate subscription creation (sets Stripe metadata)
# 4. Simulate webhook with email_hash in metadata
# 5. Verify federation matching works correctly
#
# Run: tests/lanes/run billing-integration --only try/integration/billing/subscription_federation_try.rb

require_relative '../../support/test_helpers'

# Stub the HMAC secret for testing
ENV['FEDERATION_SECRET'] ||= 'test-hmac-secret-for-email-hash-32chars'

require 'onetime/utils/email_hash'

# Use one verified account for the two regional workspaces in this single DB.
@owner_email = generate_unique_test_email('owner')
@owner_customer = Onetime::Customer.create!(email: @owner_email, verified: true, verified_by: 'email')
@owner_org = Onetime::Organization.create!('Owner Workspace', @owner_customer, "owner-contact-#{SecureRandom.hex(4)}@example.com")
@owner_org.compute_email_hash!
@owner_org.save

@federated_org = Onetime::Organization.create!('Federated Workspace', @owner_customer, "fed-contact-#{SecureRandom.hex(4)}@example.com")
@federated_org.compute_email_hash!
@federated_org.save

## Owner org has email_hash set
@owner_org.email_hash.nil?
#=> false

## Both orgs have same email_hash (simulating cross-region scenario)
@federated_org.email_hash == @owner_org.email_hash
#=> true

## Owner org gets stripe_customer_id when subscribing
@owner_cus_id = "cus_int_owner_#{SecureRandom.hex(4)}"
@owner_org.stripe_customer_id = @owner_cus_id
@owner_org.stripe_subscription_id = "sub_int_#{SecureRandom.hex(4)}"
@owner_org.subscription_status = 'active'
@owner_org.save
@owner_org.subscription_owner?
#=> true

## Federated org has no stripe_customer_id
@federated_org.stripe_customer_id.nil? || @federated_org.stripe_customer_id.empty?
#=> true

## Find owner by stripe_customer_id
found_owner = Onetime::Organization.find_by_stripe_customer_id(@owner_cus_id)
found_owner&.objid == @owner_org.objid
#=> true

## Find the federated workspace by verified account identity
Onetime::Organization.find_federated_by_email_hash(@owner_org.email_hash).map(&:objid) == [@federated_org.objid]
#=> true

## Federation update flow: both orgs get updated status
# Simulate webhook processing
@owner_org.subscription_status = 'past_due'
@owner_org.save
@federated_org.subscription_status = 'past_due'
@federated_org.mark_subscription_federated!
@federated_org.save

[@owner_org.subscription_status, @federated_org.subscription_status]
#=> ['past_due', 'past_due']

## Federation marking: only federated org has federated flag
[@owner_org.subscription_federated?, @federated_org.subscription_federated?]
#=> [false, true]

## Email hash is preserved after contact_email change
@original_hash = @owner_org.email_hash
@owner_org.contact_email = "changed-#{SecureRandom.hex(8)}@example.com"
@owner_org.save
# Email hash should NOT change (it's computed once, not tied to contact_email)
@owner_org.email_hash == @original_hash
#=> true

## Changing the billing email preserves the verified owner's identity
@owner_org.billing_email = "new-billing-#{SecureRandom.hex(8)}@example.com"
@owner_org.compute_email_hash!
@owner_org.save
@owner_org.email_hash == Onetime::Utils::EmailHash.compute(@owner_email)
#=> true

## Subscription cancellation flow
@owner_org.subscription_status = 'canceled'
@owner_org.stripe_subscription_id = nil
@owner_org.save
@federated_org.subscription_status = 'canceled'
@federated_org.save

[@owner_org.subscription_status, @federated_org.subscription_status]
#=> ['canceled', 'canceled']

## Owner status check after cancellation
@owner_org.active_subscription?
#=> false

## Federated status check after cancellation
@federated_org.active_subscription?
#=> false

# Teardown
@owner_org.destroy! rescue nil
@federated_org.destroy! rescue nil
@owner_customer.destroy! rescue nil
