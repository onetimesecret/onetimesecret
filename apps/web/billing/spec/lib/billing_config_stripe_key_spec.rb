# apps/web/billing/spec/lib/billing_config_stripe_key_spec.rb
#
# frozen_string_literal: true

# Resolution rules for the Stripe API key: ENV['STRIPE_API_KEY'] first, then
# the billing.yaml key, except that a blank value or a placeholder
# ('nostripekey' is what older copies of etc/examples/billing.example.yaml
# fall back to when STRIPE_API_KEY is unset) resolves to nil. The boot check
# (StripeSetup) treats a placeholder as no key, and every other reader only
# tests for a blank value, so the accessor is where a placeholder has to
# stop: a reader that got 'nostripekey' handed it to Stripe as the API key.
# ENV access is stubbed (never mutated) so nothing leaks between examples.
#
# Run: tests/lanes/run billing --only apps/web/billing/spec/lib/billing_config_stripe_key_spec.rb

require_relative '../support/billing_spec_helper'

RSpec.describe Onetime::BillingConfig, '#stripe_key' do
  subject(:billing_config) { Onetime.billing_config }

  def stub_env_key(value)
    allow(ENV).to receive(:fetch).and_call_original
    allow(ENV).to receive(:fetch).with('STRIPE_API_KEY', nil).and_return(value)
  end

  def stub_config(hash)
    allow(billing_config).to receive(:config).and_return(hash)
  end

  before do
    stub_env_key(nil)
    stub_config({})
    allow(OT).to receive(:ld)
  end

  it 'returns nil when no key is configured' do
    expect(billing_config.stripe_key).to be_nil
  end

  it 'returns the billing.yaml key' do
    stub_config('stripe_key' => 'sk_test_from_yaml')
    expect(billing_config.stripe_key).to eq('sk_test_from_yaml')
  end

  it 'returns the ENV key ahead of the billing.yaml key' do
    stub_env_key('sk_test_from_env')
    stub_config('stripe_key' => 'sk_test_from_yaml')
    expect(billing_config.stripe_key).to eq('sk_test_from_env')
  end

  ['', '   ', 'nostripekey', 'CHANGEME', ' nostripekey '].each do |not_a_key|
    it "returns nil when the billing.yaml key is #{not_a_key.inspect}" do
      stub_config('stripe_key' => not_a_key)
      expect(billing_config.stripe_key).to be_nil
    end

    it "returns nil when the ENV key is #{not_a_key.inspect}" do
      stub_env_key(not_a_key)
      expect(billing_config.stripe_key).to be_nil
    end
  end

  # ENV still decides when it is set: a placeholder there is not replaced by
  # the file's key (validate_webhook_signing_secret! relies on the same rule).
  it 'does not fall back to the billing.yaml key when the ENV key is a placeholder' do
    stub_env_key('nostripekey')
    stub_config('stripe_key' => 'sk_test_in_yaml_is_masked_by_env')
    expect(billing_config.stripe_key).to be_nil
  end

  describe 'a reader that only tests for a blank key' do
    around do |example|
      original       = Stripe.api_key
      Stripe.api_key = nil
      example.run
    ensure
      Stripe.api_key = original
    end

    it 'does not hand the placeholder to Stripe (Billing::Plan)' do
      stub_config('stripe_key' => 'nostripekey')
      allow(OT).to receive(:le)

      expect { Billing::Plan.send(:ensure_stripe_configured!) }
        .to raise_error(Stripe::AuthenticationError, /No Stripe API key available/)
      expect(Stripe.api_key).to be_nil
    end
  end
end
