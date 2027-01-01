# apps/web/billing/spec/operations/process_webhook_event/federation/federated_plan_change_spec.rb
#
# frozen_string_literal: true

# A plan change made in the Stripe customer portal or the Stripe Dashboard
# moves the subscription's price and leaves its plan_id metadata as it was at
# checkout. Workspaces that share the subscription from another region follow
# the price, as the workspace that owns it does.
#
# Run: tests/lanes/run billing --only apps/web/billing/spec/operations/process_webhook_event/federation/federated_plan_change_spec.rb

require_relative '../../../support/billing_spec_helper'
require_relative '../shared_examples'
require_relative '../../../../operations/process_webhook_event'
require_relative '../../../../models/pending_federated_subscription'
require_relative '../../../../operations/reconcile_federated_deletion'
require 'auth/operations/ensure_default_workspace'

RSpec.describe 'ProcessWebhookEvent: federated plan follows the price', :integration, :process_webhook_event do
  let(:email) { "plan-change-#{SecureRandom.hex(8)}@example.com" }
  let(:email_hash) { Onetime::Utils::EmailHash.compute(email) }
  let(:stripe_customer_id) { "cus_plan_change_#{SecureRandom.hex(6)}" }
  let(:stripe_subscription_id) { "sub_plan_change_#{SecureRandom.hex(6)}" }

  # The plan written into the subscription metadata at checkout, and the plan
  # of the product the subscription has been switched to since.
  let(:checkout_plan) { 'test_plan_v1' }
  let(:current_plan) { 'identity_plus_v1' }
  let(:product_metadata) { { 'app' => 'onetimesecret', 'region' => 'US', 'plan_id' => current_plan } }

  around do |example|
    original_secret = ENV['FEDERATION_SECRET']
    ENV['FEDERATION_SECRET'] = 'test_federation_secret_32chars!'
    example.run
  ensure
    ENV['FEDERATION_SECRET'] = original_secret
  end

  before do
    allow(Onetime::BillingConfig.instance).to receive(:enabled?).and_return(true)
    allow(Stripe::Customer).to receive(:retrieve).with(stripe_customer_id).and_return(
      Stripe::Customer.construct_from({
        id: stripe_customer_id,
        object: 'customer',
        email: email,
        metadata: { 'account_email_hash' => email_hash, 'region' => 'US' },
      }),
    )
    allow(Stripe::Customer).to receive(:update).and_return(nil)
    allow(Stripe::Product).to receive(:retrieve).with('prod_other_region') do
      build_stripe_product(id: 'prod_other_region', metadata: product_metadata)
    end
  end

  after do
    Billing::PendingFederatedSubscription.find_by_email_hash(email_hash)&.destroy!
    Billing::PendingFederatedSubscription.unindex_recent(email_hash) rescue nil
    [stripe_subscription_id, "#{stripe_subscription_id}_next"].each do |id|
      Familia.dbclient.del("pending_fed_sub:last_event:#{id}")
    end
    @organization&.destroy! rescue nil
    @customer&.destroy! rescue nil
  end

  def pending_record
    Billing::PendingFederatedSubscription.find_by_email_hash(email_hash)
  end

  def dispatch(type: 'customer.subscription.updated', status: 'active', price: 'price_other_region', metadata_plan: checkout_plan, created: Time.now.to_i, subscription_id: stripe_subscription_id)
    event = Stripe::Event.construct_from({
      id: "evt_plan_change_#{SecureRandom.hex(8)}",
      object: 'event',
      type: type,
      created: created,
      data: {
        object: {
          id: subscription_id,
          object: 'subscription',
          customer: stripe_customer_id,
          status: status,
          metadata: { 'plan_id' => metadata_plan },
          items: {
            data: [{
              price: { id: price, object: 'price', product: 'prod_other_region' },
              current_period_end: (Time.now + (30 * 24 * 60 * 60)).to_i,
            }],
          },
        },
      },
    })
    Billing::Operations::ProcessWebhookEvent.new(event: event).call
  end

  def create_workspace
    @customer     = Onetime::Customer.create!(email: email, role: 'customer', verified: true, verified_by: 'email')
    @organization = Auth::Operations::EnsureDefaultWorkspace.new(customer: @customer).call[:organization]
    @organization.refresh!
  end

  # A workspace that has the checkout plan from the shared subscription.
  def create_federated_workspace
    create_workspace
    @organization.planid = checkout_plan
    @organization.subscription_status = 'active'
    @organization.mark_subscription_federated!
    @organization.save
  end

  %w[customer.subscription.updated customer.subscription.created customer.subscription.resumed].each do |type|
    it "applies the plan of the current price on #{type}" do
      create_federated_workspace

      expect(dispatch(type: type)).to eq(:federated_only)

      @organization.refresh!
      expect(@organization.planid).to eq(current_plan)
      expect(@organization.can?('custom_branding')).to be(true) # identity_plus_v1 only
    end
  end

  it 'gives a workspace created after the change the plan of the current price' do
    expect(dispatch).to eq(:pending_stored)
    expect(pending_record.planid).to eq(current_plan)

    create_workspace

    expect(@organization.subscription_federated?).to be(true)
    expect(@organization.planid).to eq(current_plan)
  end

  it 'uses the local catalog without a Stripe call when it has the price' do
    create_federated_workspace
    allow(Billing::Plan).to receive(:find_by_stripe_price_id)
      .with('price_local').and_return(Billing::Plan.load(current_plan))

    dispatch(price: 'price_local')

    @organization.refresh!
    expect(@organization.planid).to eq(current_plan)
    expect(Stripe::Product).not_to have_received(:retrieve)
  end

  # The metadata decides whether a subscription gives other regions a plan.
  context 'when the subscription metadata names no plan' do
    it 'does not give an existing workspace the plan of the price' do
      create_workspace
      plan_before = @organization.planid

      dispatch(metadata_plan: nil)

      @organization.refresh!
      expect(@organization.planid).to eq(plan_before)
      expect(@organization.can?('custom_branding')).to be(false)
      expect(Stripe::Product).not_to have_received(:retrieve)
    end

    it 'does not give a workspace created later the plan of the price' do
      expect(dispatch(metadata_plan: nil)).to eq(:pending_stored)

      create_workspace

      expect(@organization.subscription_federated?).to be(false)
      expect(@organization.can?('custom_branding')).to be(false)
    end
  end

  context 'when the product has no plan_id' do
    let(:product_metadata) { { 'app' => 'onetimesecret' } }

    it 'falls back to the subscription metadata' do
      create_federated_workspace

      dispatch(metadata_plan: 'identity_plus_v1')

      @organization.refresh!
      expect(@organization.planid).to eq('identity_plus_v1')
    end
  end

  # The Stripe account can hold products of other applications.
  context 'when the product belongs to another application' do
    let(:product_metadata) { { 'app' => 'other_app', 'plan_id' => current_plan } }

    it 'does not use its plan_id for an existing workspace' do
      create_federated_workspace

      dispatch

      @organization.refresh!
      expect(@organization.planid).to eq(checkout_plan)
      expect(@organization.can?('custom_branding')).to be(false)
    end

    it 'does not store its plan_id for a workspace created later' do
      dispatch

      expect(pending_record.planid).to eq(checkout_plan)
    end
  end

  # An event that fails on the product lookup is retried with the state it was
  # sent with, after later events have been applied.
  context 'when a later event was applied during the product lookup' do
    let(:earlier) { Time.now.to_i - 60 }

    # Runs the block while the lookup of the outer event waits for Stripe.
    def during_lookup
      looked_up = false
      allow(Stripe::Product).to receive(:retrieve).with('prod_other_region') do
        unless looked_up
          looked_up = true
          yield
        end
        build_stripe_product(id: 'prod_other_region', metadata: product_metadata)
      end
    end

    context 'when two active prices arrive in the same second' do
      let(:now) { Time.now.to_i }

      before do
        allow(Billing::Plan).to receive(:find_by_stripe_price_id).and_call_original
        allow(Billing::Plan).to receive(:find_by_stripe_price_id)
          .with('price_local').and_return(Billing::Plan.load(checkout_plan))
      end

      def current_price(id, status: 'active')
        allow(Stripe::Subscription).to receive(:retrieve).with(stripe_subscription_id).and_return(
          Stripe::Subscription.construct_from({
            id: stripe_subscription_id, status: status, items: { data: [{ price: { id: id } }] },
          }),
        )
      end

      it 'does not undo a downgrade while the old product lookup was in flight' do
        create_federated_workspace
        current_price('price_local')
        during_lookup { dispatch(created: now, price: 'price_local') }

        dispatch(created: now)

        @organization.refresh!
        expect(@organization.planid).to eq(checkout_plan)
      end

      it 'keeps the pending downgrade when the older update arrives last' do
        current_price('price_local')
        dispatch(created: now, price: 'price_local')
        dispatch(created: now)

        expect(pending_record.planid).to eq(checkout_plan)
      end

      it 'accepts a later upgrade in the same second' do
        create_federated_workspace
        current_price('price_other_region')
        dispatch(created: now, price: 'price_local')
        dispatch(created: now)

        @organization.refresh!
        expect(@organization.planid).to eq(current_plan)
      end

      it 'does not undo an upgrade with a delayed downgrade' do
        current_price('price_other_region')
        dispatch(created: now)
        dispatch(created: now, price: 'price_local')

        expect(pending_record.planid).to eq(current_plan)
      end

      it 'keeps the price of a pending downgrade even when both events are unpaid' do
        current_price('price_local', status: 'unpaid')
        dispatch(created: now, price: 'price_local', status: 'unpaid')
        dispatch(created: now, status: 'unpaid')

        expect(pending_record.planid).to eq(checkout_plan)
      end

      it 'rechecks for a cancellation while Stripe resolves a tie' do
        create_federated_workspace
        dispatch(created: now, price: 'price_local')
        allow(Stripe::Subscription).to receive(:retrieve).with(stripe_subscription_id) do
          dispatch(type: 'customer.subscription.deleted', status: 'canceled', created: now)
          Stripe::Subscription.construct_from({
            id: stripe_subscription_id, status: 'active', items: { data: [{ price: { id: 'price_other_region' } }] },
          })
        end

        dispatch(created: now)

        @organization.refresh!
        expect(@organization.planid).to eq('free_v1')
      end
    end

    it 'does not undo a cancellation' do
      create_federated_workspace
      during_lookup { dispatch(type: 'customer.subscription.deleted', status: 'canceled') }

      expect(dispatch(created: earlier)).to eq(:superseded)

      @organization.refresh!
      expect(@organization.planid).to eq('free_v1')
      expect(@organization.subscription_status).to eq('canceled')
      expect(@organization.can?('custom_branding')).to be(false)
    end

    it 'does not undo a cancellation created in the same second' do
      create_federated_workspace
      now = Time.now.to_i
      during_lookup { dispatch(type: 'customer.subscription.deleted', status: 'canceled', created: now) }

      dispatch(created: now)

      @organization.refresh!
      expect(@organization.planid).to eq('free_v1')
    end

    it 'does not undo a lapse, and applies the recovery' do
      create_federated_workspace
      during_lookup { dispatch(status: 'unpaid', created: earlier + 10) }

      dispatch(created: earlier)
      @organization.refresh!
      expect(@organization.subscription_status).to eq('unpaid')

      expect(dispatch(created: earlier + 20)).to eq(:federated_only)
      @organization.refresh!
      expect(@organization.subscription_status).to eq('active')
      expect(@organization.planid).to eq(current_plan)
    end

    it 'does not undo a lapse created in the same second' do
      create_federated_workspace
      now = Time.now.to_i
      during_lookup { dispatch(status: 'unpaid', created: now) }

      expect(dispatch(created: now)).to eq(:superseded)

      @organization.refresh!
      expect(@organization.subscription_status).to eq('unpaid')
    end

    it 'keeps the active status when incomplete arrives after it in the same second' do
      create_federated_workspace
      now = Time.now.to_i
      dispatch(created: now)

      expect(dispatch(type: 'customer.subscription.created', status: 'incomplete', created: now)).to eq(:superseded)

      @organization.refresh!
      expect(@organization.subscription_status).to eq('active')
    end

    it 'does not undo a cancellation applied by the reconcile command' do
      create_federated_workspace
      canceled = Stripe::Subscription.construct_from(
        id: stripe_subscription_id, customer: stripe_customer_id, status: 'canceled', metadata: {},
      )
      allow(Stripe::Subscription).to receive(:retrieve).with(stripe_subscription_id).and_return(canceled)
      allow(Stripe::Subscription).to receive(:list).and_return(double(auto_paging_each: [canceled].each))
      Billing::Operations::ReconcileFederatedDeletion.call(stripe_subscription_id, run: true)

      expect(dispatch(created: earlier)).to eq(:superseded)

      @organization.refresh!
      expect(@organization.planid).to eq('free_v1')
    end

    it 'does not undo a pause of a workspace' do
      create_federated_workspace
      during_lookup { dispatch(type: 'customer.subscription.paused', status: 'paused') }

      expect(dispatch(created: earlier)).to eq(:superseded)

      @organization.refresh!
      expect(@organization.subscription_status).to eq('paused')
      expect(@organization.paid?).to be(false)
    end

    it 'does not undo a pause in a pending record' do
      during_lookup { dispatch(type: 'customer.subscription.paused', status: 'paused') }

      dispatch(created: earlier)

      expect(pending_record.subscription_status).to eq('paused')
      create_workspace
      expect(@organization.subscription_federated?).to be(false)
    end

    it 'gives no plan with a pause to a workspace that has none' do
      create_workspace
      @organization.compute_email_hash!
      @organization.save

      expect(dispatch(type: 'customer.subscription.paused', status: 'paused')).to eq(:federated_only)

      @organization.refresh!
      expect(@organization.subscription_status).to eq('paused')
      expect(@organization.can?('custom_branding')).to be(false)
    end

    it 'does not store an outdated pending record' do
      during_lookup { dispatch(type: 'customer.subscription.deleted', status: 'canceled') }

      dispatch(created: earlier)

      expect(pending_record.subscription_status).to eq('canceled')
      create_workspace
      expect(@organization.subscription_federated?).to be(false)
    end

    it 'skips the retry of an event that failed, without a lookup' do
      create_federated_workspace
      allow(Stripe::Product).to receive(:retrieve).and_raise(Stripe::APIConnectionError.new('unreachable'))
      expect { dispatch(created: earlier) }.to raise_error(Stripe::APIConnectionError)
      dispatch(type: 'customer.subscription.deleted', status: 'canceled')

      expect(dispatch(created: earlier)).to eq(:superseded)

      @organization.refresh!
      expect(@organization.planid).to eq('free_v1')
    end

    it 'applies a new subscription after the cancellation of the previous one' do
      create_federated_workspace
      dispatch(type: 'customer.subscription.deleted', status: 'canceled')

      dispatch(type: 'customer.subscription.created', subscription_id: "#{stripe_subscription_id}_next", created: earlier)

      @organization.refresh!
      expect(@organization.planid).to eq(current_plan)
    end

    it 'applies the event again when its writes failed' do
      create_federated_workspace
      allow(Billing::Operations::ApplySubscriptionToOrg).to receive(:call).and_raise('storage unavailable')
      expect { dispatch(created: earlier) }.to raise_error('storage unavailable')
      allow(Billing::Operations::ApplySubscriptionToOrg).to receive(:call).and_call_original

      dispatch(created: earlier)

      @organization.refresh!
      expect(@organization.planid).to eq(current_plan)
    end
  end

  # A downgrade and a lapse can arrive together, or the downgrade can fail
  # first. The lapse must not leave the higher plan in place.
  context 'when the subscription lapses after a downgrade' do
    let(:checkout_plan) { 'identity_plus_v1' }
    let(:current_plan) { 'test_plan_v1' }

    def expect_lapsed_on_lower_plan
      @organization.refresh!
      expect(@organization.subscription_status).to eq('unpaid')
      expect(@organization.planid).to eq(current_plan)
      expect(@organization.can?('custom_branding')).to be(false)
    end

    it 'applies the lower plan with the lapse' do
      create_federated_workspace

      dispatch(status: 'unpaid')

      expect_lapsed_on_lower_plan
    end

    it 'applies it although the event of the downgrade failed' do
      create_federated_workspace
      earlier = Time.now.to_i - 60
      lapse   = earlier + 10
      allow(Stripe::Product).to receive(:retrieve).and_raise(Stripe::APIConnectionError.new('unreachable'))
      expect { dispatch(created: earlier) }.to raise_error(Stripe::APIConnectionError)
      expect { dispatch(status: 'unpaid', created: lapse) }.to raise_error(Stripe::APIConnectionError)
      allow(Stripe::Product).to receive(:retrieve)
        .and_return(build_stripe_product(id: 'prod_other_region', metadata: product_metadata))

      expect(dispatch(created: earlier)).to eq(:superseded)
      dispatch(status: 'unpaid', created: lapse)

      expect_lapsed_on_lower_plan
    end

    it 'applies the plan with a pause, also when the event of the downgrade failed' do
      create_federated_workspace
      earlier = Time.now.to_i - 60
      pause   = { type: 'customer.subscription.paused', status: 'paused', created: earlier + 10 }
      allow(Stripe::Product).to receive(:retrieve).and_raise(Stripe::APIConnectionError.new('unreachable'))
      expect { dispatch(created: earlier) }.to raise_error(Stripe::APIConnectionError)
      expect { dispatch(**pause) }.to raise_error(Stripe::APIConnectionError)
      allow(Stripe::Product).to receive(:retrieve)
        .and_return(build_stripe_product(id: 'prod_other_region', metadata: product_metadata))

      expect(dispatch(created: earlier)).to eq(:superseded)
      dispatch(**pause)

      @organization.refresh!
      expect(@organization.subscription_status).to eq('paused')
      expect(@organization.planid).to eq(current_plan)
      expect(@organization.can?('custom_branding')).to be(false)
    end

    it 'applies it when the owner of the workspace has not proven the mailbox' do
      create_federated_workspace
      allow_any_instance_of(Onetime::Customer).to receive(:federation_claim_deferred?).and_return(true)

      dispatch(status: 'unpaid')

      expect_lapsed_on_lower_plan
    end
  end

  # The claim must not use up a record that it cannot deliver.
  context 'when this region does not have the plan of a pending record' do
    let(:current_plan) { 'not_in_this_region_v1' }

    it 'keeps the record and applies it once the plan is there' do
      dispatch
      create_workspace

      expect(pending_record.planid).to eq(current_plan)
      expect(@organization.planid).not_to eq(current_plan)
      expect(@organization.subscription_federated?).to be(false)

      available = Billing::Plan.load('identity_plus_v1')
      allow(Billing::Plan).to receive(:load).and_call_original
      allow(Billing::Plan).to receive(:load).with(current_plan).and_return(available)

      expect(Auth::Operations::EnsureDefaultWorkspace.claim_pending_federation_for(@customer)).to be(true)

      @organization.refresh!
      expect(@organization.planid).to eq(current_plan)
      expect(@organization.can?('custom_branding')).to be(true)
      expect(pending_record).to be_nil
    end

    it 'lets the next event for the subscription deliver the plan' do
      dispatch
      create_workspace

      available = Billing::Plan.load('identity_plus_v1')
      allow(Billing::Plan).to receive(:load).and_call_original
      allow(Billing::Plan).to receive(:load).with(current_plan).and_return(available)

      expect(dispatch).to eq(:federated_only)

      @organization.refresh!
      expect(@organization.planid).to eq(current_plan)
      expect(@organization.can?('custom_branding')).to be(true)
    end
  end

  context 'when Stripe cannot return the product' do
    before do
      allow(Stripe::Product).to receive(:retrieve).and_raise(Stripe::APIConnectionError.new('unreachable'))
    end

    it 'raises so the event is retried, and changes nothing' do
      create_federated_workspace

      expect { dispatch(status: 'past_due') }.to raise_error(Stripe::APIConnectionError)

      @organization.refresh!
      expect(@organization.subscription_status).to eq('active')
      expect(@organization.planid).to eq(checkout_plan)
      expect(pending_record).to be_nil
    end

    it 'still records the loss of eligibility for an existing workspace' do
      create_federated_workspace

      expect { dispatch(status: 'unpaid') }.to raise_error(Stripe::APIConnectionError)

      @organization.refresh!
      expect(@organization.subscription_status).to eq('unpaid')
      expect(@organization.paid?).to be(false)
    end

    it 'still records the loss of eligibility in a pending record' do
      Billing::PendingFederatedSubscription.new(
        email_hash: email_hash, subscription_status: 'active', planid: current_plan, received_at: Time.now.to_i.to_s,
      ).save

      expect { dispatch(status: 'unpaid') }.to raise_error(Stripe::APIConnectionError)

      expect(pending_record.subscription_status).to eq('unpaid')
      create_workspace
      expect(@organization.subscription_federated?).to be(false)
    end

    it 'still removes access on a pause' do
      create_federated_workspace

      expect { dispatch(type: 'customer.subscription.paused', status: 'paused') }
        .to raise_error(Stripe::APIConnectionError)

      @organization.refresh!
      expect(@organization.subscription_status).to eq('paused')
    end

    it 'still removes access on a cancellation' do
      create_federated_workspace

      dispatch(type: 'customer.subscription.deleted', status: 'canceled')

      @organization.refresh!
      expect(@organization.planid).to eq('free_v1')
    end
  end
end
