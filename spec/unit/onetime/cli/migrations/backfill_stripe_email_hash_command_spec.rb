# spec/unit/onetime/cli/migrations/backfill_stripe_email_hash_command_spec.rb
#
# frozen_string_literal: true

# Unit tests for BackfillStripeEmailHashCommand#process_stripe_customer.
#
# Covers retry logic for Stripe::RateLimitError (up to MAX_RATE_LIMIT_RETRIES),
# fallthrough to error recording for non-retryable Stripe errors, and general
# StandardError handling.
#
# Run: pnpm run test:rspec spec/unit/onetime/cli/migrations/backfill_stripe_email_hash_command_spec.rb

require 'spec_helper'
require 'onetime/cli'

RSpec.describe Onetime::CLI::BackfillStripeEmailHashCommand do
  subject(:command) { described_class.new }

  let(:stripe_customer_id) { 'cus_abc123' }
  let(:billing_email) { 'user@example.com' }
  let(:email_hash) { 'abcdef01' * 4 }

  let(:org) do
    double('Organization',
      extid: 'org_ext_1',
      stripe_customer_id: stripe_customer_id,
      federation_owner: double('Account', email: billing_email, mailbox_verified?: true),
    )
  end

  # A customer with no pre-existing email_hash metadata.
  let(:stripe_customer) do
    double('Stripe::Customer',
      metadata: {},
    )
  end

  let(:stats) do
    { total: 0, updated: 0, skipped_no_email: 0, skipped_has_hash: 0, errors: [] }
  end

  before do
    allow(command).to receive(:puts)
    allow(command).to receive(:print)
    allow(command).to receive(:print_progress)
    allow(command).to receive(:sleep)
    allow(OT).to receive(:le)
    allow(Onetime::Utils::EmailHash).to receive(:compute).with(billing_email).and_return(email_hash)
  end

  # ---------------------------------------------------------------------------
  # Happy path
  # ---------------------------------------------------------------------------

  describe '#process_stripe_customer (happy path)' do
    before do
      allow(Stripe::Customer).to receive(:retrieve).with(stripe_customer_id).and_return(stripe_customer)
      allow(Stripe::Customer).to receive(:update)
    end

    it 'increments stats[:total] and stats[:updated]' do
      command.send(:process_stripe_customer, org, 0, 1, stats, false, false)

      expect(stats[:total]).to eq(1)
      expect(stats[:updated]).to eq(1)
    end

    it 'calls Stripe::Customer.update with verified account metadata in metadata' do
      command.send(:process_stripe_customer, org, 0, 1, stats, false, false)

      expect(Stripe::Customer).to have_received(:update).with(
        stripe_customer_id,
        metadata: { 'account_email_hash' => email_hash, 'email_hash' => '' },
      )
    end

    it 'reconciles an existing legacy entry and leaves other metadata alone' do
      allow(stripe_customer).to receive(:metadata).and_return({ 'email_hash' => 'old', 'note' => 'keep' })
      command.send(:process_stripe_customer, org, 0, 1, stats, false, false)
      expect(Stripe::Customer).to have_received(:update).with(stripe_customer_id,
        metadata: { 'account_email_hash' => email_hash, 'email_hash' => '' })
    end

    it 'clears a stale entry when the account has no mailbox proof' do
      allow(org.federation_owner).to receive(:mailbox_verified?).and_return(false)
      allow(stripe_customer).to receive(:metadata).and_return({ 'email_hash' => 'old' })
      command.send(:process_stripe_customer, org, 0, 1, stats, false, false)
      expect(Stripe::Customer).to have_received(:update).with(stripe_customer_id,
        metadata: { 'account_email_hash' => '', 'email_hash' => '' })
    end

    it 'does not call Stripe::Customer.update in dry-run mode' do
      command.send(:process_stripe_customer, org, 0, 1, stats, true, false)

      expect(Stripe::Customer).not_to have_received(:update)
    end

    it 'still increments stats[:updated] in dry-run mode (counts the preview)' do
      command.send(:process_stripe_customer, org, 0, 1, stats, true, false)

      expect(stats[:updated]).to eq(1)
    end

    it 'leaves matching verified metadata alone' do
      customer_with_hash = double('Stripe::Customer', metadata: { 'account_email_hash' => email_hash })
      allow(Stripe::Customer).to receive(:retrieve).and_return(customer_with_hash)

      command.send(:process_stripe_customer, org, 0, 1, stats, false, false)

      expect(stats[:skipped_has_hash]).to eq(1)
      expect(stats[:updated]).to eq(0)
      expect(Stripe::Customer).not_to have_received(:update)
    end
  end

  # ---------------------------------------------------------------------------
  # Retry logic for Stripe::RateLimitError
  # ---------------------------------------------------------------------------

  describe '#process_stripe_customer retry on Stripe::RateLimitError' do
    let(:rate_limit_error) { Stripe::RateLimitError.new('Rate limit exceeded') }

    context 'when rate-limited once then succeeds' do
      before do
        call_count = 0
        allow(Stripe::Customer).to receive(:retrieve) do
          call_count += 1
          raise rate_limit_error if call_count == 1
          stripe_customer
        end
        allow(Stripe::Customer).to receive(:update)
      end

      it 'retries and completes successfully' do
        command.send(:process_stripe_customer, org, 0, 1, stats, false, false)

        expect(Stripe::Customer).to have_received(:retrieve).twice
        expect(stats[:updated]).to eq(1)
        expect(stats[:errors]).to be_empty
      end

      it 'sleeps before the retry' do
        command.send(:process_stripe_customer, org, 0, 1, stats, false, false)

        expect(command).to have_received(:sleep).with(5).once
      end
    end

    context 'when rate-limited exactly MAX_RATE_LIMIT_RETRIES times then succeeds' do
      let(:max) { described_class::MAX_RATE_LIMIT_RETRIES }

      before do
        call_count = 0
        allow(Stripe::Customer).to receive(:retrieve) do
          call_count += 1
          raise rate_limit_error if call_count <= max
          stripe_customer
        end
        allow(Stripe::Customer).to receive(:update)
      end

      it 'retries up to the limit and succeeds on the final attempt' do
        command.send(:process_stripe_customer, org, 0, 1, stats, false, false)

        expect(Stripe::Customer).to have_received(:retrieve).exactly(max + 1).times
        expect(stats[:updated]).to eq(1)
        expect(stats[:errors]).to be_empty
      end
    end

    context 'when rate-limited more than MAX_RATE_LIMIT_RETRIES times' do
      let(:max) { described_class::MAX_RATE_LIMIT_RETRIES }

      before do
        allow(Stripe::Customer).to receive(:retrieve).and_raise(rate_limit_error)
      end

      it 'records a stripe error after exhausting retries' do
        command.send(:process_stripe_customer, org, 0, 1, stats, false, false)

        expect(Stripe::Customer).to have_received(:retrieve).exactly(max + 1).times
        expect(stats[:errors].size).to eq(1)
        expect(stats[:updated]).to eq(0)
      end

      it 'sleeps with linearly increasing backoff between each retry attempt' do
        command.send(:process_stripe_customer, org, 0, 1, stats, false, false)

        # Expected sleeps: 5*1=5, 5*2=10, 5*3=15 (for MAX_RATE_LIMIT_RETRIES=3)
        (1..max).each_with_index do |n, idx|
          expect(command).to have_received(:sleep).with(5 * n)
        end
        expect(command).to have_received(:sleep).exactly(max).times
      end

      it 'includes the customer id in the recorded error message' do
        command.send(:process_stripe_customer, org, 0, 1, stats, false, false)

        expect(stats[:errors].first).to include(stripe_customer_id)
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Non-retryable Stripe errors
  # ---------------------------------------------------------------------------

  describe '#process_stripe_customer on non-retryable Stripe::StripeError' do
    let(:stripe_error) { Stripe::InvalidRequestError.new('No such customer', 'id') }

    before do
      allow(Stripe::Customer).to receive(:retrieve).and_raise(stripe_error)
    end

    it 'records the error without retrying' do
      command.send(:process_stripe_customer, org, 0, 1, stats, false, false)

      expect(Stripe::Customer).to have_received(:retrieve).once
      expect(stats[:errors].size).to eq(1)
    end

    it 'includes the stripe customer id in the recorded error' do
      command.send(:process_stripe_customer, org, 0, 1, stats, false, false)

      expect(stats[:errors].first).to include(stripe_customer_id)
    end

    it 'does not sleep' do
      command.send(:process_stripe_customer, org, 0, 1, stats, false, false)

      expect(command).not_to have_received(:sleep)
    end
  end

  # ---------------------------------------------------------------------------
  # General (non-Stripe) errors
  # ---------------------------------------------------------------------------

  describe '#process_stripe_customer on StandardError' do
    let(:general_error) { RuntimeError.new('unexpected application error') }

    before do
      allow(Stripe::Customer).to receive(:retrieve).and_raise(general_error)
    end

    it 'records the error using org extid' do
      command.send(:process_stripe_customer, org, 0, 1, stats, false, false)

      expect(stats[:errors].size).to eq(1)
      expect(stats[:errors].first).to include(org.extid)
    end

    it 'does not retry' do
      command.send(:process_stripe_customer, org, 0, 1, stats, false, false)

      expect(Stripe::Customer).to have_received(:retrieve).once
    end

    it 'does not sleep' do
      command.send(:process_stripe_customer, org, 0, 1, stats, false, false)

      expect(command).not_to have_received(:sleep)
    end
  end
