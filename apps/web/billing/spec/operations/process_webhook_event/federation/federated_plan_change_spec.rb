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
  let(:product_metadata) { { 'plan_id' => current_plan } }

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
    @organization&.destroy! rescue nil
    @customer&.destroy! rescue nil
  end

  def pending_record
    Billing::PendingFederatedSubscription.find_by_email_hash(email_hash)
  end

  def dispatch(type: 'customer.subscription.updated', status: 'active', price: 'price_other_region', metadata_plan: checkout_plan)
    event = Stripe::Event.construct_from({
      id: "evt_plan_change_#{SecureRandom.hex(8)}",
      object: 'event',
      type: type,
      created: Time.now.to_i,
      data: {
        object: {
          id: stripe_subscription_id,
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
    let(:product_metadata) { {} }

    it 'falls back to the subscription metadata' do
      create_federated_workspace

      dispatch(metadata_plan: 'identity_plus_v1')

      @organization.refresh!
      expect(@organization.planid).to eq('identity_plus_v1')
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

    it 'still removes access on a pause' do
      create_federated_workspace

      dispatch(type: 'customer.subscription.paused', status: 'paused')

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
