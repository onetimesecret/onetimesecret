# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Onetime::Utils::EmailHash do
  it 'recovers only verified pre-federation checkouts after customer backfill' do
    account = double(email: 'buyer@example.com', mailbox_verified?: true)
    allow(described_class).to receive(:configured_secret).and_return(nil)
    verified = double(metadata: { 'account_email_hash' => described_class.checkout_identity(account) })
    allow(account).to receive(:mailbox_verified?).and_return(false)
    denied = double(metadata: { 'account_email_hash' => described_class.checkout_identity(account) })
    customer = double(metadata: {})
    expect(described_class.subscription_identity(verified, customer)).to be_nil

    allow(described_class).to receive(:configured_secret).and_return('test-secret')
    allow(account).to receive(:mailbox_verified?).and_return(true)
    hash = described_class.for_account(account)
    customer.metadata.merge!(described_class.customer_metadata_update(customer.metadata, hash))
    expect(described_class.subscription_identity(verified, customer)).to eq(hash)
    expect(described_class.subscription_identity(denied, customer)).to be_nil
  end
end
