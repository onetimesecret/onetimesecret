# apps/web/billing/spec/operations/process_webhook_event/federation/sso_mailbox_gate_spec.rb
#
# frozen_string_literal: true

# Exercise the webhook, pending-claim and migration paths with persisted
# legacy hashes. A billing contact or an SSO assertion is not mailbox proof.
# Run: tests/lanes/run billing --only apps/web/billing/spec/operations/process_webhook_event/federation/sso_mailbox_gate_spec.rb

require_relative '../../../support/billing_spec_helper'
require_relative '../shared_examples'
require_relative '../../../../operations/process_webhook_event'
require_relative '../../../../operations/reconcile_federated_deletion'
require_relative '../../../../models/pending_federated_subscription'
require 'onetime/cli'
require 'auth/operations/ensure_default_workspace'
require 'auth/operations/set_customer_verification'

RSpec.describe 'ProcessWebhookEvent: federated sync honours the mailbox gate', :integration, :process_webhook_event do
  let(:email) { "sso-gate-#{SecureRandom.hex(8)}@example.com" }
  let(:email_hash) { Onetime::Utils::EmailHash.compute(email) }
  let(:stripe_customer_id) { "cus_sso_gate_#{SecureRandom.hex(6)}" }
  let(:stripe_subscription_id) { "sub_sso_gate_#{SecureRandom.hex(6)}" }
  let(:extra_organizations) { [] }
  let(:extra_customers) { [] }

  around do |example|
    original_secret = ENV['FEDERATION_SECRET']
    ENV['FEDERATION_SECRET'] = 'test_federation_secret_32chars!'
    example.run
  ensure
    ENV['FEDERATION_SECRET'] = original_secret
  end

  before do
    # The billing lane boots in standalone mode; enable paid entitlement readers.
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

    expect(Billing::Plan.load_from_config('identity_plus_v1')[:entitlements]).to include('custom_branding')
  end

  after do
    Billing::PendingFederatedSubscription.find_by_email_hash(email_hash)&.destroy!
    Billing::PendingFederatedSubscription.unindex_recent(email_hash) rescue nil
    extra_organizations.each { |org| org.destroy! rescue nil }
    extra_customers.each { |cust| cust.destroy! rescue nil }
    @organization&.destroy! rescue nil
    @customer&.destroy! rescue nil
  end

  def pending_record
    Billing::PendingFederatedSubscription.find_by_email_hash(email_hash)
  end

  def subscription_event(type: 'customer.subscription.updated', status: 'active', plan: 'identity_plus_v1')
    Stripe::Event.construct_from({
      id: "evt_sso_gate_#{SecureRandom.hex(8)}",
      object: 'event',
      type: type,
      created: Time.now.to_i,
      data: {
        object: {
          id: stripe_subscription_id,
          object: 'subscription',
          customer: stripe_customer_id,
          status: status,
          metadata: { Billing::Metadata::FIELD_PLAN_ID => plan },
          items: { data: [{ current_period_end: (Time.now + (30 * 24 * 60 * 60)).to_i }] },
        },
      },
    })
  end

  def subscription_updated_event
    subscription_event
  end

  def dispatch(event)
    Billing::Operations::ProcessWebhookEvent.new(event: event).call
  end

  # A webhook before any account exists here stores the pending record.
  def store_initial_pending
    expect(dispatch(subscription_updated_event)).to eq(:pending_stored)
    expect(pending_record).not_to be_nil
  end

  # SSO JIT provisioning: IdP-asserted address, no mailbox proof. The claim
  # is deferred and the pending record is left for re-claim.
  def provision_sso_workspace
    @customer = Onetime::Customer.create!(
      email: email, role: 'customer', verified: true,
      verified_by: 'sso', provisioning_origin: 'sso_jit',
    )
    expect(@customer.verified?).to be(true)
    expect(@customer.mailbox_verified?).to be(false)

    @organization = Auth::Operations::EnsureDefaultWorkspace.new(
      customer: @customer, require_verification: true,
    ).call[:organization]
    expect(@organization.subscription_federated?).to be(false)
    expect(@organization.email_hash.to_s).to be_empty
  end

  # Legacy rows can carry a hash even when no verified owner matches.
  def seed_legacy_hash(org = @organization, billing_email: email)
    org.billing_email = billing_email
    org.email_hash = email_hash # Simulate a persisted pre-migration index entry.
    org.save
    expect(org.email_hash).to eq(email_hash)
  end

  it 'does not apply the plan to an SSO-only workspace or destroy its deferred pending record' do
    store_initial_pending
    provision_sso_workspace
    expect(pending_record).not_to be_nil
    seed_legacy_hash

    # The next subscription webhook goes through the real handler path
    # (SubscriptionUpdated -> process_with_federation -> update_federated_org).
    second = subscription_updated_event
    dispatch(second)

    @organization.refresh!
    @customer.refresh!
    expect(@customer.mailbox_verified?).to be(false)

    aggregate_failures 'mailbox gate on the direct sync' do
      expect(@organization.subscription_federated?).to be(false)
      expect(@organization.planid.to_s).not_to eq('identity_plus_v1')
      expect(@organization.can?('custom_branding')).to be(false)
      expect(pending_record).not_to be_nil
    end

    # The deferred webhook refreshed the pending record: newest state wins.
    expect(pending_record.source_stripe_event_id).to eq(second.id)
  end

  it 'applies the refreshed pending record once an operator records mailbox proof' do
    store_initial_pending
    provision_sso_workspace
    seed_legacy_hash
    dispatch(subscription_updated_event)
    expect(pending_record).not_to be_nil

    verification = Auth::Operations::SetCustomerVerification.new(
      customer: @customer, verified: true, verified_by: 'cli_provision',
    )
    expect(verification.call).to eq(:success)
    expect(verification.federation_claimed?).to be(true)

    @organization.refresh!
    expect(@organization.subscription_federated?).to be(true)
    expect(@organization.planid).to eq('identity_plus_v1')
    expect(@organization.can?('custom_branding')).to be(true)
    expect(pending_record).to be_nil

    # Now mailbox-verified: the next webhook syncs the workspace directly.
    expect(dispatch(subscription_event(plan: 'free_v1'))).to eq(:federated_only)
    @organization.refresh!
    expect(@organization.planid).to eq('free_v1')
    expect(pending_record).to be_nil
  end

  it 'still syncs a workspace whose owner has mailbox proof and retires the pending record' do
    store_initial_pending
    @customer = Onetime::Customer.create!(email: email, role: 'customer', verified: true, verified_by: 'email')
    @organization = Auth::Operations::EnsureDefaultWorkspace.new(customer: @customer).call[:organization]
    @organization.refresh!
    expect(@organization.planid).to eq('identity_plus_v1')
    expect(pending_record).to be_nil

    expect(dispatch(subscription_event(plan: 'free_v1'))).to eq(:federated_only)
    @organization.refresh!
    expect(@organization.planid).to eq('free_v1')
    expect(@organization.can?('custom_branding')).to be(false)
    expect(pending_record).to be_nil
  end

  it 'reconciles an acknowledged cancellation after Stripe metadata is backfilled' do
    store_initial_pending
    @customer = Onetime::Customer.create!(email: email, role: 'customer', verified: true, verified_by: 'email')
    @organization = Auth::Operations::EnsureDefaultWorkspace.new(customer: @customer).call[:organization]
    expect(@organization.can?('custom_branding')).to be(true)

    stripe_customer = Stripe::Customer.retrieve(stripe_customer_id)
    stripe_customer.metadata = { email_hash: email_hash }
    deletion = subscription_event(type: 'customer.subscription.deleted', status: 'canceled')
    expect(dispatch(deletion)).to eq(:pending_stored)
    expect(pending_record).to be_nil
    @organization.refresh!
    expect(@organization.can?('custom_branding')).to be(true)

    stripe_customer.metadata = Onetime::Utils::EmailHash.customer_metadata_update(stripe_customer.metadata, email_hash)
    subscription = deletion.data.object
    allow(Stripe::Subscription).to receive(:retrieve).with(subscription.id).and_return(subscription)
    allow(Stripe::Subscription).to receive(:list).with(customer: stripe_customer_id, status: 'all', limit: 100)
      .and_return(double(auto_paging_each: [subscription].each))

    reconciliation = Billing::Operations::ReconcileFederatedDeletion
    expect(reconciliation.call(subscription.id)).to include('Would reconcile 1')
    @organization.refresh!
    expect(@organization.can?('custom_branding')).to be(true)
    expect(reconciliation.call(subscription.id, run: true)).to include('Reconciled 1')
    @organization.refresh!
    expect(@organization.planid).to eq('free_v1')
    expect(@organization.can?('custom_branding')).to be(false)
    membership = Onetime::OrganizationMembership.active_for_org(@organization).first
    expect(membership.entitlements_plan.to_a).not_to include('custom_branding')
  end

  it 'does not grant a subscription on autoverification alone' do
    allow(Onetime.auth_config).to receive(:verify_account_loaded?).and_return(true)
    @customer = Onetime::Customer.create!(email: email, role: 'customer', verified: true, verified_by: 'autoverify')
    expect(@customer.mailbox_verified?).to be(false)
    expect(@customer.federation_claim_deferred?).to be(false)
    @organization = Auth::Operations::EnsureDefaultWorkspace.new(customer: @customer).call[:organization]
    seed_legacy_hash

    expect(dispatch(subscription_updated_event)).to eq(:pending_stored)
    @organization.refresh!
    expect(@organization.subscription_federated?).to be(false)
    expect(@organization.planid).not_to eq('identity_plus_v1')
    expect(pending_record).not_to be_nil
  end

  # Standard signup on a deployment with a verification step: the customer is
  # unverified, the signup hook defers the claim, and the webhook gate must
  # read the same rule off the record (#4754 review, F1).
  def provision_unverified_signup_workspace
    @customer = Onetime::Customer.create!(email: email, role: 'customer', provisioning_origin: 'canonical_signup')
    expect(@customer.verified?).to be(false)
    expect(@customer.federation_claim_deferred?).to be(true)

    @organization = Auth::Operations::EnsureDefaultWorkspace.new(
      customer: @customer, require_verification: true,
    ).call[:organization]
    expect(@organization.subscription_federated?).to be(false)
    expect(@organization.email_hash.to_s).to be_empty
  end

  describe 'an unverified standard signup on a deployment with a verification step' do
    before { allow(Onetime.auth_config).to receive(:verify_account_loaded?).and_return(true) }

    it 'does not apply the plan to the workspace or destroy its deferred pending record' do
      store_initial_pending
      provision_unverified_signup_workspace
      expect(pending_record).not_to be_nil
      seed_legacy_hash

      second = subscription_updated_event
      expect(dispatch(second)).to eq(:pending_stored)

      @organization.refresh!
      aggregate_failures 'mailbox gate on the direct sync' do
        expect(@organization.subscription_federated?).to be(false)
        expect(@organization.planid.to_s).not_to eq('identity_plus_v1')
        expect(@organization.can?('custom_branding')).to be(false)
        expect(pending_record).not_to be_nil
        expect(pending_record.source_stripe_event_id).to eq(second.id)
      end
    end

    it 'applies the refreshed pending record once the verification step stamps mailbox proof' do
      store_initial_pending
      provision_unverified_signup_workspace
      seed_legacy_hash
      dispatch(subscription_updated_event)
      expect(pending_record).not_to be_nil

      # after_verify_account: Rodauth has committed the Verified row and the
      # hook stamps 'email'.
      verification = Auth::Operations::SetCustomerVerification.new(
        customer: @customer, verified: true, verified_by: 'email', rodauth_already_synced: true,
      )
      expect(verification.call).to eq(:success)
      expect(verification.federation_claimed?).to be(true)

      @organization.refresh!
      expect(@organization.subscription_federated?).to be(true)
      expect(@organization.planid).to eq('identity_plus_v1')
      expect(@organization.can?('custom_branding')).to be(true)
      expect(pending_record).to be_nil

      expect(dispatch(subscription_event(plan: 'free_v1'))).to eq(:federated_only)
      @organization.refresh!
      expect(@organization.planid).to eq('free_v1')
    end
  end

  it 'requires mailbox proof even when the deployment has no verification step' do
    # A mode the environment chose: unset, the record rule defers instead
    # (the next example), and this one would follow the caller's environment.
    allow(Onetime.auth_config).to receive_messages(simple_by_default?: false, verify_account_loaded?: false)
    @customer = Onetime::Customer.create!(email: email, role: 'customer', provisioning_origin: 'canonical_signup')
    expect(@customer.federation_claim_deferred?).to be(false)
    @organization = Auth::Operations::EnsureDefaultWorkspace.new(customer: @customer, require_verification: true).call[:organization]
    seed_legacy_hash

    expect(dispatch(subscription_updated_event)).to eq(:pending_stored)
    @organization.refresh!
    expect(@organization.subscription_federated?).to be(false)
    expect(@organization.planid).not_to eq('identity_plus_v1')
    expect(pending_record).not_to be_nil
  end

  it 'stores the subscription as pending for an unverified standard signup when the process resolved simple mode by default' do
    # bin/ots billing webhooks replay from a host shell, or a billing worker
    # started without AUTHENTICATION_MODE, resolves simple mode on a full-mode
    # install and reads verify_account_loaded? as false with nothing raised.
    # The record rule fails closed on the unsettled mode, so the direct sync
    # defers like the claim instead of applying the plan to a workspace whose
    # owner the install has yet to verify (#4754 review, F1 follow-up).
    allow(Onetime.auth_config).to receive_messages(simple_by_default?: true, verify_account_loaded?: false)
    store_initial_pending
    @customer = Onetime::Customer.create!(email: email, role: 'customer', provisioning_origin: 'canonical_signup')
    expect(@customer.federation_claim_deferred?).to be(true)
    @organization = Auth::Operations::EnsureDefaultWorkspace.new(customer: @customer).call[:organization]
    expect(@organization.subscription_federated?).to be(false)
    expect(pending_record).not_to be_nil
    seed_legacy_hash

    second = subscription_updated_event
    expect(dispatch(second)).to eq(:pending_stored)

    @organization.refresh!
    aggregate_failures 'mailbox gate on an unsettled auth mode' do
      expect(@organization.subscription_federated?).to be(false)
      expect(@organization.planid.to_s).not_to eq('identity_plus_v1')
      expect(@organization.can?('custom_branding')).to be(false)
      expect(pending_record).not_to be_nil
      expect(pending_record.source_stripe_event_id).to eq(second.id)
    end
  end

  def reconcile_identity
    command = Onetime::CLI::BackfillEmailHashCommand.new
    stats = { total: 0, updated: 0, errors: [] }
    command.send(:process_organization, @organization.objid, 0, 1, stats, false, false)
    expect(stats).to include(updated: 1, errors: [])
    @organization = Onetime::Organization.load(@organization.objid)
  end

  [false, true].each do |direct|
    it "#{direct ? 'preserves direct billing' : 'revokes the old grant'} when replacing a legacy hash with a verified identity" do
      store_initial_pending
      @customer = Onetime::Customer.create!(email: email, role: 'customer', verified: true, verified_by: 'email')
      @organization = Auth::Operations::EnsureDefaultWorkspace.new(customer: @customer).call[:organization]
      expect(@organization.can?('custom_branding')).to be(true)
      @organization.email_hash = 'legacy'
      if direct
        @organization.stripe_customer_id = stripe_customer_id
        @organization.stripe_subscription_id = stripe_subscription_id
      end
      @organization.save
      reconcile_identity
      expect(@organization.email_hash).to eq(email_hash)
      expect(@organization.planid).to eq(direct ? 'identity_plus_v1' : 'free_v1')
      expect(@organization.can?('custom_branding')).to be(direct)
      expect(@organization.stripe_subscription_id).to eq(stripe_subscription_id) if direct
    end
  end

  it 'revokes a legacy SSO grant during backfill and does not re-grant it' do
    # The state an SSO default workspace created before the deferral existed
    # can be in: hashed and federated at creation.
    provision_sso_workspace
    seed_legacy_hash
    Billing::Operations::ApplySubscriptionToOrg.call(
      @organization, subscription_updated_event.data.object, owner: false, save: false
    )
    @organization.mark_subscription_federated!
    @organization.save
    @organization.refresh!
    expect(@organization.planid).to eq('identity_plus_v1')
    expect(@organization.can?('custom_branding')).to be(true)

    membership = Onetime::OrganizationMembership.active_for_org(@organization).first
    expect(membership.entitlements_plan.to_a).to include('custom_branding')
    reconcile_identity
    expect(@organization.email_hash.to_s).to be_empty
    expect(@organization.subscription_federated?).to be(false)
    expect(@organization.planid).to eq('free_v1')
    expect(@organization.can?('custom_branding')).to be(false)
    expect(membership.entitlements_plan.to_a).not_to include('custom_branding')

    # Once it no longer has a paid plan, a new grant waits for proof.
    dispatch(subscription_updated_event)
    @organization.refresh!
    expect(@organization.planid).to eq('free_v1')
    expect(pending_record).not_to be_nil
  end

  it 'keeps a cancellation pending without changing the unverified workspace' do
    store_initial_pending
    provision_sso_workspace
    seed_legacy_hash

    expect(dispatch(subscription_event(type: 'customer.subscription.deleted', status: 'canceled'))).to eq(:pending_stored)
    @organization.refresh!
    expect(@organization.subscription_status).not_to eq('canceled')
    expect(pending_record.subscription_status).to eq('canceled')
    expect(@organization.planid).to eq('free_v1')
    expect(@organization.can?('custom_branding')).to be(false)
  end

  it 'refreshes the pending record when a deferred workspace is paused, without marking it synced' do
    store_initial_pending
    provision_sso_workspace
    seed_legacy_hash

    paused = subscription_event(type: 'customer.subscription.paused', status: 'paused')
    dispatch(paused)
    @organization.refresh!
    expect(@organization.subscription_status).not_to eq('paused')
    # The deferred workspace received nothing, so it records no sync, and the
    # refreshed record survives for the claim that follows verification.
    expect(@organization.subscription_sync_version.to_s).to be_empty
    expect(pending_record).not_to be_nil
    expect(pending_record.subscription_status).to eq('paused')
    expect(pending_record.source_stripe_event_id).to eq(paused.id)
    expect(pending_record.active?).to be(false)
  end

  # #4754 review (NB): for a workspace that is not deferred the pause is a
  # direct sync, so it must record the sync order and retire a stale active
  # record as update_federated_org and clear_federated_org do. Without that,
  # a record stored before the workspace had its email hash survived the
  # pause, and the next claim retry (a repeat verification of the owner)
  # replayed its active snapshot over the pause.
  describe 'a pause reaching a workspace whose owner has mailbox proof' do
    def provision_mailbox_verified_workspace
      @customer = Onetime::Customer.create!(email: email, role: 'customer', verified: true, verified_by: 'email')
      org       = Auth::Operations::EnsureDefaultWorkspace.new(customer: @customer).call[:organization]
      # Model a verified workspace not yet indexed when the webhook arrived.
      org.email_hash = nil
      org.save
      @organization = Onetime::Organization.load(org.objid)
    end

    it 'records the sync order and retires the stale active record, so a claim retry cannot replay it' do
      provision_mailbox_verified_workspace
      store_initial_pending
      stored_version = pending_record.sync_version
      seed_legacy_hash

      expect(dispatch(subscription_event(type: 'customer.subscription.paused', status: 'paused'))).to eq(:federated_only)
      @organization.refresh!
      aggregate_failures 'pause as a direct sync' do
        expect(@organization.subscription_status).to eq('paused')
        expect(@organization.subscription_sync_version.to_i).to be > stored_version.to_i
        expect(@organization.subscription_synced_at.to_s).not_to be_empty
        expect(pending_record).to be_nil
      end

      # The documented retry: a repeat verification with the same proof.
      verification = Auth::Operations::SetCustomerVerification.new(customer: @customer, verified: true, verified_by: 'email')
      expect(verification.call).to eq(:no_change)
      expect(verification.federation_claimed?).to be(false)
      @organization.refresh!
      expect(@organization.subscription_status).to eq('paused')
      expect(@organization.planid.to_s).not_to eq('identity_plus_v1')
    end
  end

  def operator_verify(customer, verified_by)
    Auth::Operations::SetCustomerVerification.new(
      customer: customer, verified: true, verified_by: verified_by,
    ).call
  end

  it 'does not sync a sibling owned by another mailbox even if its billing email matches' do
    store_initial_pending
    provision_sso_workspace
    seed_legacy_hash
    owner = Onetime::Customer.create!(email: "sibling-#{SecureRandom.hex(8)}@example.com", role: 'customer', verified: true, verified_by: 'email')
    extra_customers << owner
    sibling = Onetime::Organization.create!('Team', owner, owner.email)
    extra_organizations << sibling
    seed_legacy_hash(sibling, billing_email: email.upcase)
    expect(dispatch(subscription_updated_event)).to eq(:pending_stored)
    expect(operator_verify(owner, 'email')).to eq(:no_change)
    sibling.refresh!
    expect(sibling.planid).not_to eq('identity_plus_v1')
    expect(pending_record).not_to be_nil
    expect(operator_verify(@customer, 'cli_provision')).to eq(:success)
    @organization.refresh!
    expect(@organization.can?('custom_branding')).to be(true)
    expect(pending_record).to be_nil
  end
end