end

RSpec.describe Onetime::CLI::BackfillEmailHashCommand do
  subject(:command) { described_class.new }

  let(:owner) { double('Account', mailbox_verified?: true, email: 'member@example.com') }
  let(:org) { double('Organization', federation_owner: owner, subscription_federated?: false, email_hash: 'legacy', extid: 'org_test') }
  let(:stats) { { total: 0, updated: 0, skipped_no_email: 0, skipped_has_hash: 0, errors: [] } }

  before do
    allow(Onetime::Organization).to receive(:load).with('id').and_return(org)
    allow(Onetime::Utils::EmailHash).to receive(:compute).with(owner.email).and_return('ab' * 16)
  end

  it 'previews legacy local records without modifying them' do
    expect(org).not_to receive(:compute_email_hash!)
    expect(org).not_to receive(:persist_fields!)
    command.send(:process_organization, 'id', 0, 1, stats, true, false)
    expect(stats).to include(updated: 1, errors: [])
  end

  # data-migrations.md tells operators the preview counts a federated
  # workspace that --run would move to the free plan under Updated, and that
  # --verbose lists it as "Would reconcile". The preview must not revoke it.
  it 'previews a federated workspace with a stale hash under Updated without revoking it' do
    allow(org).to receive(:subscription_federated?).and_return(true)
    expect(org).not_to receive(:planid=)
    expect(org).not_to receive(:clear_federated_status!)
    expect(org).not_to receive(:persist_fields!)
    expect { command.send(:process_organization, 'id', 0, 1, stats, true, true) }
      .to output(/Would reconcile: org_test/).to_stdout
    expect(stats).to include(updated: 1, errors: [])
  end

  it 'persists a cleared stale local record when proof is unavailable' do
    allow(org).to receive(:federation_owner).and_return(nil)
    expect(org).to receive(:email_hash=).with(nil)
    allow(org).to receive(:email_hash_synced_at=)
    expect(org).not_to receive(:materialize_entitlements_from_config)
    expect(org).to receive(:persist_fields!).with(:email_hash, :email_hash_synced_at).once
    command.send(:process_organization, 'id', 0, 1, stats, false, false)
    expect(stats).to include(updated: 1, errors: [])
  end
