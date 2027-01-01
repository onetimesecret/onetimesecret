# apps/web/auth/spec/integration/full/federated_subscription_verify_hook_spec.rb
#
# frozen_string_literal: true

# Exercise Rodauth's real password signup hook with and without the optional
# verification step. Both configurations provision the workspace immediately
# and retain the pending subscription until the owner has mailbox proof.
# The test boot has no verify_account route. The enabled example runs the
# SetCustomerVerification operation used by after_verify_account, and the
# disabled example uses the operator verification path.
#
# Run: tests/lanes/run full-sqlite --only apps/web/auth/spec/integration/full/federated_subscription_verify_hook_spec.rb

require_relative '../../spec_helper'
require 'securerandom'

RSpec.describe 'Federated subscription claim through the real signup/verify hooks',
               type: :integration do
  before(:all) do
    require 'auth/operations/ensure_default_workspace'
    require 'auth/operations/set_customer_verification'
    require 'billing/models/pending_federated_subscription'
  end

  include_context 'region has plans', 'pro_monthly'

  before do
    unless defined?(Auth::Database) && Auth::Database.connection
      skip 'Auth database not configured (run with AUTH_DATABASE_URL set)'
    end
  end

  # Federation requires a configured HMAC secret; EmailHash.compute reads it
  # from ENV first (see lib/onetime/utils/email_hash.rb).
  around do |example|
    original_secret = ENV['FEDERATION_SECRET']
    ENV['FEDERATION_SECRET'] = 'test_federation_secret_32chars!'
    example.run
  ensure
    ENV['FEDERATION_SECRET'] = original_secret
  end

  let(:password) { 'TestPassword123!' }
  let(:created_customers) { [] }
  let(:created_organizations) { [] }

  after do
    created_organizations.each { |org| org.delete! if org&.exists? rescue nil }
    created_customers.each { |cust| cust.delete! if cust&.exists? rescue nil }

    if defined?(@signup_email) && @signup_email
      hash = Onetime::Utils::EmailHash.compute(@signup_email)
      Billing::PendingFederatedSubscription.find_by_email_hash(hash)&.destroy! rescue nil

      row = Auth::Database.connection[:accounts].where(email: @signup_email).first
      if row
        %i[account_verification_keys account_password_hashes accounts].each do |t|
          Auth::Database.connection[t].where(id: row[:id]).delete rescue nil
        end
      end
      Onetime::Customer.find_by_email(@signup_email)&.destroy! rescue nil
    end
  end

  def unique_email(prefix)
    "#{prefix}-#{SecureRandom.hex(8)}@onetimesecret.com"
  end

  # Simulate a Stripe webhook that arrived before the account existed here.
  def create_pending_for(email, status: 'active', planid: 'pro_monthly')
    hash = Onetime::Utils::EmailHash.compute(email)
    pending = Billing::PendingFederatedSubscription.new(hash)
    pending.subscription_status     = status
    pending.planid                  = planid
    pending.subscription_period_end = (Time.now + 30 * 24 * 60 * 60).to_i.to_s
    pending.region                  = 'US'
    pending.received_at             = Time.now.to_i.to_s
    pending.save
    pending
  end

  def pending_exists?(email)
    hash = Onetime::Utils::EmailHash.compute(email)
    !Billing::PendingFederatedSubscription.find_by_email_hash(hash).nil?
  end

  # Drive the REAL standard signup through Rodauth internal_request. This fires
  # the real after_create_account hook (account.rb), which creates the Customer,
  # provisions the default workspace, and applies/defers the federated claim
  # based on the require_verification value it derives from the config predicate.
  def signup_via_rodauth(email)
    Auth::Config.create_account(login: email, password: password)
    Onetime::Customer.find_by_email(email)
  end

  def default_org_for(customer)
    customer.organization_instances.to_a.first
  end

  describe 'verify_account ENABLED: standard signup defers the federated claim' do
    it 'creates the workspace but does NOT claim, then claims once verified' do
      # account.rb computes require_verification from verify_account_loaded?,
      # which reads this flag; force it on so the real signup hook takes the
      # verify-enabled (deferred) branch.
      allow(Onetime.auth_config).to receive(:verify_account_enabled?).and_return(true)

      @signup_email = unique_email('verify-enabled')
      create_pending_for(@signup_email)

      customer = signup_via_rodauth(@signup_email)
      created_customers << customer
      expect(customer).to be_a(Onetime::Customer)
      expect(customer.verified?).to be(false)

      org = default_org_for(customer)
      created_organizations << org

      # Workspace provisioned at signup...
      expect(org).to be_a(Onetime::Organization)
      expect(org.is_default).to be(true)

      # ...but the federated subscription is deferred, not claimed.
      expect(org.subscription_federated?).to be(false)
      expect(org.subscription_status.to_s).to eq('')
      expect(pending_exists?(@signup_email)).to be(true)

      # Now replay exactly what account.rb's after_verify_account hook does once
      # the user proves email ownership: stamp the 'email' provenance. The op
      # claims the deferred federation itself (#4735); the hook runs nothing else.
      Auth::Operations::SetCustomerVerification.new(
        customer: customer,
        verified: true,
        verified_by: 'email',
        rodauth_already_synced: true,
      ).call

      org.refresh!
      expect(org.subscription_federated?).to be(true)
      expect(org.subscription_status.to_s).to eq('active')
      expect(org.planid.to_s).to eq('pro_monthly')
      expect(pending_exists?(@signup_email)).to be(false)

      # The first claim consumed the pending record, so the explicit re-claim an
      # operator verification would drive is a no-op, not a second grant.
      verified_customer = Onetime::Customer.find_by_extid(customer.extid)
      applied = Auth::Operations::EnsureDefaultWorkspace.claim_pending_federation_for(verified_customer)
      expect(applied).to be(false)
      org.refresh!
      expect(org.planid.to_s).to eq('pro_monthly')
    end
  end

  describe 'verify_account DISABLED' do
    it 'retains the pending subscription until an operator verifies the mailbox' do
      allow(Onetime.auth_config).to receive(:verify_account_enabled?).and_return(false)

      @signup_email = unique_email('verify-disabled')
      create_pending_for(@signup_email)

      customer = signup_via_rodauth(@signup_email)
      created_customers << customer
      org = default_org_for(customer)
      created_organizations << org

      expect(customer.mailbox_verified?).to be(false)
      expect(org.subscription_federated?).to be(false)
      expect(org.subscription_status.to_s).to be_empty
      expect(pending_exists?(@signup_email)).to be(true)

      Auth::Operations::SetCustomerVerification.new(
        customer: customer, verified: true, verified_by: 'cli_provision',
      ).call
      org.refresh!
      expect(org.subscription_federated?).to be(true)
      expect(org.subscription_status).to eq('active')
      expect(pending_exists?(@signup_email)).to be(false)
    end
  end

  describe 'after_verify_account wiring contract' do
    it 'registers the verify-account hook only when the feature is enabled' do
      # The real Auth::Config booted with verify_account disabled (test default),
      # so Rodauth never enabled the feature and the after_verify_account hook in
      # account.rb was never registered. internal_request only exposes a method
      # per enabled route, so the absence of :verify_account proves the gate.
      # This is exactly why the deferred claim must be re-driven from that hook
      # (replayed above) when verify_account IS enabled.
      expect(Onetime.auth_config.verify_account_enabled?).to be(false)
      expect(Auth::Config.respond_to?(:verify_account)).to be(false)
    end
  end
end
