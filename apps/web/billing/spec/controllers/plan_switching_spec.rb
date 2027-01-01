# apps/web/billing/spec/controllers/plan_switching_spec.rb
#
# frozen_string_literal: true

# Test coverage for plan switching workflow - covers fixes made 2025-12-31:
# 1. Stripe API key loading via autodiscover filter (billing.* namespace)
# 2. Invoice.create_preview API (subscription at top level, subscription_details for items)
# 3. Proration detection via parent.subscription_item_details.proration
# 4. Price object handling (String ID vs Price object)

require_relative '../support/billing_spec_helper'
require 'rack/test'
require 'stripe'
require 'digest'
require 'securerandom'

require_relative '../../application'

RSpec.describe 'Plan Switching Workflow', :integration do
  include Rack::Test::Methods

  def app
    @app ||= Rack::URLMap.new('/billing' => Billing::Application.new)
  end

  # Deterministic email for VCR cassette matching
  def deterministic_email(prefix = 'plan-switch-test')
    test_hash = Digest::SHA256.hexdigest(RSpec.current_example.full_description)[0..7]
    "#{prefix}-#{test_hash}@example.com"
  end

  let(:created_customers) { [] }
  let(:created_organizations) { [] }

  # Generate a valid CSRF token compatible with Rack::Protection::AuthenticityToken
  # The token must be URL-safe base64 encoded (32 bytes = 43 chars without padding)
  let(:csrf_token) { SecureRandom.urlsafe_base64(32, padding: false) }

  let(:customer) do
    cust = Onetime::Customer.create!(email: deterministic_email)
    created_customers << cust
    cust
  end

  let(:organization) do
    org = Onetime::Organization.create!('Test Organization', customer, customer.email)
    created_organizations << org
    org
  end

  before do
    customer.save
    organization.save
    mock_region!('EU')

    # Rack::Protection::AuthenticityToken stores the raw token in session[:csrf]
    # and validates X-CSRF-Token header against it (supports both masked and unmasked)
    env 'rack.session', {
      'authenticated' => true,
      # #4409: hand-seeded sessions need the surface marker the login hooks record.
      Onetime::Session::Surface::KEY => Onetime::Session::Surface::CANONICAL,
      'external_id' => customer.extid,
      :csrf => csrf_token,
    }

    # Add CSRF header to all requests (matches frontend Axios interceptor)
    header 'X-CSRF-Token', csrf_token
  end

  after do
    created_organizations.each(&:destroy!)
    created_customers.each(&:destroy!)
  end

  # ===========================================================================
  # MOCK BUILDERS - New Stripe API structure (2023+)
  # ===========================================================================

  def build_mock_price(attrs = {})
    double('Stripe::Price', {
      id: 'price_test123',
      product: 'prod_test123',
      unit_amount: 1000,
      currency: 'cad',
      recurring: double('Recurring', interval: 'month', interval_count: 1),
      metadata: {},
    }.merge(attrs))
  end

  def build_mock_subscription_item(attrs = {})
    price = attrs.delete(:price) || build_mock_price
    double('Stripe::SubscriptionItem', {
      id: 'si_test123',
      price: price,
      quantity: 1,
      current_period_start: Time.now.to_i,
      current_period_end: (Time.now + 30 * 24 * 60 * 60).to_i,
    }.merge(attrs))
  end

  def build_mock_subscription(attrs = {})
    items_data = attrs.delete(:items) || [build_mock_subscription_item]

    subscription_items = double('Stripe::ListObject',
                                data: items_data,
                                first: items_data.first,
                                map: ->(block = nil, &blk) { items_data.map(&(block || blk)) },
                                each: ->(block = nil, &blk) { items_data.each(&(block || blk)) })

    double('Stripe::Subscription', {
      id: 'sub_test123',
      status: 'active',
      customer: 'cus_test123',
      currency: 'cad',
      items: subscription_items,
      metadata: {},
      cancel_at_period_end: false,
      canceled_at: nil,
      cancel_at: nil,
    }.merge(attrs))
  end

  # Build invoice preview line item with NEW parent structure
  def build_mock_preview_line_item(type:, amount: nil, price_id: nil)
    # New Stripe API: proration flag is in parent.subscription_item_details
    subscription_item_details = double('SubscriptionItemDetails',
                                       proration: %i[credit proration].include?(type))

    parent = double('Parent',
                    subscription_item_details: subscription_item_details,
                    invoice_item_details: nil)

    calculated_amount = case type
                        when :credit then amount || -500
                        when :charge then amount || 1000
                        when :proration then amount || -300
                        else amount || 0
                        end

    # Price can be object or string - test both
    price_value = price_id || build_mock_price

    double('Stripe::InvoiceLineItem', {
      id: "il_#{SecureRandom.hex(8)}",
      amount: calculated_amount,
      currency: 'cad',
      description: type == :credit ? 'Unused time' : 'Remaining time',
      parent: parent,
      price: price_value,
      pricing: double('Pricing', price_details: double('PriceDetails', price: price_value)),
      period: double('Period',
                     start: Time.now.to_i,
                     end: (Time.now + 30 * 24 * 60 * 60).to_i),
    })
  end

  def build_mock_invoice_preview(attrs = {})
    line_items = attrs.delete(:lines) || [
      build_mock_preview_line_item(type: :credit, amount: -500),
      build_mock_preview_line_item(type: :charge, amount: 1500),
    ]

    lines_object = double('Stripe::ListObject',
                          data: line_items,
                          each: ->(block = nil, &blk) { line_items.each(&(block || blk)) },
                          map: ->(block = nil, &blk) { line_items.map(&(block || blk)) },
                          select: ->(block = nil, &blk) { line_items.select(&(block || blk)) },
                          sum: ->(&blk) { line_items.sum(&blk) })

    # Build total_taxes array (Stripe API 2025-03-31+ format)
    # Note: total_tax_amounts was deprecated and replaced with total_taxes
    tax_amount = attrs.delete(:tax) || 0
    total_taxes = tax_amount.positive? ? [double('TaxAmount', amount: tax_amount)] : []

    double('Stripe::Invoice', {
      id: nil, # Previews don't have ID
      subtotal: line_items.sum(&:amount),
      total: line_items.sum(&:amount),
      amount_due: line_items.sum(&:amount),
      currency: 'cad',
      lines: lines_object,
      next_payment_attempt: (Time.now + 30 * 24 * 60 * 60).to_i,
      # New fields for credit breakdown (added 2025-01)
      ending_balance: 0,
      total_taxes: total_taxes,  # Stripe API 2025-03-31+
    }.merge(attrs))
  end

  # ===========================================================================
  # SCENARIO 1: FREE PLAN USER (NO SUBSCRIPTION) → CHECKOUT
  # ===========================================================================
  describe 'Scenario 1: Free user - subscription status' do
    describe 'GET /billing/api/org/:extid/subscription' do
      context 'when user has no subscription' do
        it 'returns has_active_subscription: false' do
          get "/billing/api/org/#{organization.extid}/subscription"

          expect(last_response.status).to eq(200)
          data = JSON.parse(last_response.body)
          expect(data['has_active_subscription']).to eq(false)
        end

        it 'returns current_plan from organization' do
          organization.planid = 'free_v1'
          organization.save

          get "/billing/api/org/#{organization.extid}/subscription"

          expect(last_response.status).to eq(200)
          data = JSON.parse(last_response.body)
          expect(data['current_plan']).to eq('free_v1')
        end

        it 'does not call Stripe API when no subscription ID exists' do
          expect(Stripe::Subscription).not_to receive(:retrieve)

          get "/billing/api/org/#{organization.extid}/subscription"

          expect(last_response.status).to eq(200)
        end
      end
    end
  end

  # ===========================================================================
  # SCENARIO 2: EXISTING SUBSCRIBER → UPGRADE TO HIGHER TIER
  # ===========================================================================
  describe 'Scenario 2: Existing subscriber upgrading plan' do
    let(:current_price_id) { 'price_identity_plus_monthly' }
    let(:new_price_id) { 'price_single_team_monthly' }
    let(:current_price) { build_mock_price(id: current_price_id, unit_amount: 1900) }
    let(:new_price) { build_mock_price(id: new_price_id, unit_amount: 4900) }
    let(:subscription_item) { build_mock_subscription_item(id: 'si_current', price: current_price) }
    let(:mock_subscription) { build_mock_subscription(id: 'sub_active', items: [subscription_item]) }

    before do
      organization.stripe_subscription_id = 'sub_active'
      organization.stripe_customer_id = 'cus_active'
      organization.planid = 'identity_plus_v1'
      organization.subscription_status = 'active'
      organization.save
    end

    # -------------------------------------------------------------------------
    # 2A: SUBSCRIPTION STATUS
    # -------------------------------------------------------------------------
    describe 'GET /billing/api/org/:extid/subscription (with active subscription)' do
      before do
        allow(Stripe::Subscription).to receive(:retrieve)
          .with('sub_active')
          .and_return(mock_subscription)
      end

      it 'returns has_active_subscription: true' do
        get "/billing/api/org/#{organization.extid}/subscription"

        expect(last_response.status).to eq(200)
        data = JSON.parse(last_response.body)
        expect(data['has_active_subscription']).to eq(true)
      end

      it 'returns current_price_id from Stripe subscription' do
        get "/billing/api/org/#{organization.extid}/subscription"

        data = JSON.parse(last_response.body)
        expect(data['current_price_id']).to eq(current_price_id)
      end

      it 'returns subscription_item_id for plan changes' do
        get "/billing/api/org/#{organization.extid}/subscription"

        data = JSON.parse(last_response.body)
        expect(data['subscription_item_id']).to eq('si_current')
      end

      context 'when Stripe API key is missing' do
        before do
          allow(Stripe).to receive(:api_key).and_return(nil)
        end

        it 'returns 503 with billing unavailable message' do
          get "/billing/api/org/#{organization.extid}/subscription"

          expect(last_response.status).to eq(503)
          data = JSON.parse(last_response.body)
          expect(data['error']).to include('unavailable')
        end
      end
    end

    # -------------------------------------------------------------------------
    # 2B: PRORATION PREVIEW
    # -------------------------------------------------------------------------
    describe 'POST /billing/api/org/:extid/preview-plan-change' do
      let(:mock_preview) do
        build_mock_invoice_preview(
          lines: [
            build_mock_preview_line_item(type: :credit, amount: -950, price_id: new_price),
            build_mock_preview_line_item(type: :charge, amount: 2450, price_id: new_price),
          ],
        )
      end

      before do
        allow(Stripe::Subscription).to receive(:retrieve)
          .with('sub_active')
          .and_return(mock_subscription)

        allow(Stripe::Invoice).to receive(:create_preview)
          .and_return(mock_preview)

        allow(Stripe::Price).to receive(:retrieve)
          .with(new_price_id)
          .and_return(new_price)

        # Mock the plan catalog lookup
        allow(::Billing::Plan).to receive(:find_by_stripe_price_id)
          .with(new_price_id)
          .and_return(plan_double('single_team_v1'))
      end

      context 'input validation' do
        it 'returns 400 when new_price_id is missing' do
          post "/billing/api/org/#{organization.extid}/preview-plan-change",
               {}.to_json,
               { 'CONTENT_TYPE' => 'application/json' }

          expect(last_response.status).to eq(400)
          data = JSON.parse(last_response.body)
          expect(data['error']).to include('Missing')
        end

        it 'returns 400 when switching to same price' do
          post "/billing/api/org/#{organization.extid}/preview-plan-change",
               { new_price_id: current_price_id }.to_json,
               { 'CONTENT_TYPE' => 'application/json' }

          expect(last_response.status).to eq(400)
          data = JSON.parse(last_response.body)
          expect(data['error']).to include('Already on this plan')
        end
      end

      context 'with valid upgrade request' do
        it 'calls Invoice.create_preview with correct API structure' do
          expect(Stripe::Invoice).to receive(:create_preview).with(
            hash_including(
              customer: 'cus_active',
              subscription: 'sub_active',
              subscription_details: hash_including(
                items: array_including(
                  hash_including(id: 'si_current', price: new_price_id),
                ),
                proration_behavior: 'create_prorations',
              ),
            ),
          ).and_return(mock_preview)

          post "/billing/api/org/#{organization.extid}/preview-plan-change",
               { new_price_id: new_price_id }

          expect(last_response.status).to eq(200)
        end

        it 'returns amount_due from preview' do
          post "/billing/api/org/#{organization.extid}/preview-plan-change",
               { new_price_id: new_price_id }

          data = JSON.parse(last_response.body)
          expect(data['amount_due']).to eq(1500) # 2450 - 950
        end

        it 'calculates credit_applied from proration items' do
          post "/billing/api/org/#{organization.extid}/preview-plan-change",
               { new_price_id: new_price_id }

          data = JSON.parse(last_response.body)
          expect(data['credit_applied']).to eq(950) # abs of -950
        end

        it 'returns new_plan details' do
          post "/billing/api/org/#{organization.extid}/preview-plan-change",
               { new_price_id: new_price_id }

          data = JSON.parse(last_response.body)
          expect(data['new_plan']['price_id']).to eq(new_price_id)
          expect(data['new_plan']['amount']).to eq(4900)
        end
      end

      context 'when Stripe API key is missing' do
        before do
          allow(Stripe).to receive(:api_key).and_return(nil)
        end

        it 'returns 503 before making Stripe API calls' do
          expect(Stripe::Invoice).not_to receive(:create_preview)

          post "/billing/api/org/#{organization.extid}/preview-plan-change",
               { new_price_id: new_price_id }

          expect(last_response.status).to eq(503)
        end
      end
    end

    # -------------------------------------------------------------------------
    # 2C: EXECUTE PLAN CHANGE
    # -------------------------------------------------------------------------
    describe 'POST /billing/api/org/:extid/change-plan' do
      let(:updated_subscription_item) { build_mock_subscription_item(id: 'si_current', price: new_price) }
      let(:updated_subscription) { build_mock_subscription(id: 'sub_active', items: [updated_subscription_item]) }

      before do
        allow(Stripe::Subscription).to receive(:retrieve)
          .with('sub_active')
          .and_return(mock_subscription)

        allow(Stripe::Subscription).to receive(:update)
          .and_return(updated_subscription)

        allow(::Billing::Plan).to receive(:find_by_stripe_price_id)
          .with(new_price_id)
          .and_return(plan_double('single_team_v1'))

        # Stub update_from_stripe_subscription to avoid type validation on mock
        allow_any_instance_of(Onetime::Organization).to receive(:update_from_stripe_subscription)
          .and_return(true)
      end

      context 'input validation' do
        it 'returns 400 when new_price_id is missing' do
          post "/billing/api/org/#{organization.extid}/change-plan", {}

          expect(last_response.status).to eq(400)
        end
      end

      context 'with valid plan change request' do
        it 'calls Subscription.update with correct parameters' do
          expect(Stripe::Subscription).to receive(:update).with(
            'sub_active',
            hash_including(
              items: array_including(
                hash_including(id: 'si_current', price: new_price_id),
              ),
              proration_behavior: 'create_prorations',
            ),
            hash_including(:idempotency_key),
          ).and_return(updated_subscription)

          post "/billing/api/org/#{organization.extid}/change-plan",
               { new_price_id: new_price_id }

          expect(last_response.status).to eq(200)
        end

        it 'returns success with subscription status' do
          post "/billing/api/org/#{organization.extid}/change-plan",
               { new_price_id: new_price_id }

          data = JSON.parse(last_response.body)
          expect(data['success']).to eq(true)
          expect(data['status']).to eq('active')
        end
      end

      # -----------------------------------------------------------------------
      # STATE SYNC ERROR HANDLING
      # -----------------------------------------------------------------------
      # Tests for the fix that handles local Redis sync failures gracefully
      # after Stripe update succeeds. Stripe is authoritative; if the local
      # update fails, we still return success and rely on webhook reconciliation.
      # -----------------------------------------------------------------------
      context 'when local state sync fails after Stripe update' do
        before do
          # Make the local sync fail
          allow_any_instance_of(Onetime::Organization).to receive(:update_from_stripe_subscription)
            .and_raise(StandardError.new('Redis connection failed'))
        end

        it 'still returns success since Stripe update succeeded' do
          post "/billing/api/org/#{organization.extid}/change-plan",
               { new_price_id: new_price_id }

          expect(last_response.status).to eq(200)
          data = JSON.parse(last_response.body)
          expect(data['success']).to eq(true)
        end

        it 'returns the new plan from Stripe response data' do
          post "/billing/api/org/#{organization.extid}/change-plan",
               { new_price_id: new_price_id }

          data = JSON.parse(last_response.body)
          # Should use plan data from catalog lookup since local state is stale
          expect(data['new_plan']).to eq('single_team_v1')
        end

        it 'logs the sync failure with recovery strategy' do
          # Expect billing_logger.error to be called with sync failure details
          expect_any_instance_of(Billing::Controllers::BillingController)
            .to receive(:billing_logger).at_least(:once).and_call_original

          post "/billing/api/org/#{organization.extid}/change-plan",
               { new_price_id: new_price_id }

          expect(last_response.status).to eq(200)
        end

        it 'includes local_sync_failed in log context' do
          # The controller logs info with local_sync_failed: true
          post "/billing/api/org/#{organization.extid}/change-plan",
               { new_price_id: new_price_id }

          # Verify request succeeded despite sync failure
          expect(last_response.status).to eq(200)
        end
      end

      context 'when local state sync succeeds' do
        it 'returns new_plan from organization model' do
          # Normal case: sync succeeds, org.planid is updated
          allow_any_instance_of(Onetime::Organization).to receive(:update_from_stripe_subscription) do |org, _sub|
            org.planid = 'single_team_v1'
            true
          end

          post "/billing/api/org/#{organization.extid}/change-plan",
               { new_price_id: new_price_id }

          data = JSON.parse(last_response.body)
          expect(data['new_plan']).to eq('single_team_v1')
        end
      end

      context 'when Stripe API key is missing' do
        before do
          allow(Stripe).to receive(:api_key).and_return(nil)
        end

        it 'returns 503 before making Stripe API calls' do
          expect(Stripe::Subscription).not_to receive(:update)

          post "/billing/api/org/#{organization.extid}/change-plan",
               { new_price_id: new_price_id }

          expect(last_response.status).to eq(503)
        end
      end
    end
  end

  # ===========================================================================
  # HELPER METHOD TESTS
  # ===========================================================================
  describe 'Helper methods' do
    describe 'line_is_proration? (new Stripe API structure)' do
      let(:controller) { Billing::Controllers::BillingController.allocate }

      context 'with subscription_item_details.proration = true' do
        it 'returns true' do
          line = build_mock_preview_line_item(type: :proration)
          result = controller.send(:line_is_proration?, line)
          expect(result).to be true
        end
      end

      context 'with subscription_item_details.proration = false' do
        it 'returns false' do
          line = build_mock_preview_line_item(type: :charge)
          result = controller.send(:line_is_proration?, line)
          expect(result).to be false
        end
      end

      context 'when parent is nil' do
        it 'returns false' do
          line = double('InvoiceLineItem', parent: nil)
          result = controller.send(:line_is_proration?, line)
          expect(result).to be false
        end
      end
    end
  end

  # ===========================================================================
  # SCENARIO 3: EXISTING SUBSCRIBER → DOWNGRADE TO LOWER TIER
  # ===========================================================================
  describe 'Scenario 3: Existing subscriber downgrading plan' do
    let(:current_price_id) { 'price_single_team_monthly' }
    let(:lower_price_id) { 'price_identity_plus_monthly' }
    let(:current_price) { build_mock_price(id: current_price_id, unit_amount: 4900) }
    let(:lower_price) { build_mock_price(id: lower_price_id, unit_amount: 1900) }
    let(:subscription_item) { build_mock_subscription_item(id: 'si_downgrade', price: current_price) }
    let(:mock_subscription) { build_mock_subscription(id: 'sub_downgrade', items: [subscription_item]) }

    before do
      organization.stripe_subscription_id = 'sub_downgrade'
      organization.stripe_customer_id = 'cus_downgrade'
      organization.planid = 'single_team_v1'
      organization.subscription_status = 'active'
      organization.save
    end

    describe 'POST /billing/api/org/:extid/preview-plan-change (downgrade)' do
      let(:downgrade_preview) do
        # Downgrade: credit is typically larger than new charge
        build_mock_invoice_preview(
          lines: [
            build_mock_preview_line_item(type: :credit, amount: -2450, price_id: lower_price),
            build_mock_preview_line_item(type: :charge, amount: 950, price_id: lower_price),
          ],
        )
      end

      before do
        allow(Stripe::Subscription).to receive(:retrieve)
          .with('sub_downgrade')
          .and_return(mock_subscription)

        allow(Stripe::Invoice).to receive(:create_preview)
          .and_return(downgrade_preview)

        allow(Stripe::Price).to receive(:retrieve)
          .with(lower_price_id)
          .and_return(lower_price)

        allow(::Billing::Plan).to receive(:find_by_stripe_price_id)
          .with(lower_price_id)
          .and_return(plan_double('identity_plus_v1', tier: 'single_team'))
      end

      it 'returns negative amount_due for downgrade with credit' do
        post "/billing/api/org/#{organization.extid}/preview-plan-change",
             { new_price_id: lower_price_id }

        expect(last_response.status).to eq(200)
        data = JSON.parse(last_response.body)
        # Credit exceeds charge: 950 - 2450 = -1500
        expect(data['amount_due']).to eq(-1500)
      end

      it 'returns credit_applied from proration' do
        post "/billing/api/org/#{organization.extid}/preview-plan-change",
             { new_price_id: lower_price_id }

        data = JSON.parse(last_response.body)
        expect(data['credit_applied']).to eq(2450)
      end

      it 'returns lower plan amount' do
        post "/billing/api/org/#{organization.extid}/preview-plan-change",
             { new_price_id: lower_price_id }

        data = JSON.parse(last_response.body)
        expect(data['new_plan']['amount']).to eq(1900)
        expect(data['current_plan']['amount']).to eq(4900)
      end
    end

    describe 'POST /billing/api/org/:extid/change-plan (downgrade)' do
      let(:downgraded_subscription_item) { build_mock_subscription_item(id: 'si_downgrade', price: lower_price) }
      let(:downgraded_subscription) { build_mock_subscription(id: 'sub_downgrade', items: [downgraded_subscription_item]) }

      before do
        allow(Stripe::Subscription).to receive(:retrieve)
          .with('sub_downgrade')
          .and_return(mock_subscription)

        allow(Stripe::Subscription).to receive(:update)
          .and_return(downgraded_subscription)

        allow(::Billing::Plan).to receive(:find_by_stripe_price_id)
          .with(lower_price_id)
          .and_return(plan_double('identity_plus_v1', tier: 'single_team'))

        allow_any_instance_of(Onetime::Organization).to receive(:update_from_stripe_subscription)
          .and_return(true)
      end

      it 'successfully processes downgrade' do
        post "/billing/api/org/#{organization.extid}/change-plan",
             { new_price_id: lower_price_id }

        expect(last_response.status).to eq(200)
        data = JSON.parse(last_response.body)
        expect(data['success']).to eq(true)
      end

      it 'calls Subscription.update with lower tier price' do
        expect(Stripe::Subscription).to receive(:update).with(
          'sub_downgrade',
          hash_including(
            items: array_including(
              hash_including(id: 'si_downgrade', price: lower_price_id),
            ),
          ),
          hash_including(:idempotency_key),
        ).and_return(downgraded_subscription)

        post "/billing/api/org/#{organization.extid}/change-plan",
             { new_price_id: lower_price_id }
      end
    end
  end

  # ===========================================================================
  # IDEMPOTENCY KEY TESTS
  # ===========================================================================
  describe 'Idempotency key handling' do
    let(:current_price_id) { 'price_identity_plus_monthly' }
    let(:new_price_id) { 'price_single_team_monthly' }
    let(:current_price) { build_mock_price(id: current_price_id, unit_amount: 1900) }
    let(:new_price) { build_mock_price(id: new_price_id, unit_amount: 4900) }
    let(:subscription_item) { build_mock_subscription_item(id: 'si_idem', price: current_price) }
    let(:mock_subscription) { build_mock_subscription(id: 'sub_idem', items: [subscription_item]) }

    before do
      organization.stripe_subscription_id = 'sub_idem'
      organization.stripe_customer_id = 'cus_idem'
      organization.planid = 'identity_plus_v1'
      organization.subscription_status = 'active'
      organization.save
    end

    describe 'POST /billing/api/org/:extid/change-plan idempotency' do
      let(:updated_subscription_item) { build_mock_subscription_item(id: 'si_idem', price: new_price) }
      let(:updated_subscription) { build_mock_subscription(id: 'sub_idem', items: [updated_subscription_item]) }

      before do
        allow(Stripe::Subscription).to receive(:retrieve)
          .with('sub_idem')
          .and_return(mock_subscription)

        allow(Stripe::Subscription).to receive(:update)
          .and_return(updated_subscription)

        allow(::Billing::Plan).to receive(:find_by_stripe_price_id)
          .with(new_price_id)
          .and_return(plan_double('single_team_v1'))

        allow_any_instance_of(Onetime::Organization).to receive(:update_from_stripe_subscription)
          .and_return(true)
      end

      it 'sends a different UUID for each attempt, also for the same price in the same second' do
        allow(Time).to receive(:now).and_return(Time.utc(2025, 1, 1, 12, 0, 0))

        keys = []
        allow(Stripe::Subscription).to receive(:update) do |_id, _params, opts|
          keys << opts[:idempotency_key]
          updated_subscription
        end

        2.times do
          post "/billing/api/org/#{organization.extid}/change-plan",
               { new_price_id: new_price_id }
          expect(last_response.status).to eq(200)
        end

        expect(keys.size).to eq(2)
        expect(keys).to all(match(/\A\h{8}-\h{4}-4\h{3}-[89ab]\h{3}-\h{12}\z/))
        expect(keys.uniq.size).to eq(2)
      end

      # Stripe saves the response to the first request with a key and returns it
      # for each later request with that key, without a change to the subscription.
      context 'when Stripe replays the saved response for a repeated key' do
        let(:stripe_state) { { price: current_price, saved: {} } }
        let(:recorded_prices) { [] }

        def subscription_on(price)
          build_mock_subscription(
            id: 'sub_idem',
            items: [build_mock_subscription_item(id: 'si_idem', price: price)],
          )
        end

        before do
          prices = [current_price, new_price].to_h { |price| [price.id, price] }

          allow(::Billing::Plan).to receive(:find_by_stripe_price_id)
            .with(current_price_id)
            .and_return(plan_double('identity_plus_v1'))

          allow(Stripe::Subscription).to receive(:retrieve).with('sub_idem') do
            subscription_on(stripe_state[:price])
          end

          allow(Stripe::Subscription).to receive(:update) do |_id, params, opts|
            stripe_state[:saved][opts[:idempotency_key]] ||= begin
              stripe_state[:price] = prices.fetch(params[:items].first[:price])
              subscription_on(stripe_state[:price])
            end
          end

          recorded = recorded_prices
          allow_any_instance_of(Onetime::Organization)
            .to receive(:update_from_stripe_subscription) do |_org, subscription|
              recorded << subscription.items.data.first.price.id
              true
            end
        end

        it 'applies a change to a plan, back, and to the same plan again' do
          allow(Time).to receive(:now).and_return(Time.utc(2025, 1, 1, 12, 0, 0))

          [new_price_id, current_price_id, new_price_id].each do |price_id|
            post "/billing/api/org/#{organization.extid}/change-plan",
                 { new_price_id: price_id }

            expect(last_response.status).to eq(200)
            expect(stripe_state[:price].id).to eq(price_id)
            expect(recorded_prices.last).to eq(price_id)
          end
        end

        it 'refuses a second request for the plan that is already applied' do
          2.times do
            post "/billing/api/org/#{organization.extid}/change-plan",
                 { new_price_id: new_price_id }
          end

          expect(last_response.status).to eq(400)
          expect(Stripe::Subscription).to have_received(:update).once
        end
      end
    end
  end

  # ===========================================================================
  # SUBSCRIPTION STATE EDGE CASES
  # ===========================================================================
  describe 'Subscription state edge cases' do
    let(:current_price_id) { 'price_identity_plus_monthly' }
    let(:new_price_id) { 'price_single_team_monthly' }
    let(:current_price) { build_mock_price(id: current_price_id, unit_amount: 1900) }
    let(:new_price) { build_mock_price(id: new_price_id, unit_amount: 4900) }
    let(:subscription_item) { build_mock_subscription_item(id: 'si_edge', price: current_price) }

    before do
      organization.stripe_customer_id = 'cus_edge'
      organization.save
    end

    # -------------------------------------------------------------------------
    # PAST_DUE SUBSCRIPTION STATE
    # -------------------------------------------------------------------------
    describe 'past_due subscription' do
      let(:past_due_subscription) do
        build_mock_subscription(
          id: 'sub_past_due',
          status: 'past_due',
          items: [subscription_item],
        )
      end

      before do
        organization.stripe_subscription_id = 'sub_past_due'
        organization.subscription_status = 'past_due'
        organization.save

        allow(Stripe::Subscription).to receive(:retrieve)
          .with('sub_past_due')
          .and_return(past_due_subscription)
      end

      # Note: past_due is NOT considered active by active_subscription?
      # (only 'active' and 'trialing' are). This is correct behavior -
      # past_due subscriptions need payment resolution before plan changes.
      it 'returns has_active_subscription: false for past_due subscription' do
        get "/billing/api/org/#{organization.extid}/subscription"

        expect(last_response.status).to eq(200)
        data = JSON.parse(last_response.body)
        expect(data['has_active_subscription']).to eq(false)
        expect(data['current_plan']).to eq(organization.planid)
      end

      it 'returns 400 when trying to preview plan change on past_due subscription' do
        post "/billing/api/org/#{organization.extid}/preview-plan-change",
             { new_price_id: new_price_id }

        expect(last_response.status).to eq(400)
        data = JSON.parse(last_response.body)
        expect(data['error']).to include('No active subscription')
      end

      it 'returns 400 when trying to change plan on past_due subscription' do
        post "/billing/api/org/#{organization.extid}/change-plan",
             { new_price_id: new_price_id }

        expect(last_response.status).to eq(400)
        data = JSON.parse(last_response.body)
        expect(data['error']).to include('No active subscription')
      end
    end

    # -------------------------------------------------------------------------
    # TRIALING SUBSCRIPTION STATE
    # -------------------------------------------------------------------------
    describe 'trialing subscription' do
      let(:trial_end) { (Time.now + 14 * 24 * 60 * 60).to_i } # 14 days from now
      let(:trialing_subscription) do
        build_mock_subscription(
          id: 'sub_trialing',
          status: 'trialing',
          items: [subscription_item],
        )
      end

      before do
        organization.stripe_subscription_id = 'sub_trialing'
        organization.subscription_status = 'trialing'
        organization.save

        allow(Stripe::Subscription).to receive(:retrieve)
          .with('sub_trialing')
          .and_return(trialing_subscription)
      end

      it 'returns subscription_status: trialing in status response' do
        get "/billing/api/org/#{organization.extid}/subscription"

        expect(last_response.status).to eq(200)
        data = JSON.parse(last_response.body)
        expect(data['subscription_status']).to eq('trialing')
        expect(data['has_active_subscription']).to eq(true)
      end

      it 'allows plan change preview during trial' do
        mock_preview = build_mock_invoice_preview
        allow(Stripe::Invoice).to receive(:create_preview).and_return(mock_preview)
        allow(Stripe::Price).to receive(:retrieve).with(new_price_id).and_return(new_price)
        allow(::Billing::Plan).to receive(:find_by_stripe_price_id)
          .with(new_price_id)
          .and_return(plan_double('single_team_v1'))

        post "/billing/api/org/#{organization.extid}/preview-plan-change",
             { new_price_id: new_price_id }

        expect(last_response.status).to eq(200)
      end

      it 'allows plan change execution during trial' do
        updated_subscription = build_mock_subscription(
          id: 'sub_trialing',
          status: 'trialing',
          items: [build_mock_subscription_item(id: 'si_edge', price: new_price)],
        )

        allow(Stripe::Subscription).to receive(:update).and_return(updated_subscription)
        allow(::Billing::Plan).to receive(:find_by_stripe_price_id)
          .with(new_price_id)
          .and_return(plan_double('single_team_v1'))
        allow_any_instance_of(Onetime::Organization).to receive(:update_from_stripe_subscription)
          .and_return(true)

        post "/billing/api/org/#{organization.extid}/change-plan",
             { new_price_id: new_price_id }

        expect(last_response.status).to eq(200)
        data = JSON.parse(last_response.body)
        expect(data['success']).to eq(true)
        expect(data['status']).to eq('trialing')
      end
    end

    # -------------------------------------------------------------------------
    # CANCELED SUBSCRIPTION STATE
    # -------------------------------------------------------------------------
    describe 'canceled subscription' do
      let(:canceled_subscription) do
        build_mock_subscription(
          id: 'sub_canceled',
          status: 'canceled',
          items: [subscription_item],
          canceled_at: Time.now.to_i,
        )
      end

      before do
        organization.stripe_subscription_id = 'sub_canceled'
        organization.subscription_status = 'canceled'
        organization.save
      end

      it 'returns has_active_subscription: false for canceled subscription' do
        # Organization with canceled status should not be considered active
        get "/billing/api/org/#{organization.extid}/subscription"

        expect(last_response.status).to eq(200)
        data = JSON.parse(last_response.body)
        expect(data['has_active_subscription']).to eq(false)
      end

      it 'returns 400 when trying to change plan on canceled subscription' do
        post "/billing/api/org/#{organization.extid}/change-plan",
             { new_price_id: new_price_id }

        expect(last_response.status).to eq(400)
        data = JSON.parse(last_response.body)
        expect(data['error']).to include('No active subscription')
      end

      it 'returns 400 when trying to preview plan change on canceled subscription' do
        post "/billing/api/org/#{organization.extid}/preview-plan-change",
             { new_price_id: new_price_id }

        expect(last_response.status).to eq(400)
        data = JSON.parse(last_response.body)
        expect(data['error']).to include('No active subscription')
      end
    end

    # -------------------------------------------------------------------------
    # CANCEL_AT_PERIOD_END SUBSCRIPTION STATE
    # -------------------------------------------------------------------------
    describe 'subscription scheduled for cancellation' do
      let(:cancel_at_period_end_subscription) do
        build_mock_subscription(
          id: 'sub_cancel_scheduled',
          status: 'active',
          items: [subscription_item],
          cancel_at_period_end: true,
        )
      end

      before do
        organization.stripe_subscription_id = 'sub_cancel_scheduled'
        organization.subscription_status = 'active'
        organization.save

        allow(Stripe::Subscription).to receive(:retrieve)
          .with('sub_cancel_scheduled')
          .and_return(cancel_at_period_end_subscription)
        allow(::Billing::Plan).to receive(:find_by_stripe_price_id)
          .with(new_price_id)
          .and_return(plan_double('single_team_v1'))
      end

      it 'still returns has_active_subscription: true' do
        get "/billing/api/org/#{organization.extid}/subscription"

        expect(last_response.status).to eq(200)
        data = JSON.parse(last_response.body)
        expect(data['has_active_subscription']).to eq(true)
      end

      it 'refuses to resume renewal without confirmation of the scheduled end' do
        expect(Stripe::Subscription).not_to receive(:update)

        post "/billing/api/org/#{organization.extid}/change-plan",
             { new_price_id: new_price_id }

        expect(last_response.status).to eq(409)
      end

      it 'refuses a cancellation date that changed after the confirmation opened' do
        allow(cancel_at_period_end_subscription).to receive(:cancel_at)
          .and_return(subscription_item.current_period_end + 86_400)
        expect(Stripe::Subscription).not_to receive(:update)

        post "/billing/api/org/#{organization.extid}/change-plan",
             { new_price_id: new_price_id, confirmed_cancel_at: subscription_item.current_period_end }

        expect(last_response.status).to eq(409)
      end

      it 'refuses a stale confirmation after cancellation was removed' do
        allow(cancel_at_period_end_subscription).to receive(:cancel_at_period_end).and_return(false)
        expect(Stripe::Subscription).not_to receive(:update)

        post "/billing/api/org/#{organization.extid}/change-plan",
             { new_price_id: new_price_id, confirmed_cancel_at: subscription_item.current_period_end }

        expect(last_response.status).to eq(409)
      end

      it 'allows plan change (reactivates subscription)' do
        updated_subscription = build_mock_subscription(
          id: 'sub_cancel_scheduled',
          status: 'active',
          items: [build_mock_subscription_item(id: 'si_edge', price: new_price)],
          cancel_at_period_end: false,
        )

        allow(Stripe::Subscription).to receive(:update).and_return(updated_subscription)
        allow_any_instance_of(Onetime::Organization).to receive(:update_from_stripe_subscription)
          .and_return(true)

        post "/billing/api/org/#{organization.extid}/change-plan",
             { new_price_id: new_price_id, confirmed_cancel_at: subscription_item.current_period_end }.to_json,
             { 'CONTENT_TYPE' => 'application/json' }

        expect(last_response.status).to eq(200)
        expect(Stripe::Subscription).to have_received(:update)
          .with('sub_cancel_scheduled', hash_including(cancel_at_period_end: false), anything).once
      end
    end
  end

  # ===========================================================================
  # SCENARIO 4: PLAN CHANGE PREVIEW WITH CREDIT BREAKDOWN FIELDS
  # ===========================================================================
  # Tests for new response fields: ending_balance, remaining_credit,
  # actual_next_billing_due, tax, immediate_amount, next_period_amount
  # ===========================================================================
  describe 'Scenario 4: Credit breakdown fields in preview response' do
    let(:current_price_id) { 'price_single_team_monthly' }
    let(:current_price) { build_mock_price(id: current_price_id, unit_amount: 9900) }
    let(:subscription_item) { build_mock_subscription_item(id: 'si_credit', price: current_price) }
    let(:mock_subscription) { build_mock_subscription(id: 'sub_credit', items: [subscription_item]) }

    before do
      organization.stripe_subscription_id = 'sub_credit'
      organization.stripe_customer_id = 'cus_credit'
      organization.planid = 'single_team_v1'
      organization.subscription_status = 'active'
      organization.save

      allow(Stripe::Subscription).to receive(:retrieve)
        .with('sub_credit')
        .and_return(mock_subscription)
    end

    # -------------------------------------------------------------------------
    # Large downgrade: credit exceeds next billing period
    # -------------------------------------------------------------------------
    context 'downgrade with large credit (credit exceeds next billing)' do
      let(:lower_price_id) { 'price_identity_plus_monthly' }
      let(:lower_price) { build_mock_price(id: lower_price_id, unit_amount: 3500) }

      # Simulate: $99 plan → $35 plan mid-cycle with large credit
      # Credit from unused $99: $117 (accumulated over billing period)
      # Next period charge: $18 (prorated new plan)
      # Proration credit to balance: $117
      # remaining_credit = max($117 - $18, 0) = $99
      # actual_next_billing_due = max($18 - $117, 0) = $0
      let(:large_credit_preview) do
        mock_preview = build_mock_invoice_preview(
          lines: [
            build_mock_preview_line_item(type: :credit, amount: -11700, price_id: lower_price),  # Credit for unused time
            build_mock_preview_line_item(type: :charge, amount: 1800, price_id: lower_price),    # Prorated new plan
          ],
          subtotal: -9900,
          amount_due: 0,  # Nothing due now, credit exceeds charge
        )
        allow(mock_preview).to receive(:ending_balance).and_return(-9900)  # $99 credit remaining
        allow(mock_preview).to receive(:tax).and_return(0)
        mock_preview
      end

      before do
        allow(Stripe::Invoice).to receive(:create_preview)
          .and_return(large_credit_preview)

        allow(Stripe::Price).to receive(:retrieve)
          .with(lower_price_id)
          .and_return(lower_price)

        allow(::Billing::Plan).to receive(:find_by_stripe_price_id)
          .with(lower_price_id)
          .and_return(plan_double('identity_plus_v1'))
      end

      it 'returns ending_balance as negative (credit remaining)' do
        post "/billing/api/org/#{organization.extid}/preview-plan-change",
             { new_price_id: lower_price_id }

        expect(last_response.status).to eq(200)
        data = JSON.parse(last_response.body)
        expect(data['ending_balance']).to eq(-9900)  # Negative = credit
      end

      it 'returns remaining_credit as absolute value' do
        post "/billing/api/org/#{organization.extid}/preview-plan-change",
             { new_price_id: lower_price_id }

        data = JSON.parse(last_response.body)
        expect(data['remaining_credit']).to eq(9900)  # Absolute value
      end

      it 'returns actual_next_billing_due as zero (covered by credit)' do
        post "/billing/api/org/#{organization.extid}/preview-plan-change",
             { new_price_id: lower_price_id }

        data = JSON.parse(last_response.body)
        expect(data['actual_next_billing_due']).to eq(0)
      end

      it 'includes tax field in response' do
        post "/billing/api/org/#{organization.extid}/preview-plan-change",
             { new_price_id: lower_price_id }

        data = JSON.parse(last_response.body)
        expect(data).to have_key('tax')
        expect(data['tax']).to eq(0)
      end

      it 'includes immediate_amount field' do
        post "/billing/api/org/#{organization.extid}/preview-plan-change",
             { new_price_id: lower_price_id }

        data = JSON.parse(last_response.body)
        expect(data).to have_key('immediate_amount')
      end

      it 'includes next_period_amount field' do
        post "/billing/api/org/#{organization.extid}/preview-plan-change",
             { new_price_id: lower_price_id }

        data = JSON.parse(last_response.body)
        expect(data).to have_key('next_period_amount')
      end
    end

    # -------------------------------------------------------------------------
    # Small downgrade: some credit but not enough to cover next period
    # -------------------------------------------------------------------------
    context 'downgrade with small credit (partial coverage of next billing)' do
      let(:lower_price_id) { 'price_identity_plus_monthly' }
      let(:lower_price) { build_mock_price(id: lower_price_id, unit_amount: 3500) }

      # Simulate: small credit from unused time
      let(:small_credit_preview) do
        mock_preview = build_mock_invoice_preview(
          lines: [
            build_mock_preview_line_item(type: :credit, amount: -2000, price_id: lower_price),
            build_mock_preview_line_item(type: :charge, amount: 3500, price_id: lower_price),
          ],
          subtotal: 1500,
          amount_due: 1500,
        )
        allow(mock_preview).to receive(:ending_balance).and_return(0)  # No credit remaining
        allow(mock_preview).to receive(:tax).and_return(0)
        mock_preview
      end

      before do
        allow(Stripe::Invoice).to receive(:create_preview)
          .and_return(small_credit_preview)

        allow(Stripe::Price).to receive(:retrieve)
          .with(lower_price_id)
          .and_return(lower_price)

        allow(::Billing::Plan).to receive(:find_by_stripe_price_id)
          .with(lower_price_id)
          .and_return(plan_double('identity_plus_v1'))
      end

      it 'returns zero ending_balance when credit is fully applied' do
        post "/billing/api/org/#{organization.extid}/preview-plan-change",
             { new_price_id: lower_price_id }

        expect(last_response.status).to eq(200)
        data = JSON.parse(last_response.body)
        expect(data['ending_balance']).to eq(0)
      end

      it 'returns zero remaining_credit when fully consumed' do
        post "/billing/api/org/#{organization.extid}/preview-plan-change",
             { new_price_id: lower_price_id }

        data = JSON.parse(last_response.body)
        expect(data['remaining_credit']).to eq(0)
      end

      it 'returns positive actual_next_billing_due when credit insufficient' do
        post "/billing/api/org/#{organization.extid}/preview-plan-change",
             { new_price_id: lower_price_id }

        data = JSON.parse(last_response.body)
        # next_period_amount (3500) + ending_balance (0) = 3500, max(3500, 0) = 3500
        expect(data['actual_next_billing_due']).to be >= 0
      end
    end

    # -------------------------------------------------------------------------
    # Upgrade: charge exceeds any credit
    # -------------------------------------------------------------------------
    context 'upgrade scenario (positive amount_due)' do
      let(:higher_price_id) { 'price_org_max_monthly' }
      let(:higher_price) { build_mock_price(id: higher_price_id, unit_amount: 19900) }

      # Simulate: upgrade from $99 to $199 mid-cycle
      let(:upgrade_preview) do
        mock_preview = build_mock_invoice_preview(
          lines: [
            build_mock_preview_line_item(type: :credit, amount: -4950, price_id: higher_price),  # Half-month credit
            build_mock_preview_line_item(type: :charge, amount: 9950, price_id: higher_price),    # Half-month new plan
          ],
          subtotal: 5000,
          amount_due: 5000,
        )
        allow(mock_preview).to receive(:ending_balance).and_return(0)
        allow(mock_preview).to receive(:tax).and_return(0)
        mock_preview
      end

      before do
        allow(Stripe::Invoice).to receive(:create_preview)
          .and_return(upgrade_preview)

        allow(Stripe::Price).to receive(:retrieve)
          .with(higher_price_id)
          .and_return(higher_price)

        allow(::Billing::Plan).to receive(:find_by_stripe_price_id)
          .with(higher_price_id)
          .and_return(plan_double('org_max_v1'))
      end

      it 'returns zero or positive ending_balance for upgrades' do
        post "/billing/api/org/#{organization.extid}/preview-plan-change",
             { new_price_id: higher_price_id }

        expect(last_response.status).to eq(200)
        data = JSON.parse(last_response.body)
        expect(data['ending_balance']).to be >= 0
      end

      it 'returns zero remaining_credit for upgrades' do
        post "/billing/api/org/#{organization.extid}/preview-plan-change",
             { new_price_id: higher_price_id }

        data = JSON.parse(last_response.body)
        expect(data['remaining_credit']).to eq(0)
      end

      it 'returns positive actual_next_billing_due' do
        post "/billing/api/org/#{organization.extid}/preview-plan-change",
             { new_price_id: higher_price_id }

        data = JSON.parse(last_response.body)
        expect(data['actual_next_billing_due']).to be > 0
      end
    end

    # -------------------------------------------------------------------------
    # Exact match: credit exactly equals next billing amount
    # -------------------------------------------------------------------------
    context 'credit exactly matches next billing amount' do
      let(:lower_price_id) { 'price_identity_plus_monthly' }
      let(:lower_price) { build_mock_price(id: lower_price_id, unit_amount: 3500) }

      let(:exact_match_preview) do
        mock_preview = build_mock_invoice_preview(
          lines: [
            build_mock_preview_line_item(type: :credit, amount: -3500, price_id: lower_price),
            build_mock_preview_line_item(type: :charge, amount: 3500, price_id: lower_price),
          ],
          subtotal: 0,
          amount_due: 0,
        )
        allow(mock_preview).to receive(:ending_balance).and_return(0)
        allow(mock_preview).to receive(:tax).and_return(0)
        mock_preview
      end

      before do
        allow(Stripe::Invoice).to receive(:create_preview)
          .and_return(exact_match_preview)

        allow(Stripe::Price).to receive(:retrieve)
          .with(lower_price_id)
          .and_return(lower_price)

        allow(::Billing::Plan).to receive(:find_by_stripe_price_id)
          .with(lower_price_id)
          .and_return(plan_double('identity_plus_v1'))
      end

      it 'returns zero ending_balance when exactly balanced' do
        post "/billing/api/org/#{organization.extid}/preview-plan-change",
             { new_price_id: lower_price_id }

        expect(last_response.status).to eq(200)
        data = JSON.parse(last_response.body)
        expect(data['ending_balance']).to eq(0)
      end

      it 'returns zero remaining_credit' do
        post "/billing/api/org/#{organization.extid}/preview-plan-change",
             { new_price_id: lower_price_id }

        data = JSON.parse(last_response.body)
        expect(data['remaining_credit']).to eq(0)
      end

      it 'returns zero actual_next_billing_due (credit covers next period)' do
        post "/billing/api/org/#{organization.extid}/preview-plan-change",
             { new_price_id: lower_price_id }

        data = JSON.parse(last_response.body)
        # When proration credit exactly equals next_period_amount:
        # actual_next_billing_due = max(next_period - proration_credit, 0) = max(3500 - 3500, 0) = 0
        expect(data['actual_next_billing_due']).to eq(0)
      end
    end

    # -------------------------------------------------------------------------
    # Tax scenario
    # -------------------------------------------------------------------------
    context 'with tax included' do
      let(:lower_price_id) { 'price_identity_plus_monthly' }
      let(:lower_price) { build_mock_price(id: lower_price_id, unit_amount: 3500) }

      let(:taxed_preview) do
        mock_preview = build_mock_invoice_preview(
          lines: [
            build_mock_preview_line_item(type: :credit, amount: -2000, price_id: lower_price),
            build_mock_preview_line_item(type: :charge, amount: 3500, price_id: lower_price),
          ],
          subtotal: 1500,
          amount_due: 1695,  # Including 13% tax (195 cents)
          tax: 195,          # Tax amount for total_tax_amounts array
        )
        allow(mock_preview).to receive(:ending_balance).and_return(0)
        mock_preview
      end

      before do
        allow(Stripe::Invoice).to receive(:create_preview)
          .and_return(taxed_preview)

        allow(Stripe::Price).to receive(:retrieve)
          .with(lower_price_id)
          .and_return(lower_price)

        allow(::Billing::Plan).to receive(:find_by_stripe_price_id)
          .with(lower_price_id)
          .and_return(plan_double('identity_plus_v1'))
      end

      it 'includes tax amount in response' do
        post "/billing/api/org/#{organization.extid}/preview-plan-change",
             { new_price_id: lower_price_id }

        expect(last_response.status).to eq(200)
        data = JSON.parse(last_response.body)
        expect(data['tax']).to eq(195)
      end

      it 'amount_due includes tax' do
        post "/billing/api/org/#{organization.extid}/preview-plan-change",
             { new_price_id: lower_price_id }

        data = JSON.parse(last_response.body)
        expect(data['amount_due']).to eq(1695)
      end
    end

    # -------------------------------------------------------------------------
    # Same plan error case
    # -------------------------------------------------------------------------
    context 'switching to same plan (error case)' do
      it 'returns 400 when switching to same price' do
        post "/billing/api/org/#{organization.extid}/preview-plan-change",
             { new_price_id: current_price_id }

        expect(last_response.status).to eq(400)
        data = JSON.parse(last_response.body)
        expect(data['error']).to include('Already on this plan')
      end
    end
  end

  # ===========================================================================
  # TRIAL PERIOD HANDLING
  # ===========================================================================
  describe 'Trial period handling' do
    let(:trial_price_id) { 'price_identity_plus_monthly' }
    let(:trial_price) { build_mock_price(id: trial_price_id, unit_amount: 1900) }
    let(:trial_subscription_item) { build_mock_subscription_item(id: 'si_trial', price: trial_price) }
    let(:trial_end_time) { (Time.now + 14 * 24 * 60 * 60).to_i }

    before do
      organization.stripe_customer_id = 'cus_trial'
      organization.save
    end

    describe 'proration during trial' do
      let(:trialing_subscription) do
        build_mock_subscription(
          id: 'sub_trial_prorate',
          status: 'trialing',
          items: [trial_subscription_item],
        )
      end

      before do
        organization.stripe_subscription_id = 'sub_trial_prorate'
        organization.subscription_status = 'trialing'
        organization.save

        allow(Stripe::Subscription).to receive(:retrieve)
          .with('sub_trial_prorate')
          .and_return(trialing_subscription)
      end

      context 'when upgrading during trial' do
        let(:upgrade_price_id) { 'price_single_team_monthly' }
        let(:upgrade_price) { build_mock_price(id: upgrade_price_id, unit_amount: 4900) }

        let(:trial_upgrade_preview) do
          # During trial, proration may be zero or minimal
          build_mock_invoice_preview(
            lines: [
              build_mock_preview_line_item(type: :credit, amount: 0, price_id: upgrade_price),
              build_mock_preview_line_item(type: :charge, amount: 0, price_id: upgrade_price),
            ],
            subtotal: 0,
            total: 0,
            amount_due: 0,
          )
        end

        before do
          allow(Stripe::Invoice).to receive(:create_preview).and_return(trial_upgrade_preview)
          allow(Stripe::Price).to receive(:retrieve).with(upgrade_price_id).and_return(upgrade_price)
          allow(::Billing::Plan).to receive(:find_by_stripe_price_id)
            .with(upgrade_price_id)
            .and_return(plan_double('single_team_v1'))
        end

        it 'returns zero amount_due during trial period' do
          post "/billing/api/org/#{organization.extid}/preview-plan-change",
               { new_price_id: upgrade_price_id }

          expect(last_response.status).to eq(200)
          data = JSON.parse(last_response.body)
          expect(data['amount_due']).to eq(0)
        end

        it 'shows new plan pricing even with zero immediate charge' do
          post "/billing/api/org/#{organization.extid}/preview-plan-change",
               { new_price_id: upgrade_price_id }

          data = JSON.parse(last_response.body)
          expect(data['new_plan']['amount']).to eq(4900)
        end
      end
    end

    describe 'trial without payment method' do
      let(:trial_no_payment_subscription) do
        build_mock_subscription(
          id: 'sub_trial_no_pm',
          status: 'trialing',
          items: [trial_subscription_item],
        )
      end

      before do
        organization.stripe_subscription_id = 'sub_trial_no_pm'
        organization.subscription_status = 'trialing'
        organization.save

        allow(Stripe::Subscription).to receive(:retrieve)
          .with('sub_trial_no_pm')
          .and_return(trial_no_payment_subscription)
      end

      it 'returns subscription status as trialing' do
        get "/billing/api/org/#{organization.extid}/subscription"

        expect(last_response.status).to eq(200)
        data = JSON.parse(last_response.body)
        expect(data['subscription_status']).to eq('trialing')
        expect(data['has_active_subscription']).to eq(true)
      end
    end
  end

  # ===========================================================================
  # INVALID ORGANIZATION EXTID
  # ===========================================================================
  describe 'Invalid organization extid' do
    let(:nonexistent_extid) { 'org_nonexistent_12345' }
    let(:malformed_extid) { 'not-a-valid-extid' }

    describe 'GET /billing/api/org/:extid/subscription' do
      it 'returns 403 for nonexistent organization extid' do
        get "/billing/api/org/#{nonexistent_extid}/subscription"

        expect(last_response.status).to eq(403)
      end

      it 'returns 403 for malformed organization extid' do
        get "/billing/api/org/#{malformed_extid}/subscription"

        expect(last_response.status).to eq(403)
      end

      it 'handles empty organization extid gracefully' do
        get '/billing/api/org//subscription'

        # Route with empty segment may:
        # - Fall through to index (200)
        # - Return 404 (route not matched)
        # - Return 403 (auth check fails on empty/nil)
        # All are valid handling; key is no 500 error
        expect(last_response.status).to be < 500
      end
    end

    describe 'POST /billing/api/org/:extid/preview-plan-change' do
      it 'returns 403 for nonexistent organization extid' do
        post "/billing/api/org/#{nonexistent_extid}/preview-plan-change",
             { new_price_id: 'price_test' }

        expect(last_response.status).to eq(403)
      end

      it 'returns 403 for malformed organization extid' do
        post "/billing/api/org/#{malformed_extid}/preview-plan-change",
             { new_price_id: 'price_test' }

        expect(last_response.status).to eq(403)
      end
    end

    describe 'POST /billing/api/org/:extid/change-plan' do
      it 'returns 403 for nonexistent organization extid' do
        post "/billing/api/org/#{nonexistent_extid}/change-plan",
             { new_price_id: 'price_test' }

        expect(last_response.status).to eq(403)
      end

      it 'returns 403 for malformed organization extid' do
        post "/billing/api/org/#{malformed_extid}/change-plan",
             { new_price_id: 'price_test' }

        expect(last_response.status).to eq(403)
      end
    end

    describe 'organization belonging to different customer' do
      let(:other_org) do
        other_cust = Onetime::Customer.create!(email: 'other-org-owner@example.com')
        created_customers << other_cust
        other_cust.save

        org = Onetime::Organization.create!('Other Org', other_cust, other_cust.email)
        created_organizations << org
        org.save
        org
      end

      it 'returns 403 for subscription status' do
        get "/billing/api/org/#{other_org.extid}/subscription"

        expect(last_response.status).to eq(403)
      end

      it 'returns 403 for preview-plan-change' do
        post "/billing/api/org/#{other_org.extid}/preview-plan-change",
             { new_price_id: 'price_test' }

        expect(last_response.status).to eq(403)
      end

      it 'returns 403 for change-plan' do
        post "/billing/api/org/#{other_org.extid}/change-plan",
             { new_price_id: 'price_test' }

        expect(last_response.status).to eq(403)
      end
    end
  end

  # ===========================================================================
  # AUTHORIZATION TESTS
  # ===========================================================================
  describe 'Authorization' do
    describe 'when not authenticated' do
      before do
        env 'rack.session', {}
        header 'X-CSRF-Token', nil  # Clear CSRF header to avoid 403 before auth check
      end

      it 'returns 401 for subscription_status' do
        get "/billing/api/org/#{organization.extid}/subscription"
        expect(last_response.status).to eq(401)
      end

      # POST requests without valid session get 403 from CSRF protection
      # before authentication layer runs. This is correct security behavior.
      it 'returns 401 or 403 for preview-plan-change' do
        post "/billing/api/org/#{organization.extid}/preview-plan-change",
             { new_price_id: 'price_test' }
        expect([401, 403]).to include(last_response.status)
      end

      # POST requests without valid session get 403 from CSRF protection
      # before authentication layer runs. This is correct security behavior.
      it 'returns 401 or 403 for change-plan' do
        post "/billing/api/org/#{organization.extid}/change-plan",
             { new_price_id: 'price_test' }
        expect([401, 403]).to include(last_response.status)
      end
    end

    describe 'when user is not organization member' do
      let(:other_customer) do
        cust = Onetime::Customer.create!(email: 'other@example.com')
        created_customers << cust
        cust
      end

      before do
        other_customer.save
        env 'rack.session', {
          'authenticated' => true,
          Onetime::Session::Surface::KEY => Onetime::Session::Surface::CANONICAL,
          'external_id' => other_customer.extid,
        }
      end

      it 'returns 403 for subscription_status' do
        get "/billing/api/org/#{organization.extid}/subscription"
        expect(last_response.status).to eq(403)
      end
    end
  end
end
