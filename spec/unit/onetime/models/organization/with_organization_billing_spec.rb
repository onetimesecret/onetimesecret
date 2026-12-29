# spec/unit/onetime/models/organization/with_organization_billing_spec.rb
#
# frozen_string_literal: true

# Unit tests for WithOrganizationBilling module.
#
# Run: pnpm run test:rspec spec/unit/onetime/models/organization/with_organization_billing_spec.rb

require 'spec_helper'

# Load billing dependencies
require_relative '../../../../../apps/web/billing/metadata'
require_relative '../../../../../apps/web/billing/models/plan'
require_relative '../../../../../apps/web/billing/lib/plan_validator'
require_relative '../../../../../apps/web/billing/operations/apply_subscription_to_org'

RSpec.describe 'WithOrganizationBilling', :billing do
  describe 'federation identity' do
    let(:org) { Onetime::Organization.new(owner_id: 'former') }
    let(:former) { instance_double(Onetime::Customer, mailbox_verified?: true, email: 'former@example.com') }
    let(:current) { instance_double(Onetime::Customer, mailbox_verified?: true, email: 'current@example.com') }
    let(:membership) { instance_double(Onetime::OrganizationMembership, owner?: true, customer: current) }
    let(:hashes) { Onetime::Utils::EmailHash }

    before do
      allow(Onetime::Customer).to receive(:load).with('former').and_return(former)
      allow(Onetime::OrganizationMembership).to receive(:active_for_org).with(org).and_return([membership])
      allow(Onetime::Organization).to receive(:find_all_by_email_hash).and_return([org])
      allow(hashes).to receive(:fetch_secret).and_return('federation-owner-spec')
    end

    it 'computes and matches only the live owner even when the deprecated owner has mailbox proof' do
      expect(org.owner).to eq(former)
      expect(org.compute_email_hash!).to eq(hashes.for_account(current))
      expect(Onetime::Organization.find_federated_by_email_hash(hashes.for_account(former))).to be_empty
      expect(Onetime::Organization.find_federated_by_email_hash(hashes.for_account(current))).to eq([org])
    end

    it 'does not fall back to the deprecated owner when no active member is an owner' do
      allow(membership).to receive(:owner?).and_return(false)
      expect(org.compute_email_hash!).to be_nil
      expect(Onetime::Organization.find_federated_by_email_hash(hashes.for_account(former))).to be_empty
    end

    it 'rejects ambiguous ownership' do
      other = instance_double(Onetime::OrganizationMembership, owner?: true, customer: former)
      allow(Onetime::OrganizationMembership).to receive(:active_for_org).with(org).and_return([membership, other])
      expect(org.federation_owner).to be_nil
    end
  end

  # On real records: a currency migration cancels the subscription in Stripe and
  # then writes its intent from the organization it loaded before that.
  describe 'currency migration intent during a cancellation', :datastore do
    let(:suffix) { SecureRandom.hex(6) }
    let(:owner) { Onetime::Customer.create!(email: "currency_#{suffix}@onetimesecret.com") }
    let(:org) { Onetime::Organization.create!("Currency #{suffix}", owner) }

    before do
      org.planid                 = 'identity_plus_v1'
      org.subscription_status    = 'active'
      org.stripe_subscription_id = "sub_#{suffix}"
      org.save
    end

    after do
      membership = Onetime::OrganizationMembership.find_by_org_customer(org.objid, owner.objid)
      membership.destroy! if membership&.exists?
      Onetime::Organization.load(org.objid)&.destroy!
      owner.destroy! if owner.exists?
    end

    def cancel_subscription!
      canceled                        = Onetime::Organization.load(org.objid)
      canceled.planid                 = 'free_v1'
      canceled.subscription_status    = 'canceled'
      canceled.stripe_subscription_id = nil
      canceled.save
    end

    def expect_canceled(stored)
      expect(stored.planid).to eq('free_v1')
      expect(stored.subscription_status).to eq('canceled')
      expect(stored.stripe_subscription_id.to_s).to be_empty
    end

    it 'keeps the cancellation when the intent is cleared' do
      org.set_currency_migration_intent!('price_test', 1_900_000_000)
      cancel_subscription!
      org.clear_currency_migration_intent!

      stored = Onetime::Organization.load(org.objid)
      expect_canceled(stored)
      expect(stored.pending_currency_migration?).to be(false)
      expect(stored.migration_target_price_id.to_s).to be_empty
    end

    it 'keeps the cancellation when the intent is stored' do
      cancel_subscription!
      org.set_currency_migration_intent!('price_test', 1_900_000_000)

      stored = Onetime::Organization.load(org.objid)
      expect_canceled(stored)
      expect(stored.pending_currency_migration?).to be(true)
      expect(stored.migration_target_price_id).to eq('price_test')
      expect(stored.migration_effective_after.to_s).to eq('1900000000')
    end
  end

  # The predicate harness: the smallest object the status predicates read.
  # Shared by #paid?, #complimentary?, #billing_live? and the divergence
  # block, so there is one definition of "an org, as far as billing status is
  # concerned" rather than a per-describe copy.
  let(:billing_test_class) do
    Class.new do
      include Onetime::Models::Features::WithOrganizationBilling::InstanceMethods

      attr_accessor :subscription_status, :planid, :complimentary

      def initialize(status: nil, planid: nil, complimentary: nil)
        @subscription_status = status
        @planid              = planid
        @complimentary       = complimentary
      end
    end
  end

  # Build a minimal Stripe::Subscription for testing
  def build_subscription(price_id: 'price_test', subscription_metadata: {}, price_metadata: {})
    Stripe::Subscription.construct_from(
      {
        id: 'sub_test_123',
        object: 'subscription',
        customer: 'cus_test',
        status: 'active',
        metadata: subscription_metadata,
        items: {
          data: [{
            price: {
              id: price_id,
              product: 'prod_test',
              metadata: price_metadata,
            },
            current_period_end: (Time.now + (30 * 24 * 60 * 60)).to_i,
          }],
        },
      },
    )
  end

  # Mock a plan in the catalog for a given price_id
  def mock_catalog_plan(price_id:, plan_id:)
    mock_plan = instance_double(
      Billing::Plan,
      plan_id: plan_id,
      stripe_price_id: price_id,
    )
    allow(Billing::Plan).to receive(:find_by_stripe_price_id)
      .with(price_id)
      .and_return(mock_plan)
    mock_plan
  end

  # ==========================================================================
  # update_from_stripe_subscription tests
  # ==========================================================================
  describe '#update_from_stripe_subscription' do
    # Full test class that includes save behavior
    let(:saveable_test_class) do
      Class.new do
        include Onetime::Models::Features::WithOrganizationBilling::InstanceMethods

        attr_accessor :objid,
          :extid,
          :stripe_subscription_id,
          :stripe_customer_id,
          :subscription_status,
          :subscription_period_end,
          :planid,
          :complimentary,
          # Written by the owner path: buying your own subscription clears the
          # federated marker (ApplySubscriptionToOrg#apply_owner_fields).
          :subscription_federated_at

        def initialize
          @objid = 'test-org-123'
          @extid = 'test-org-123'
        end

        def save
          @saved = true
        end

        def saved?
          @saved == true
        end

        # Stub materialization methods (Phase 2) - test class doesn't need full module
        def materialize_entitlements_from_plan(_plan)
          @materialized_entitlements = ['api_access']
          true
        end

        def materialize_entitlements_from_config(_config)
          @materialized_entitlements = ['api_access']
          true
        end

        def materialized_entitlements
          @materialized_entitlements ||= []
        end

        def rematerialize_all_memberships!
          { success: 0, failed: 0, total: 0, failed_ids: [] }
        end
      end
    end

    let(:org) { saveable_test_class.new }
    let(:period_end) { (Time.now + (30 * 24 * 60 * 60)).to_i }

    def build_valid_subscription(overrides = {})
      Stripe::Subscription.construct_from(
        {
          id: 'sub_test_123',
          object: 'subscription',
          customer: 'cus_test_456',
          status: 'active',
          metadata: { Billing::Metadata::FIELD_PLAN_ID => 'identity_plus_v1' },
          items: {
            data: [{
              price: {
                id: 'price_test',
                product: 'prod_test',
                metadata: {},
              },
              current_period_end: period_end,
            }],
          },
        }.merge(overrides),
      )
    end

    before do
      # Stub Organization.find_by_stripe_customer_id to return nil (no collision)
      allow(Onetime::Organization).to receive(:find_by_stripe_customer_id).and_return(nil)
      # Mock catalog to return plan for price_test (catalog-first behavior)
      mock_plan = instance_double(
        Billing::Plan,
        plan_id: 'identity_plus_v1',
      )
      allow(Billing::Plan).to receive(:find_by_stripe_price_id)
        .with('price_test')
        .and_return(mock_plan)
      # Stub Plan.load to return cached plan (triggers materialize_entitlements_from_plan path)
      allow(Billing::Plan).to receive(:load).and_return(mock_plan)
    end

    context 'with valid subscription' do
      let(:subscription) { build_valid_subscription }

      it 'updates stripe_subscription_id' do
        org.update_from_stripe_subscription(subscription)
        expect(org.stripe_subscription_id).to eq('sub_test_123')
      end

      it 'updates stripe_customer_id' do
        org.update_from_stripe_subscription(subscription)
        expect(org.stripe_customer_id).to eq('cus_test_456')
      end

      it 'updates subscription_status' do
        org.update_from_stripe_subscription(subscription)
        expect(org.subscription_status).to eq('active')
      end

      it 'updates subscription_period_end' do
        org.update_from_stripe_subscription(subscription)
        expect(org.subscription_period_end).to eq(period_end)
      end

      it 'extracts and updates planid from catalog' do
        org.update_from_stripe_subscription(subscription)
        expect(org.planid).to eq('identity_plus_v1')
      end

      it 'calls save' do
        org.update_from_stripe_subscription(subscription)
        expect(org.saved?).to be true
      end
    end

    context 'with different subscription statuses' do
      %w[active trialing past_due canceled unpaid incomplete incomplete_expired paused].each do |status|
        it "accepts valid status '#{status}'" do
          subscription = build_valid_subscription(status: status)
          expect { org.update_from_stripe_subscription(subscription) }.not_to raise_error
          expect(org.subscription_status).to eq(status)
        end
      end

      it 'logs warning for unknown status but does not raise' do
        subscription = build_valid_subscription(status: 'unknown_status')
        # Allow any OT log calls (BillingService may also log)
        allow(OT).to receive(:lw)
        allow(OT).to receive(:info)

        expect(OT).to receive(:lw).with(
          '[Organization.update_from_stripe_subscription] Unknown subscription status',
          hash_including(status: 'unknown_status'),
        )
        expect { org.update_from_stripe_subscription(subscription) }.not_to raise_error
      end
    end

    context 'input validation' do
      it 'raises ArgumentError for non-Stripe::Subscription object' do
        expect { org.update_from_stripe_subscription({}) }
          .to raise_error(ArgumentError, /Expected Stripe::Subscription/)
      end

      it 'raises ArgumentError for nil' do
        expect { org.update_from_stripe_subscription(nil) }
          .to raise_error(ArgumentError, /Expected Stripe::Subscription/)
      end

      it 'raises ArgumentError for string' do
        expect { org.update_from_stripe_subscription('sub_123') }
          .to raise_error(ArgumentError, /Expected Stripe::Subscription/)
      end

      it 'raises ArgumentError when subscription id is missing' do
        subscription = Stripe::Subscription.construct_from(
          {
            object: 'subscription',
            customer: 'cus_test',
            status: 'active',
            items: { data: [{ price: { id: 'price_test' }, current_period_end: period_end }] },
          },
        )
        expect { org.update_from_stripe_subscription(subscription) }
          .to raise_error(ArgumentError, /missing required fields/)
      end

      it 'raises ArgumentError when customer is missing' do
        subscription = Stripe::Subscription.construct_from(
          {
            id: 'sub_test',
            object: 'subscription',
            status: 'active',
            items: { data: [{ price: { id: 'price_test' }, current_period_end: period_end }] },
          },
        )
        expect { org.update_from_stripe_subscription(subscription) }
          .to raise_error(ArgumentError, /missing required fields/)
      end

      it 'raises ArgumentError when status is missing' do
        subscription = Stripe::Subscription.construct_from(
          {
            id: 'sub_test',
            object: 'subscription',
            customer: 'cus_test',
            items: { data: [{ price: { id: 'price_test' }, current_period_end: period_end }] },
          },
        )
        expect { org.update_from_stripe_subscription(subscription) }
          .to raise_error(ArgumentError, /missing required fields/)
      end
    end

    context 'customer ID collision prevention' do
      let(:subscription) { build_valid_subscription }

      it 'allows update when customer_id is already assigned to this org' do
        org.stripe_customer_id = 'cus_test_456'
        expect { org.update_from_stripe_subscription(subscription) }.not_to raise_error
      end

      it 'raises OT::Problem when customer_id belongs to different org' do
        other_org = double('Organization', objid: 'other-org-999', extid: 'org_other')
        allow(Onetime::Organization).to receive(:find_by_stripe_customer_id)
          .with('cus_test_456')
          .and_return(other_org)

        expect { org.update_from_stripe_subscription(subscription) }
          .to raise_error(OT::Problem, /already linked to org/)
      end

      it 'allows assignment when no org has the customer_id yet' do
        allow(Onetime::Organization).to receive(:find_by_stripe_customer_id)
          .with('cus_test_456')
          .and_return(nil)

        expect { org.update_from_stripe_subscription(subscription) }.not_to raise_error
      end
    end

    context 'planid extraction' do
      it 'raises CatalogMissError when price_id not in catalog (fail-closed)' do
        org.planid = 'existing_plan'

        # price_unknown is not in our mocked catalog
        allow(Billing::Plan).to receive(:find_by_stripe_price_id)
          .with('price_unknown')
          .and_return(nil)

        subscription = Stripe::Subscription.construct_from(
          {
            id: 'sub_no_plan',
            object: 'subscription',
            customer: 'cus_test',
            status: 'active',
            metadata: {},
            items: {
              data: [{
                price: { id: 'price_unknown', product: 'prod_test', metadata: {} },
                current_period_end: period_end,
              }],
            },
          },
        )

        expect { org.update_from_stripe_subscription(subscription) }
          .to raise_error(Billing::CatalogMissError)
      end

      it 'updates planid from catalog when extraction succeeds' do
        subscription = build_valid_subscription
        org.update_from_stripe_subscription(subscription)
        # Plan resolved from catalog, not metadata
        expect(org.planid).to eq('identity_plus_v1')
      end
    end

    context 'complimentary metadata syncing' do
      it 'sets complimentary when subscription metadata has complimentary=true' do
        subscription = Stripe::Subscription.construct_from(
          {
            id: 'sub_comp_123',
            object: 'subscription',
            customer: 'cus_test_456',
            status: 'active',
            metadata: {
              Billing::Metadata::FIELD_PLAN_ID => 'identity_plus_v1',
              Billing::Metadata::FIELD_COMPLIMENTARY => 'true',
            },
            items: {
              data: [{
                price: {
                  id: 'price_test',
                  product: 'prod_test',
                  metadata: {},
                },
                current_period_end: period_end,
              }],
            },
          },
        )

        org.update_from_stripe_subscription(subscription)
        expect(org.complimentary).to eq('true')
      end

      it 'clears complimentary when metadata does not have complimentary' do
        org.complimentary = 'true'
        subscription      = build_valid_subscription
        org.update_from_stripe_subscription(subscription)
        expect(org.complimentary).to be_nil
      end
    end
  end

  # ==========================================================================
  # paid? and complimentary? canonical method tests
  # ==========================================================================
  describe '#paid?' do
    it 'returns true for active subscription with paid plan' do
      org = billing_test_class.new(status: 'active', planid: 'identity_plus_v1')
      expect(org.paid?).to be true
    end

    it 'returns true for trialing subscription with paid plan' do
      org = billing_test_class.new(status: 'trialing', planid: 'identity_plus_v1')
      expect(org.paid?).to be true
    end

    it 'returns false for canceled subscription even with paid planid' do
      org = billing_test_class.new(status: 'canceled', planid: 'identity_plus_v1')
      expect(org.paid?).to be false
    end

    it 'returns false for past_due subscription' do
      org = billing_test_class.new(status: 'past_due', planid: 'identity_plus_v1')
      expect(org.paid?).to be false
    end

    it 'returns false for active subscription with free_v1 plan' do
      org = billing_test_class.new(status: 'active', planid: 'free_v1')
      expect(org.paid?).to be false
    end

    it 'returns false for active subscription with free plan' do
      org = billing_test_class.new(status: 'active', planid: 'free')
      expect(org.paid?).to be false
    end

    it 'returns false for active subscription with empty planid' do
      org = billing_test_class.new(status: 'active', planid: '')
      expect(org.paid?).to be false
    end

    it 'returns false for active subscription with nil planid' do
      org = billing_test_class.new(status: 'active', planid: nil)
      expect(org.paid?).to be false
    end

    it 'returns false when no subscription status' do
      org = billing_test_class.new(status: nil, planid: 'identity_plus_v1')
      expect(org.paid?).to be false
    end
  end

  describe '#complimentary?' do
    it 'returns true for active subscription with complimentary marker' do
      org = billing_test_class.new(
        status: 'active',
        planid: 'identity_plus_v1',
        complimentary: 'true',
      )
      expect(org.complimentary?).to be true
    end

    it 'returns false for active subscription without complimentary marker' do
      org = billing_test_class.new(
        status: 'active',
        planid: 'identity_plus_v1',
        complimentary: nil,
      )
      expect(org.complimentary?).to be false
    end

    it 'returns false for canceled subscription even with complimentary marker' do
      org = billing_test_class.new(
        status: 'canceled',
        planid: 'identity_plus_v1',
        complimentary: 'true',
      )
      expect(org.complimentary?).to be false
    end

    it 'returns false when complimentary is empty string' do
      org = billing_test_class.new(
        status: 'active',
        planid: 'identity_plus_v1',
        complimentary: '',
      )
      expect(org.complimentary?).to be false
    end

    it 'a complimentary org is also paid' do
      org = billing_test_class.new(
        status: 'active',
        planid: 'identity_plus_v1',
        complimentary: 'true',
      )
      expect(org.paid?).to be true
      expect(org.complimentary?).to be true
    end
  end
  # ==========================================================================
  # billing_live? — the delete guardrail's LIVENESS question
  # ==========================================================================
  describe '#billing_live?' do
    # One row per status Stripe can put on a subscription (the same list the
    # '#update_from_stripe_subscription with different subscription statuses'
    # context accepts), plus the three "no subscription" shapes. Every status
    # is classified: an unclassified one is a hole in the delete guardrail.
    {
      # Live, or recoverable without anyone touching Stripe.
      'active'             => true,
      'trialing'           => true,
      'past_due'           => true,  # Stripe is still retrying the card
      'unpaid'             => true,  # retries exhausted, subscription still there
      # Not live.
      'canceled'           => false,
      'incomplete'         => false, # never billed; Stripe expires it in ~23h
      'incomplete_expired' => false,
      # Never billed and never expires — needs a payment method attached by
      # hand, so it fails the "charges again with no human action" rule.
      'paused'             => false,
      # An unrecognised status PERMITS the delete. That is the permissive
      # direction of an allowlist and it is a real decision, not an
      # accident: if Stripe adds a status the way it added 'paused', the
      # guard stops covering it silently. Flipping to fail-closed means
      # "any non-empty status we do not recognise is live" — see
      # update_from_stripe_subscription, which already logs a warning and
      # stores the unknown value.
      'unknown_status'     => false,
    }.each do |status, expected|
      it "is #{expected} for '#{status}'" do
        expect(billing_test_class.new(status: status).billing_live?).to be expected
      end
    end

    it 'is false when the org never subscribed (nil status)' do
      expect(billing_test_class.new(status: nil).billing_live?).to be false
    end

    it 'is false for a blank status' do
      expect(billing_test_class.new(status: '').billing_live?).to be false
    end

    it 'reads the status as a string, so a symbol still classifies' do
      expect(billing_test_class.new(status: :past_due).billing_live?).to be true
    end

    # 'incomplete'/'incomplete_expired'/'paused' are excluded ON PURPOSE: all
    # three need a human to complete or attach a payment before anything can
    # bill, and the customer-facing delete has no force flag, so each one added
    # here is an unappealable lockout. Adding to the set should be a decision,
    # not a drive-by, so pin it.
    it 'pins the live set — widening it is a product decision, not a cleanup' do
      expect(Onetime::Models::Features::WithOrganizationBilling::LIVE_SUBSCRIPTION_STATUSES)
        .to contain_exactly('active', 'trialing', 'past_due', 'unpaid')
    end
  end

  # ==========================================================================
  # The divergence these two predicates exist to express
  # ==========================================================================
  #
  # THE BUG (#4209 follow-up): Onetime::Operations::Org::Delete gated its
  # :active_subscription refusal on active_subscription?, whose set is
  # active/trialing only. A past_due org therefore deleted cleanly while
  # Stripe kept charging the card — the support incident the op's own
  # docstring names.
  #
  # The fix could NOT be "widen active_subscription?": that method is also the
  # entitlement predicate behind paid? and complimentary?, so widening it
  # hands premium features to delinquent orgs. Hence two predicates. These
  # examples are the ones that go red if someone later folds them back
  # together in either direction.
  describe 'liveness (billing_live?) vs entitlement (active_subscription?)' do
    %w[past_due unpaid].each do |status|
      it "'#{status}' is live for billing but grants NOTHING" do
        org = billing_test_class.new(
          status: status,
          planid: 'identity_plus_v1',
          complimentary: 'true',
        )

        expect(org.billing_live?).to be true

        expect(org.active_subscription?).to be false
        expect(org.paid?).to be false
        expect(org.complimentary?).to be false
      end
    end

    it "'active' answers yes on both axes — the predicates are not inverses" do
      org = billing_test_class.new(status: 'active', planid: 'identity_plus_v1')

      expect(org.billing_live?).to be true
      expect(org.active_subscription?).to be true
      expect(org.paid?).to be true
    end

    it "'canceled' answers no on both axes" do
      org = billing_test_class.new(status: 'canceled', planid: 'identity_plus_v1')

      expect(org.billing_live?).to be false
      expect(org.active_subscription?).to be false
      expect(org.paid?).to be false
    end
  end
end
