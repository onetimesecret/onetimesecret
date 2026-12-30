# spec/unit/billing/currency_migration_service_spec.rb
#
# frozen_string_literal: true

# Unit tests for Billing::CurrencyMigrationService module.
#
# Tests currency conflict detection, diagnostic assessment, and
# migration execution (graceful and immediate paths).
#
# Run: tests/lanes/run unit

require 'spec_helper'

require_relative '../../../apps/web/billing/lib/currency_migration_service'
require_relative '../../../apps/web/billing/lib/stripe_client'

RSpec.describe Billing::CurrencyMigrationService, billing: true do
  # =========================================================================
  # Detection
  # =========================================================================

  describe '.currency_conflict?' do
    it 'returns true for Stripe currency conflict error' do
      error = Stripe::InvalidRequestError.new(
        'You cannot combine currencies on a single customer. This customer has had a subscription or payment in eur, but you are trying to pay in cad.',
        'currency'
      )
      expect(described_class.currency_conflict?(error)).to be true
    end

    it 'returns true for payment variant wording' do
      error = Stripe::InvalidRequestError.new(
        'You cannot combine currencies on a single customer. This customer has had a payment in gbp, but you are trying to charge in cad.',
        'currency'
      )
      expect(described_class.currency_conflict?(error)).to be true
    end

    it 'returns true for new format (active objects, currency at end)' do
      error = Stripe::InvalidRequestError.new(
        'You cannot combine currencies on a single customer. This customer has an active subscription, subscription schedule, discount, quote, invoice item or active subscription mode checkout session with currency cad.',
        'currency'
      )
      expect(described_class.currency_conflict?(error)).to be true
    end

    it 'returns false for non-currency Stripe errors' do
      error = Stripe::InvalidRequestError.new(
        'No such price: price_abc123',
        'price'
      )
      expect(described_class.currency_conflict?(error)).to be false
    end

    it 'returns false for non-InvalidRequestError' do
      error = Stripe::APIError.new('Internal error')
      expect(described_class.currency_conflict?(error)).to be false
    end
  end

  describe '.parse_currency_conflict' do
    it 'extracts currency pair from error message' do
      error = Stripe::InvalidRequestError.new(
        'You cannot combine currencies on a single customer. This customer has had a subscription or payment in eur, but you are trying to pay in cad.',
        'currency'
      )

      result = described_class.parse_currency_conflict(error)

      expect(result).to eq(
        existing_currency: 'eur',
        requested_currency: 'cad'
      )
    end

    it 'handles uppercase currencies in message' do
      error = Stripe::InvalidRequestError.new(
        'This customer has had a subscription or payment in EUR, but you are trying to pay in CAD.',
        'currency'
      )

      result = described_class.parse_currency_conflict(error)

      expect(result[:existing_currency]).to eq('eur')
      expect(result[:requested_currency]).to eq('cad')
    end

    it 'extracts existing currency from new format and returns nil requested without hint' do
      error = Stripe::InvalidRequestError.new(
        'You cannot combine currencies on a single customer. This customer has an active subscription, subscription schedule, discount, quote, invoice item or active subscription mode checkout session with currency eur.',
        'currency'
      )

      result = described_class.parse_currency_conflict(error)

      expect(result[:existing_currency]).to eq('eur')
      expect(result[:requested_currency]).to be_nil
    end

    it 'uses requested_currency_hint for new format that omits requested currency' do
      error = Stripe::InvalidRequestError.new(
        'You cannot combine currencies on a single customer. This customer has an active subscription, subscription schedule, discount, quote, invoice item or active subscription mode checkout session with currency eur.',
        'currency'
      )

      result = described_class.parse_currency_conflict(error, requested_currency_hint: 'CAD')

      expect(result[:existing_currency]).to eq('eur')
      expect(result[:requested_currency]).to eq('cad')
    end

    it 'returns nil for non-matching error' do
      error = Stripe::InvalidRequestError.new('No such price', 'price')
      expect(described_class.parse_currency_conflict(error)).to be_nil
    end
  end

  # =========================================================================
  # Diagnostics
  # =========================================================================

  describe '.assess_migration' do
    let(:customer_id) { 'cus_test_123' }
    let(:org) do
      double('Organization',
        stripe_customer_id: customer_id,
        stripe_subscription_id: 'sub_123',
      )
    end
    let(:mock_customer) do
      Stripe::Customer.construct_from({
        id: customer_id,
        balance: 0,
      })
    end
    let(:target_price_id) { 'price_cad_456' }
    let(:target_plan) do
      double('Plan',
        name: 'Plus Monthly (USD)',
        prices_hash: {
          'month' => { 'stripe_price_id' => target_price_id, 'amount' => '2900' },
        },
      )
    end

    let(:current_plan) { double(name: 'Plus Monthly (EUR)') }

    before do
      allow(Stripe::Customer).to receive(:retrieve).with(customer_id).and_return(mock_customer)
      allow(::Billing::Plan).to receive(:find_by_stripe_price_id).with(target_price_id).and_return(target_plan)
      allow(::Billing::Plan).to receive(:find_by_stripe_price_id).with('price_eur').and_return(current_plan)
    end

    context 'with active subscription and clean state' do
      let(:subscription) do
        Stripe::Subscription.construct_from({
          id: 'sub_123', object: 'subscription', customer: customer_id,
          status: 'active', currency: 'eur',
          cancel_at_period_end: false, discounts: [],
          items: { data: [{ price: { id: 'price_eur', unit_amount: 2900, recurring: { interval: 'month' } }, current_period_end: (Time.now + 30 * 86400).to_i }] },
          metadata: {},
        })
      end

      before do
        allow(Stripe::Subscription).to receive(:retrieve)
          .with({ id: 'sub_123', expand: ['discounts'] }).and_return(subscription)
        allow(Stripe::Checkout::Session).to receive(:list).and_return(double(data: []))
        allow(Stripe::InvoiceItem).to receive(:list).and_return(double(data: []))
      end

      it 'returns can_migrate true with no blockers' do
        result = described_class.assess_migration(org, 'eur', 'cad', target_price_id)

        expect(result[:can_migrate]).to be true
        expect(result[:blockers]).to be_empty
        expect(result[:current_plan]).not_to be_nil
        expect(result[:existing_currency]).to eq('eur')
        expect(result[:requested_currency]).to eq('cad')
      end

      it 'builds current_plan from subscription' do
        result = described_class.assess_migration(org, 'eur', 'cad', target_price_id)

        expect(result[:current_plan][:current_period_end]).to be_a(Integer)
        expect(result[:current_plan][:cancel_at_period_end]).to be false
      end

      it 'builds requested_plan from catalog' do
        result = described_class.assess_migration(org, 'eur', 'cad', target_price_id)

        expect(result[:requested_plan][:name]).to eq('Plus Monthly (USD)')
        expect(result[:requested_plan][:price_id]).to eq(target_price_id)
      end

      it 'shows the current subscription in whole won when switching to Canadian dollars' do
        subscription.currency = 'krw'
        price                 = subscription.items.data.first.price
        price.unit_amount     = 15_000

        result = described_class.assess_migration(org, 'krw', 'cad', target_price_id)

        expect(result[:current_plan][:price_formatted]).to eq('KRW 15000/mo')
      end
    end

    [
      ['jpy', 'month', 5_000, '¥5000/mo'],
      ['JPY', 'year', 50_000, '¥50000/yr'],
      ['krw', 'month', 15_000, 'KRW 15000/mo'],
      ['cad', 'year', 50_025, 'CA$500.25/yr'],
      ['isk', 'month', 50_000, 'ISK 500.00/mo'],
      ['ugx', 'year', 5_000_000, 'UGX 50000.00/yr'],
    ].each do |currency, interval, amount, expected|
      it "quotes the selected #{currency} price per #{interval} without an active subscription" do
        allow(org).to receive(:stripe_subscription_id).and_return(nil)
        allow(Stripe::InvoiceItem).to receive(:list).and_return(double(data: []))

        price_id = "price_#{currency}_#{interval}"
        prices   = { interval => { 'stripe_price_id' => price_id, 'amount' => amount.to_s } }
        plan     = double(name: 'Team Plus', prices_hash: prices)
        allow(Billing::Plan).to receive(:find_by_stripe_price_id).with(price_id).and_return(plan)

        result = described_class.assess_migration(org, 'eur', currency, price_id)

        expect(result[:requested_plan]).to include(price_formatted: expected, price_id: price_id)
      end
    end

    context 'with past_due subscription' do
      let(:subscription) do
        Stripe::Subscription.construct_from({
          id: 'sub_123', object: 'subscription', customer: customer_id,
          status: 'past_due', currency: 'eur',
          cancel_at_period_end: false, discounts: [],
          items: { data: [{ price: { id: 'price_eur', unit_amount: 2900, recurring: { interval: 'month' } }, current_period_end: (Time.now + 30 * 86400).to_i }] },
          metadata: {},
        })
      end

      before do
        allow(Stripe::Subscription).to receive(:retrieve)
          .with({ id: 'sub_123', expand: ['discounts'] }).and_return(subscription)
        allow(Stripe::Checkout::Session).to receive(:list).and_return(double(data: []))
        allow(Stripe::InvoiceItem).to receive(:list).and_return(double(data: []))
      end

      it 'blocks migration' do
        result = described_class.assess_migration(org, 'eur', 'cad', target_price_id)

        expect(result[:can_migrate]).to be false
        expect(result[:blockers]).to include(/past_due/)
      end
    end

    context 'with non-zero credit balance' do
      let(:subscription) do
        Stripe::Subscription.construct_from({
          id: 'sub_123', object: 'subscription', customer: customer_id,
          status: 'active', currency: 'eur',
          cancel_at_period_end: false, discounts: [],
          items: { data: [{ price: { id: 'price_eur', unit_amount: 2900, recurring: { interval: 'month' } }, current_period_end: (Time.now + 30 * 86400).to_i }] },
          metadata: {},
        })
      end

      before do
        allow(mock_customer).to receive(:balance).and_return(-5000)
        allow(Stripe::Subscription).to receive(:retrieve)
          .with({ id: 'sub_123', expand: ['discounts'] }).and_return(subscription)
        allow(Stripe::Checkout::Session).to receive(:list).and_return(double(data: []))
        allow(Stripe::InvoiceItem).to receive(:list).and_return(double(data: []))
      end

      it 'warns about credit balance' do
        result = described_class.assess_migration(org, 'eur', 'cad', target_price_id)

        expect(result[:warnings][:has_credit_balance]).to be true
        expect(result[:warnings][:credit_balance_amount]).to eq(-5000)
      end
    end

    context 'with pending invoice items in old currency' do
      let(:subscription) do
        Stripe::Subscription.construct_from({
          id: 'sub_123', object: 'subscription', customer: customer_id,
          status: 'active', currency: 'eur',
          cancel_at_period_end: false, discounts: [],
          items: { data: [{ price: { id: 'price_eur', unit_amount: 2900, recurring: { interval: 'month' } }, current_period_end: (Time.now + 30 * 86400).to_i }] },
          metadata: {},
        })
      end

      before do
        allow(Stripe::Subscription).to receive(:retrieve)
          .with({ id: 'sub_123', expand: ['discounts'] }).and_return(subscription)
        allow(Stripe::Checkout::Session).to receive(:list).and_return(double(data: []))

        items = [
          double(id: 'ii_1', currency: 'eur', amount: 500),
          double(id: 'ii_2', currency: 'eur', amount: 300),
        ]
        allow(Stripe::InvoiceItem).to receive(:list).and_return(double(data: items))
      end

      it 'warns about pending items' do
        result = described_class.assess_migration(org, 'eur', 'cad', target_price_id)

        expect(result[:warnings][:has_pending_invoice_items]).to be true
      end
    end

    context 'with amount-off coupon in old currency' do
      let(:subscription) do
        Stripe::Subscription.construct_from({
          id: 'sub_123', object: 'subscription', customer: customer_id,
          status: 'active', currency: 'eur',
          cancel_at_period_end: false,
          discounts: [{ coupon: { id: 'coupon_10_eur', amount_off: 1000, currency: 'eur', name: '10 EUR off' } }],
          items: { data: [{ price: { id: 'price_eur', unit_amount: 2900, recurring: { interval: 'month' } }, current_period_end: (Time.now + 30 * 86400).to_i }] },
          metadata: {},
        })
      end

      before do
        allow(Stripe::Subscription).to receive(:retrieve)
          .with({ id: 'sub_123', expand: ['discounts'] }).and_return(subscription)
        allow(Stripe::Checkout::Session).to receive(:list).and_return(double(data: []))
        allow(Stripe::InvoiceItem).to receive(:list).and_return(double(data: []))
      end

      it 'warns about incompatible coupon' do
        result = described_class.assess_migration(org, 'eur', 'cad', target_price_id)

        expect(result[:warnings][:has_incompatible_coupons]).to be true
      end

      it 'retrieves the subscription once with discounts expanded' do
        described_class.assess_migration(org, 'eur', 'cad', target_price_id)

        expect(Stripe::Subscription).to have_received(:retrieve)
          .with({ id: 'sub_123', expand: ['discounts'] }).once
      end
    end

    # Regression: without expand: ['discounts'], clover returns bare discount
    # ID strings; `discount&.coupon` on a String raised NoMethodError.
    context 'with unexpanded discount ID strings (clover regression)' do
      let(:subscription) do
        Stripe::Subscription.construct_from({
          id: 'sub_123', object: 'subscription', customer: customer_id,
          status: 'active', currency: 'eur',
          cancel_at_period_end: false,
          discounts: ['di_123'],
          items: { data: [{ price: { id: 'price_eur', unit_amount: 2900, recurring: { interval: 'month' } }, current_period_end: (Time.now + 30 * 86400).to_i }] },
          metadata: {},
        })
      end

      before do
        allow(Stripe::Subscription).to receive(:retrieve)
          .with({ id: 'sub_123', expand: ['discounts'] }).and_return(subscription)
        allow(Stripe::Checkout::Session).to receive(:list).and_return(double(data: []))
        allow(Stripe::InvoiceItem).to receive(:list).and_return(double(data: []))
      end

      it 'does not raise and reports no incompatible coupons' do
        result = nil
        expect do
          result = described_class.assess_migration(org, 'eur', 'cad', target_price_id)
        end.not_to raise_error
        expect(result[:warnings][:has_incompatible_coupons]).to be false
      end
    end

    context 'when the subscription was deleted between check and retrieve' do
      before do
        allow(Stripe::Subscription).to receive(:retrieve)
          .and_raise(Stripe::InvalidRequestError.new(
            'No such subscription: sub_123', 'id', code: 'resource_missing'
          ))
        allow(Stripe::InvoiceItem).to receive(:list).and_return(double(data: []))
      end

      it 'treats it as no subscription instead of raising' do
        result = described_class.assess_migration(org, 'eur', 'cad', target_price_id)

        expect(result[:current_plan]).to be_nil
        expect(result[:warnings][:has_incompatible_coupons]).to be false
      end
    end

    context 'when the subscription retrieve fails for another reason' do
      before do
        allow(Stripe::Subscription).to receive(:retrieve)
          .and_raise(Stripe::InvalidRequestError.new(
            'Invalid array', 'expand', code: 'parameter_invalid_empty'
          ))
      end

      it 're-raises instead of assessing a clean migration' do
        expect do
          described_class.assess_migration(org, 'eur', 'cad', target_price_id)
        end.to raise_error(Stripe::InvalidRequestError, /Invalid array/)
      end
    end

    context 'with empty discounts array (Stripe API regression)' do
      let(:subscription) do
        Stripe::Subscription.construct_from({
          id: 'sub_123', object: 'subscription', customer: customer_id,
          status: 'active', currency: 'eur',
          cancel_at_period_end: false,
          discounts: [],
          items: { data: [{ price: { id: 'price_eur', unit_amount: 2900, recurring: { interval: 'month' } }, current_period_end: (Time.now + 30 * 86400).to_i }] },
          metadata: {},
        })
      end

      before do
        allow(Stripe::Subscription).to receive(:retrieve)
          .with({ id: 'sub_123', expand: ['discounts'] }).and_return(subscription)
        allow(Stripe::Checkout::Session).to receive(:list).and_return(double(data: []))
        allow(Stripe::InvoiceItem).to receive(:list).and_return(double(data: []))
      end

      it 'does not warn about incompatible coupons' do
        result = described_class.assess_migration(org, 'eur', 'cad', target_price_id)

        expect(result[:warnings][:has_incompatible_coupons]).to be false
      end
    end

    context 'with percentage coupon in discounts array (Stripe API regression)' do
      let(:subscription) do
        Stripe::Subscription.construct_from({
          id: 'sub_123', object: 'subscription', customer: customer_id,
          status: 'active', currency: 'eur',
          cancel_at_period_end: false,
          discounts: [{ coupon: { id: 'coupon_20pct', percent_off: 20, amount_off: nil, currency: nil, name: '20% off' } }],
          items: { data: [{ price: { id: 'price_eur', unit_amount: 2900, recurring: { interval: 'month' } }, current_period_end: (Time.now + 30 * 86400).to_i }] },
          metadata: {},
        })
      end

      before do
        allow(Stripe::Subscription).to receive(:retrieve)
          .with({ id: 'sub_123', expand: ['discounts'] }).and_return(subscription)
        allow(Stripe::Checkout::Session).to receive(:list).and_return(double(data: []))
        allow(Stripe::InvoiceItem).to receive(:list).and_return(double(data: []))
      end

      it 'does not warn about percentage coupons' do
        result = described_class.assess_migration(org, 'eur', 'cad', target_price_id)

        expect(result[:warnings][:has_incompatible_coupons]).to be false
      end
    end
  end

  # =========================================================================
  # Migration Execution
  # =========================================================================

  describe '.execute_graceful_migration' do
    let(:org) do
      double('Organization',
        objid: 'org_obj_123',
        extid: 'org_ext_123',
        stripe_customer_id: 'cus_123',
        stripe_subscription_id: 'sub_123',
      )
    end

    let(:period_end) { (Time.now + 30 * 86400).to_i }

    let(:subscription) do
      Stripe::Subscription.construct_from({
        id: 'sub_123', object: 'subscription',
        customer: 'cus_123', status: 'active', currency: 'eur',
        cancel_at_period_end: false,
        items: { data: [{ id: 'si_123', price: { id: 'price_eur_123', unit_amount: 2900, recurring: { interval: 'month' } }, current_period_end: period_end }] },
        metadata: {},
      })
    end

    before do
      allow(Stripe::Subscription).to receive(:retrieve).with('sub_123').and_return(subscription)
      allow(Stripe::Subscription).to receive(:update).and_return(subscription)
      allow(Stripe::Checkout::Session).to receive(:list).and_return(double(data: []))
      allow(org).to receive(:set_currency_migration_intent!)
    end

    it 'cancels at period end and stores migration intent' do
      result = described_class.execute_graceful_migration(org, 'price_cad_456')

      expect(Stripe::Subscription).to have_received(:update).with(
        'sub_123',
        hash_including(cancel_at_period_end: true)
      )
      expect(org).to have_received(:set_currency_migration_intent!).with('price_cad_456', period_end)
      expect(result[:success]).to be true
      expect(result[:migration][:mode]).to eq('graceful')
      expect(result[:migration][:cancel_at]).to eq(period_end)
    end

    it 'expires orphaned checkout sessions before migration' do
      orphaned = double(id: 'cs_orphaned')
      allow(Stripe::Checkout::Session).to receive(:list).and_return(double(data: [orphaned]))
      allow(Stripe::Checkout::Session).to receive(:expire)

      described_class.execute_graceful_migration(org, 'price_cad_456')

      expect(Stripe::Checkout::Session).to have_received(:expire).with('cs_orphaned')
    end
  end

  describe '.execute_immediate_migration' do
    let(:verified) { true }
    let(:owner) { double(extid: 'cust_ext_456', mailbox_verified?: verified, email: 'owner@example.com') }
    let(:org) do
      instance_double(Onetime::Organization,
        objid: 'org_obj_123',
        extid: 'org_ext_123',
        stripe_customer_id: 'cus_123',
        stripe_subscription_id: 'sub_123',
        federation_owner: owner,
      )
    end

    let(:period_start) { (Time.now - 15 * 86400).to_i }
    let(:period_end) { (Time.now + 15 * 86400).to_i }

    let(:subscription) do
      Stripe::Subscription.construct_from({
        id: 'sub_123', object: 'subscription',
        customer: 'cus_123', status: 'active', currency: 'eur',
        items: { data: [{ id: 'si_123', price: { id: 'price_eur', unit_amount: 2900 }, current_period_start: period_start, current_period_end: period_end }] },
        metadata: {},
      })
    end

    let(:checkout_session) do
      double(id: 'cs_new_123', url: 'https://checkout.stripe.com/c/pay/cs_new_123')
    end

    let(:stripe_client)                { double('StripeClient', create: checkout_session) }
    let(:automatic_tax)                { false }
    let(:payment_method_configuration) { nil }

    let(:proration_preview) do
      Stripe::Invoice.construct_from({
        id: 'in_preview',
        lines: { data: [
          { amount: -1450, description: 'Unused time on Plus Monthly' },
          { amount: 0, description: 'Remaining time on Plus Monthly' },
        ] },
      })
    end

    before do
      allow(Stripe::Subscription).to receive(:retrieve).with('sub_123').and_return(subscription)
      allow(Stripe::Subscription).to receive(:cancel).and_return(subscription)
      allow(Stripe::Checkout::Session).to receive(:list).and_return(double(data: []))
      allow(Stripe::InvoiceItem).to receive(:list).and_return(double(data: []))
      allow(Stripe::Invoice).to receive(:list).and_return(double(data: []))
      allow(Stripe::Invoice).to receive(:create_preview).and_return(proration_preview)
      allow(Billing::StripeClient).to receive(:new).and_return(stripe_client)
      allow(Onetime.billing_config).to receive_messages(
        automatic_tax?: automatic_tax,
        payment_method_configuration: payment_method_configuration,
      )
      allow(org).to receive(:clear_currency_migration_intent!)
    end

    it 'cancels subscription and creates new checkout' do
      result = described_class.execute_immediate_migration(
        org, 'price_cad_456',
        success_url: 'https://example.com/success',
        cancel_url: 'https://example.com/cancel',
      )

      expect(Stripe::Subscription).to have_received(:cancel).with(
        'sub_123',
        hash_including(metadata: hash_including(currency_migration: 'immediate'))
      )
      expect(result[:success]).to be true
      expect(result[:migration][:mode]).to eq('immediate')
      expect(result[:migration][:checkout_url]).to include('stripe.com')
      expect(result[:migration][:refund_amount]).to be_a(Integer)
      expect(result[:migration][:refund_formatted]).to be_a(String)
    end

    [true, false].each do |proof|
      context "with mailbox verification #{proof}" do
        let(:verified) { proof }

        it 'resolves the first subscription event without trusting the previous owner' do
          hashes = Onetime::Utils::EmailHash
          allow(hashes).to receive(:configured_secret).and_return('test-secret')
          previous_customer = double(metadata: { 'account_email_hash' => hashes.compute('previous@example.com') })
          expect(stripe_client).to receive(:create) do |_, params|
            metadata = params.fetch(:subscription_data).fetch(:metadata).transform_keys(&:to_s)
            expect(metadata.fetch('account_email_hash')).to eq(proof ? hashes.compute(owner.email) : 'unverified')
            expect(hashes.subscription_identity(double(metadata: metadata), previous_customer)).to eq(hashes.for_account(owner))
            checkout_session
          end
          described_class.execute_immediate_migration(org, 'price_cad_456', success_url: 'https://example.com/success', cancel_url: 'https://example.com/cancel')
        end
      end
    end

    it 'clears migration intent after completion' do
      described_class.execute_immediate_migration(
        org, 'price_cad_456',
        success_url: 'https://example.com/success',
        cancel_url: 'https://example.com/cancel',
      )

      expect(org).to have_received(:clear_currency_migration_intent!)
    end

    it 'never picks up a new subscription during checkout-only preflight', :aggregate_failures do
      allow(org).to receive(:stripe_subscription_id).and_return(nil, 'sub_123')
      allow(Onetime.billing_config).to receive(:currency).and_return('usd')

      urls   = { success_url: 'https://example.com/success', cancel_url: 'https://example.com/cancel' }
      result = described_class.execute_immediate_migration(org, 'price_cad_456', checkout_only: true, **urls)

      expect(Stripe::Subscription).not_to have_received(:cancel)
      expect(result[:success]).to be true
    end

    it 'works when org has no active subscription' do
      allow(org).to receive(:stripe_subscription_id).and_return(nil)
      allow(Onetime.billing_config).to receive(:currency).and_return('usd')

      result = described_class.execute_immediate_migration(
        org, 'price_cad_456',
        success_url: 'https://example.com/success',
        cancel_url: 'https://example.com/cancel',
      )

      expect(Stripe::Subscription).not_to have_received(:cancel)
      expect(result[:success]).to be true
      expect(result[:migration][:refund_amount]).to eq(0)
      expect(result[:migration][:refund_failed]).to be false
      # No subscription to take a currency from — falls back to the
      # configured billing currency, not a hardcoded one
      expect(result[:migration][:refund_formatted]).to eq('USD 0.00')
    end

    context 'with a paid invoice eligible for a prorated refund' do
      # Clover-shaped invoice: no payment_intent reader. Must be a real
      # Stripe::Invoice (not a bare double) so the gem's breaking-change
      # guard for payment_intent access stays armed.
      let(:paid_invoice) do
        Stripe::Invoice.construct_from({
          id: 'in_123', object: 'invoice',
          customer: 'cus_123', status: 'paid',
          amount_paid: 2900, currency: 'eur',
        })
      end
      # Amount differs from the computed credit (e.g. tax adjustments) to
      # prove the response reports what actually moved
      let(:credit_note) { double(id: 'cn_123', amount: 1425) }

      before do
        allow(Stripe::Invoice).to receive(:list)
          .with(hash_including(status: 'paid'))
          .and_return(double(data: [paid_invoice]))
        allow(stripe_client).to receive(:create)
          .with(Stripe::CreditNote, anything).and_return(credit_note)
      end

      def execute
        described_class.execute_immediate_migration(
          org, 'price_cad_456',
          success_url: 'https://example.com/success',
          cancel_url: 'https://example.com/cancel',
        )
      end

      # Basil (2025-03-31) moved subscription_items/subscription_proration_*
      # into subscription_details; the old top-level params are rejected under
      # the pinned clover version and silently fell back to manual math.
      it 'requests the proration preview with the subscription_details shape' do
        execute

        expect(Stripe::Invoice).to have_received(:create_preview).with(
          customer: 'cus_123',
          subscription: 'sub_123',
          subscription_details: {
            items: [{ id: 'si_123', deleted: true }],
            proration_behavior: 'create_prorations',
            proration_date: kind_of(Integer),
          },
        )
      end

      it 'issues a credit note refund against the subscription invoice' do
        result = execute

        expect(stripe_client).to have_received(:create).with(
          Stripe::CreditNote,
          {
            invoice: 'in_123',
            amount: 1450,
            refund_amount: 1450,
            memo: kind_of(String),
            metadata: { reason: 'currency_migration_proration' },
          },
        )
        expect(result[:migration][:refund_amount]).to eq(1425)
        expect(result[:migration][:refund_failed]).to be false
      end

      it 'displays the credit note amount in whole yen without changing the numeric refund' do
        subscription.currency = 'jpy'
        paid_invoice.currency = 'jpy'

        result = execute

        expect(result[:migration]).to include(refund_amount: 1425, refund_formatted: '¥1425')
      end

      it 'targets the migrated subscription when listing paid invoices' do
        execute

        expect(Stripe::Invoice).to have_received(:list).with(
          hash_including(customer: 'cus_123', subscription: 'sub_123', status: 'paid')
        )
      end

      context 'when Stripe rejects the credit note' do
        before do
          allow(stripe_client).to receive(:create)
            .with(Stripe::CreditNote, anything)
            .and_raise(Stripe::InvalidRequestError.new('Amount exceeds refundable amount', 'refund_amount'))
          allow(OT).to receive(:lw)
          allow(OT).to receive(:le)
        end

        it 'reports the failure instead of claiming a refund' do
          result = execute

          expect(result[:migration][:refund_failed]).to be true
          expect(result[:migration][:refund_amount]).to eq(0)
          expect(OT).to have_received(:le).with(/Prorated refund of 1450 failed/)
        end
      end

      # The old subscription is already cancelled by the time the credit note
      # is created — a transient Stripe failure here must not abort the
      # migration (HTTP 500 with no checkout URL and the intent never
      # cleared would strand the customer without a subscription).
      context 'when Stripe is unreachable during the credit note' do
        before do
          allow(stripe_client).to receive(:create)
            .with(Stripe::CreditNote, anything)
            .and_raise(Stripe::APIConnectionError.new('Connection to Stripe failed'))
          allow(OT).to receive(:lw)
          allow(OT).to receive(:le)
        end

        it 'proceeds with the checkout and reports the failed refund' do
          result = execute

          expect(result[:success]).to be true
          expect(result[:migration][:checkout_url]).to include('stripe.com')
          expect(result[:migration][:refund_failed]).to be true
          expect(result[:migration][:refund_amount]).to eq(0)
          expect(org).to have_received(:clear_currency_migration_intent!)
          expect(OT).to have_received(:lw)
            .with(/Stripe::APIConnectionError.*Connection to Stripe failed/)
        end
      end
    end

    # Deployment tax policy + pmc pin: shared with every other checkout path
    # (regression coverage for #4025 — this path previously built session
    # params inline without them).
    context 'when billing_config.automatic_tax? is enabled' do
      let(:automatic_tax) { true }

      it 'applies the deployment tax policy to the checkout session' do
        described_class.execute_immediate_migration(
          org, 'price_cad_456',
          success_url: 'https://example.com/success',
          cancel_url: 'https://example.com/cancel',
        )

        expect(stripe_client).to have_received(:create).with(
          Stripe::Checkout::Session,
          hash_including(
            automatic_tax: { enabled: true },
            billing_address_collection: 'required',
            tax_id_collection: { enabled: true },
            # customer_update is present because :customer is always bound
            # on this path (org.stripe_customer_id).
            customer_update: { address: 'auto' },
          ),
        )
      end
    end

    context 'when billing_config.payment_method_configuration is set' do
      let(:payment_method_configuration) { 'pmc_test_abc123' }

      it 'pins the session to the configured payment method configuration' do
        described_class.execute_immediate_migration(
          org, 'price_cad_456',
          success_url: 'https://example.com/success',
          cancel_url: 'https://example.com/cancel',
        )

        expect(stripe_client).to have_received(:create).with(
          Stripe::Checkout::Session,
          hash_including(payment_method_configuration: 'pmc_test_abc123'),
        )
      end
    end

    context 'when automatic tax is disabled and no pmc is configured' do
      it 'omits the tax and payment method configuration params' do
        described_class.execute_immediate_migration(
          org, 'price_cad_456',
          success_url: 'https://example.com/success',
          cancel_url: 'https://example.com/cancel',
        )

        expect(stripe_client).to have_received(:create) do |_resource, params|
          expect(params).not_to have_key(:automatic_tax)
          expect(params).not_to have_key(:billing_address_collection)
          expect(params).not_to have_key(:tax_id_collection)
          expect(params).not_to have_key(:customer_update)
          expect(params).not_to have_key(:payment_method_configuration)
        end
      end
    end

    it 'falls back to manual calculation when invoice preview fails' do
      allow(Stripe::Invoice).to receive(:create_preview)
        .and_raise(Stripe::InvalidRequestError.new('No such subscription', 'subscription'))
      paid_invoice = Stripe::Invoice.construct_from({
        id: 'in_123', object: 'invoice', customer: 'cus_123', status: 'paid',
      })
      allow(Stripe::Invoice).to receive(:list)
        .with(hash_including(status: 'paid'))
        .and_return(double(data: [paid_invoice]))
      allow(stripe_client).to receive(:create)
        .with(Stripe::CreditNote, anything)
        .and_return(double(id: 'cn_123', amount: 1450))
      allow(OT).to receive(:lw)

      result = described_class.execute_immediate_migration(
        org, 'price_cad_456',
        success_url: 'https://example.com/success',
        cancel_url: 'https://example.com/cancel',
      )

      # Manual calculation should produce a positive credit (halfway through
      # period) which drives the credit-note refund
      expect(stripe_client).to have_received(:create).with(
        Stripe::CreditNote,
        hash_including(refund_amount: (a_value > 0))
      )
      expect(result[:migration][:refund_amount]).to eq(1450)
      expect(result[:migration][:refund_failed]).to be false
      expect(OT).to have_received(:lw).with(/Invoice preview failed/)
    end
  end
end
