# apps/web/billing/spec/integration/complimentary_price_spec.rb
#
# frozen_string_literal: true

# A product can have a $0 price that an operator attaches to a subscription in
# the Stripe Dashboard, next to the price that is for sale for the same
# interval (see `prices` in etc/examples/billing.example.yaml).
#
# These examples fill the catalog through the pull and webhook code, with
# Stripe's responses built locally, and then buy through the HTTP routes.

require_relative '../support/billing_spec_helper'
require_relative '../operations/process_webhook_event/shared_examples'
require 'rack/test'
require 'stripe'

require_relative '../../application'
require_relative '../../operations/catalog/pull'
require_relative '../../operations/process_webhook_event'

RSpec.describe 'Complimentary prices in the plan catalog', :integration, :process_webhook_event do
  include Rack::Test::Methods
  include_context 'with_stubbed_checkout'

  def app
    @app ||= Rack::URLMap.new('/billing' => Billing::Application.new)
  end

  let(:catalog) { Billing::Operations::Catalog }
  let(:plan_id) { 'comp_plan_v1' }

  let(:product) { build_product }

  let(:free_month) { build_price('price_free_month', 0) }
  let(:paid_month) { build_price('price_paid_month', 900) }
  let(:paid_year) { build_price('price_paid_year', 9000, interval: 'year') }

  let(:csrf_token) { SecureRandom.urlsafe_base64(32, padding: false) }
  let(:customer) { Onetime::Customer.create!(email: "comp-#{SecureRandom.hex(4)}@example.com") }
  let(:organization) do
    Onetime::Organization.create!('Comp Org', customer, customer.email, is_default: true)
  end

  before do
    Billing::Plan.clear_cache
    organization
    env 'rack.session', {
      'authenticated' => true,
      Onetime::Session::Surface::KEY => Onetime::Session::Surface::CANONICAL,
      'external_id' => customer.extid,
      :csrf => csrf_token,
    }
    header 'X-CSRF-Token', csrf_token
  end

  after do
    Billing::Plan.clear_cache
    organization.destroy!
    customer.destroy!
  end

  def build_product(updated: 1_700_000_000)
    Stripe::Product.construct_from(
      id: 'prod_comp', object: 'product', name: 'Comp Plan', updated: updated,
      description: nil, marketing_features: [],
      metadata: {
        app: 'onetimesecret', plan_id: plan_id, tier: 'single_team',
        region: 'global', currency: 'cad', show_on_plans_page: 'true'
      }
    )
  end

  def build_price(id, amount, interval: 'month', active: true, metadata: {})
    Stripe::Price.construct_from(
      id: id, object: 'price', product: 'prod_comp', type: 'recurring', active: active,
      currency: 'cad', unit_amount: amount, billing_scheme: 'per_unit', nickname: nil,
      metadata: metadata,
      recurring: { interval: interval, usage_type: 'licensed', trial_period_days: nil }
    )
  end

  # Loaded again on each call, as each request does
  def plan
    Billing::Plan.load(plan_id)
  end

  # Fill the catalog as `bin/ots billing catalog pull` does
  def pull(*prices, from: product)
    allow(catalog::StripeReader).to receive_messages(
      fetch_products: { plan_id => from },
      fetch_prices: { plan_id => prices },
    )
    result = catalog::Pull.call
    raise result.errors.join('; ') unless result.success
  end

  # Fill the catalog from a price webhook
  def receive_price_event(type, price)
    allow(Billing::Plan).to receive(:correct_region?).and_return(true)
    allow(Stripe::Price).to receive(:retrieve).with(price.id).and_return(price)
    allow(Stripe::Product).to receive(:retrieve).with('prod_comp').and_return(product)
    Billing::Operations::ProcessWebhookEvent.new(event: build_stripe_event(type: type, data_object: price)).call
  end

  # What an earlier release wrote: the $0 price as the month price
  def store_as_earlier_release(price)
    data = catalog::DataExtractor.send(:build_price_data, price)
    plan.prices[price.recurring.interval] = data.to_json
    Billing::Plan.rebuild_stripe_price_id_cache
  end

  def post_json(path, body)
    post path, body.to_json, { 'CONTENT_TYPE' => 'application/json' }
  end

  def expect_checkout_at(price_id)
    expect(Stripe::Checkout::Session).to have_received(:create).once do |params, _opts|
      expect(params[:line_items]).to eq([{ price: price_id, quantity: 1 }])
    end
  end

  before { allow(Onetime.billing_config).to receive(:stripe_key).and_return('sk_test_comp') }

  # Stripe lists the newest price first, so either can be last.
  %w[first last].each do |position|
    context "when the $0 price is listed #{position}" do
      before do
        paid = [paid_month, paid_year]
        position == 'first' ? pull(free_month, *paid) : pull(*paid, free_month)
      end

      it 'sells the paid price on the organization checkout route' do
        post_json "/billing/api/org/#{organization.extid}/checkout", { product: plan_id, interval: 'monthly' }

        expect(last_response.status).to eq(200)
        expect_checkout_at('price_paid_month')
      end

      it 'sells the paid price on the pricing page route' do
        get "/billing/plans/#{plan_id}/monthly"

        expect(last_response.status).to eq(302)
        expect_checkout_at('price_paid_month')
      end

      it 'lists only prices that are for sale' do
        get '/billing/api/plans'

        listed = JSON.parse(last_response.body)['plans'].select { |row| row['id'] == plan_id }
        expect(listed.to_h { |row| [row['stripe_price_id'], row['amount']] })
          .to eq('price_paid_month' => 900, 'price_paid_year' => 9000)
      end

      it 'resolves subscriptions on either month price to the plan' do
        expect(Billing::PlanValidator.resolve_plan_id('price_free_month')).to eq(plan_id)
        expect(Billing::PlanValidator.resolve_plan_id('price_paid_month')).to eq(plan_id)
      end
    end
  end

  it 'does not sell a price with an amount that is marked complimentary' do
    marked = build_price('price_marked', 100, metadata: { complimentary: 'true' })
    pull(paid_month, marked)

    expect(plan.price_for('month')['stripe_price_id']).to eq('price_paid_month')
    expect(plan.for_sale?('price_marked')).to be(false)
    expect(Billing::PlanValidator.resolve_plan_id('price_marked')).to eq(plan_id)
  end

  it 'keeps a price without a unit amount, such as tiered pricing, for sale' do
    pull(build_price('price_tiered', nil))

    expect(plan.for_sale?('price_tiered')).to be(true)
  end

  it 'refuses checkout when the interval has only the $0 price' do
    pull(free_month, paid_year)

    post_json "/billing/api/org/#{organization.extid}/checkout", { product: plan_id, interval: 'monthly' }

    expect(last_response.status).to eq(400)
    expect(Stripe::Checkout::Session).not_to have_received(:create)
  end

  context 'when an organization with a paid subscription names the $0 price' do
    before do
      pull(paid_month, paid_year, free_month)
      organization.stripe_customer_id     = 'cus_comp'
      organization.stripe_subscription_id = 'sub_comp'
      organization.subscription_status    = 'active'
      organization.save

      subscription = build_subscription(
        'id' => 'sub_comp', 'customer' => 'cus_comp', 'currency' => 'cad',
        'items_data' => [build_subscription_item_hash('id' => 'si_comp', 'price_id' => 'price_paid_month')]
      )
      allow(Stripe::Subscription).to receive(:retrieve).and_return(subscription)
      allow(Stripe::Subscription).to receive(:update)
      allow(Stripe::Invoice).to receive(:create_preview)
    end

    it 'refuses the plan change' do
      post_json "/billing/api/org/#{organization.extid}/change-plan", { new_price_id: 'price_free_month' }

      expect(last_response.status).to eq(400)
      expect(last_response.body).to include('Invalid price ID')
      expect(Stripe::Subscription).not_to have_received(:update)
    end

    it 'refuses the plan change preview' do
      post_json "/billing/api/org/#{organization.extid}/preview-plan-change", { new_price_id: 'price_free_month' }

      expect(last_response.status).to eq(400)
      expect(Stripe::Invoice).not_to have_received(:create_preview)
    end

    %w[graceful immediate].each do |mode|
      it "refuses the #{mode} currency migration" do
        post_json "/billing/api/org/#{organization.extid}/migrate-currency",
          { new_price_id: 'price_free_month', mode: mode }

        expect(last_response.status).to eq(400)
        expect(last_response.body).to include('Invalid price ID')
        expect(Stripe::Subscription).not_to have_received(:update)
      end
    end
  end

  context 'with a catalog cached by an earlier release' do
    before do
      pull(paid_month, paid_year)
      store_as_earlier_release(free_month)
    end

    it 'does not sell the $0 price before the next pull, and still resolves it' do
      get "/billing/plans/#{plan_id}/monthly"

      expect(last_response.location).to include('/signup')
      expect(Stripe::Checkout::Session).not_to have_received(:create)
      expect(Billing::PlanValidator.resolve_plan_id('price_free_month')).to eq(plan_id)
    end

    # Stripe does not change product.updated when a price changes
    it 'sells the paid price after a pull with an unchanged product' do
      pull(paid_month, free_month, paid_year)

      expect(plan.price_for('month')['stripe_price_id']).to eq('price_paid_month')
      expect(plan.for_sale?('price_free_month')).to be(false)
      expect(Billing::PlanValidator.resolve_plan_id('price_free_month')).to eq(plan_id)
    end
  end

  context 'with price webhooks for one unchanged product' do
    it 'sells the paid price whichever event arrives first' do
      [free_month, paid_month, paid_year].permutation.each do |order|
        Billing::Plan.clear_cache
        order.each { |price| receive_price_event('price.created', price) }

        expect(plan.prices_hash.transform_values { |row| row['stripe_price_id'] })
          .to eq('month' => 'price_paid_month', 'year' => 'price_paid_year')
        expect(plan.active).to eq('true')
      end
    end

    it 'does not fill a missing interval with an archived price' do
      receive_price_event('price.created', paid_year)
      receive_price_event('price.updated', build_price('price_archived', 900, active: false))

      expect(plan.price_for('month')).to be_nil
    end

    it 'does not fill a missing interval with a price in another currency' do
      receive_price_event('price.created', paid_year)
      other = Stripe::Price.construct_from(build_price('price_eur', 900).to_hash.merge(currency: 'eur'))
      receive_price_event('price.created', other)

      expect(plan.price_for('month')).to be_nil
    end

    it 'updates the plan from the paid price when the $0 price is listed first' do
      pull(paid_month)
      catalog::PlanPersister.prune_stale_plans([])
      expect(plan.active).to eq('false')

      newer = build_product(updated: 1_700_000_500)
      [free_month, build_price('price_new_month', 1200)].each do |price|
        catalog::PlanPersister.upsert_from_stripe_data(catalog::DataExtractor.call(newer, price))
      end

      expect(plan.active).to eq('true')
      expect(plan.price_for('month')['stripe_price_id']).to eq('price_new_month')
    end

    it 'activates a new plan whose first event is for an archived $0 price' do
      receive_price_event('price.updated', build_price('price_free_month', 0, active: false))
      receive_price_event('price.created', paid_month)

      expect(plan.active).to eq('true')
      expect(plan.price_for('month')['stripe_price_id']).to eq('price_paid_month')
    end

    it 'takes the paid price of a replacement product that is older' do
      pull(paid_month)
      replacement = Stripe::Product.construct_from(build_product(updated: 1_600_000_000).to_hash.merge(id: 'prod_new'))
      [free_month, build_price('price_new_month', 1200)].each do |price|
        catalog::PlanPersister.upsert_from_stripe_data(catalog::DataExtractor.call(replacement, price))
      end

      expect(plan.price_for('month')['stripe_price_id']).to eq('price_new_month')
    end

    it 'does not replace a stored price when the product is unchanged' do
      receive_price_event('price.created', paid_month)
      receive_price_event('price.created', build_price('price_other_month', 1200))

      expect(plan.price_for('month')['stripe_price_id']).to eq('price_paid_month')
    end

    it 'keeps the plan active when the $0 price is archived or deleted' do
      pull(free_month, paid_month)
      newer = build_product(updated: 1_700_000_500)
      allow(Stripe::Product).to receive(:retrieve).and_return(newer)
      catalog::PlanPersister.upsert_from_stripe_data(
        catalog::DataExtractor.call(newer, build_price('price_free_month', 0, active: false)),
      )
      expect(plan.active).to eq('true')

      Billing::Plan.rebuild_stripe_price_id_cache
      receive_price_event('price.deleted', free_month)
      expect(plan.active).to eq('true')
    end
  end

  it 'does not list a plan that has only complimentary prices' do
    pull(free_month)

    get '/billing/api/plans'

    expect(JSON.parse(last_response.body)['plans'].map { |row| row['id'] }).not_to include(plan_id)
  end

  it 'still lists the free tier when it has a $0 price in Stripe' do
    free_product = Stripe::Product.construct_from(product.to_hash.merge(metadata: product.metadata.to_hash.merge(tier: 'free')))
    pull(free_month, from: free_product)

    get '/billing/api/plans'

    rows = JSON.parse(last_response.body)['plans'].select { |row| row['id'] == plan_id }
    expect(rows.map { |row| [row['interval'], row['amount'], row['stripe_price_id']] }).to eq([['month', 0, nil]])
  end

  # Each process keeps its own price ID lookup, and only the one that writes
  # the catalog rebuilds it.
  context 'when another process changed the catalog' do
    def keep_lookup
      Billing::Plan.rebuild_stripe_price_id_cache
      lookup = Billing::Plan.stripe_price_id_cache
      yield
      Billing::Plan.instance_variable_set(:@stripe_price_id_cache, lookup)
    end

    it 'resolves a subscription on a price that is new to this process' do
      pull(paid_month, paid_year)
      store_as_earlier_release(free_month)
      keep_lookup { pull(paid_month, free_month, paid_year) }

      expect(Billing::PlanValidator.resolve_plan_id('price_paid_month')).to eq(plan_id)
    end

    it 'stops selling a price that is now marked complimentary' do
      pull(paid_month)
      loaded = Billing::Plan.find_by_stripe_price_id('price_paid_month')
      expect(loaded.for_sale?('price_paid_month')).to be(true)
      keep_lookup { pull(build_price('price_paid_month', 900, metadata: { complimentary: 'true' })) }

      expect(loaded.for_sale?('price_paid_month')).to be(false)
    end

    it 'does not resolve a price that no plan has' do
      pull(paid_month)

      expect(Billing::Plan.find_by_stripe_price_id('price_unknown')).to be_nil
    end
  end

  it 'follows a complimentary marker that is added to or taken off a price' do
    marked = build_price('price_paid_month', 900, metadata: { complimentary: 'true' })

    pull(paid_month)
    pull(marked)
    expect(plan.for_sale?('price_paid_month')).to be(false)

    pull(paid_month)
    expect(plan.for_sale?('price_paid_month')).to be(true)
    expect(plan.complimentary_prices.keys).to be_empty
  end

  it 'keeps the $0 price of a config-only catalog out of the interval prices' do
    rows = [
      { 'interval' => 'month', 'amount' => 900, 'price_id' => 'price_cfg_paid' },
      { 'interval' => 'month', 'amount' => 0, 'price_id' => 'price_cfg_free' },
    ]
    catalog::ConfigLoader.send(:upsert_plan_from_config, plan_id, { 'name' => 'Comp', 'tier' => 'single_team' }, rows)

    expect(plan.price_for('month')['stripe_price_id']).to eq('price_cfg_paid')
    expect(plan.all_stripe_price_ids).to contain_exactly('price_cfg_paid', 'price_cfg_free')
  end
end
