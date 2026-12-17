# frozen_string_literal: true

require 'securerandom'
require 'stripe'
require 'yaml'
require_relative 'support/stripe_mock_factory'

RSpec.describe StripeMockFactory do
  it 'uses the same Stripe API version as the tracked deployment template' do
    fixture = File.expand_path('billing.test.yaml', __dir__)
    template = File.expand_path('../../../../etc/examples/billing.example.yaml', __dir__)

    expect(YAML.safe_load_file(fixture).fetch('stripe_api_version'))
      .to eq(YAML.safe_load_file(template).fetch('stripe_api_version'))
  end

  it 'puts both billing period timestamps on the subscription item' do
    subscription = described_class.build_subscription
    item = subscription.items.data.first

    expect(subscription.to_hash.keys).not_to include(:current_period_start, :current_period_end)
    expect(item.current_period_start).to be_an(Integer)
    expect(item.current_period_end).to be > item.current_period_start
  end

  it 'preserves unexpanded discount IDs in subscription fixtures' do
    expect(described_class.build_subscription.discounts).to eq([])

    subscription = described_class.build_subscription('discounts' => ['di_test'])
    expect(subscription.discounts).to eq(['di_test'])
  end

  %i[build_invoice build_upcoming_invoice].each do |builder|
    it "omits the removed payment intent field from #{builder} and preserves discount IDs" do
      expect(described_class.public_send(builder).discounts).to eq([])

      invoice = described_class.public_send(builder, 'discounts' => ['di_test'])
      expect(invoice.discounts).to eq(['di_test'])
      expect(invoice.to_hash).not_to have_key(:payment_intent)
    end
  end
end