end

require 'billing/operations/reconcile_federated_deletion'

RSpec.describe Billing::Operations::ReconcileFederatedDeletion do
  let(:identity) { 'ab' * 16 }
  let(:customer) { Stripe::Customer.construct_from(id: 'cus_1', metadata: { 'email_hash' => 'legacy' }) }
  let(:deleted) { Stripe::Subscription.construct_from(id: 'sub_1', customer: customer.id, status: 'canceled', metadata: {}) }
  let(:org) { double('Federated workspace') }
  let(:subscriptions) { [deleted] }

  before do
    allow(Stripe::Subscription).to receive(:retrieve).with(deleted.id).and_return(deleted)
    allow(Stripe::Customer).to receive(:retrieve).with(customer.id).and_return(customer)
    allow(Stripe::Subscription).to receive(:list).with(customer: customer.id, status: 'all', limit: 100)
      .and_return(double(auto_paging_each: subscriptions.each))
    allow(Billing::PendingFederatedSubscription).to receive(:with_federation_lock).with(identity, wait: 5).and_yield
    allow(Billing::PendingFederatedSubscription).to receive(:find_by_email_hash).with(identity).and_return(nil)
    allow(Onetime::Organization).to receive(:find_federated_by_email_hash).with(identity).and_return([org])
  end

  it 'recovers a deletion the deployed reader could not match before customer backfill' do
    expect(Onetime::Utils::EmailHash.subscription_identity(deleted, customer)).to be_nil
    customer.metadata = Onetime::Utils::EmailHash.customer_metadata_update(customer.metadata, identity)
    expect(described_class.call(deleted.id)).to include('Would reconcile 1')
    expect(Billing::Operations::ApplySubscriptionToOrg).to receive(:apply_free_tier).with(org, owner: false, save: false)
    allow(Billing::PendingFederatedSubscription).to receive(:next_sync_version).and_return(42)
    expect(org).to receive(:mark_subscription_synced!).with(version: 42)
    expect(org).to receive(:save)
    expect(described_class.call(deleted.id, run: true)).to include('Reconciled 1')
  end

  it 'retires a pending paid snapshot even before the receiving region has a matching workspace' do
    customer.metadata = { account_email_hash: identity }
    pending = instance_double(Billing::PendingFederatedSubscription)
    allow(Billing::PendingFederatedSubscription).to receive(:find_by_email_hash).with(identity).and_return(pending)
    allow(Onetime::Organization).to receive(:find_federated_by_email_hash).with(identity).and_return([])
    expect(described_class.call(deleted.id)).to include('Would reconcile 0', 'one pending record')
    expect(pending).to receive(:destroy_if_unchanged!).and_return(true)
    expect(described_class.call(deleted.id, run: true)).to include('Reconciled 0', 'one pending record')
  end

  it 'does not downgrade a replacement subscription' do
    customer.metadata = { account_email_hash: identity }
    subscriptions << double(status: 'trialing')
    expect(Billing::Operations::ApplySubscriptionToOrg).not_to receive(:apply_free_tier)
    expect(described_class.call(deleted.id, run: true)).to include('Skipped')
  end
end
