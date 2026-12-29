# spec/integration/full/pending_federation_spec.rb
#
# frozen_string_literal: true

# Integration tests for pending federation claims after account creation and mailbox verification.
#
# Tests the full flow:
# 1. Webhook fires → pending stored (no account exists in region)
# 2. User creates account → default org created, pending retained
# 3. Mailbox verification → pending record matched → subscription benefits applied
# 4. Pending record consumed (destroyed)
#
# These tests use real HTTP requests through Rack::Test.
# Database and application setup is handled by FullModeSuiteDatabase.
#
# Run: tests/lanes/run full-sqlite --only spec/integration/full/pending_federation_spec.rb

require 'spec_helper'
require 'onetime/utils/email_hash'
require 'auth/operations/set_customer_verification'
require_relative '../../../apps/web/billing/models/pending_federated_subscription'

RSpec.describe 'Pending Federation: Account Claim Flow', :full_auth_mode, type: :integration do
  include_context 'auth_rack_test'
  include_context 'region has plans', 'pro_monthly'

  let(:test_email) { "pending-claim-#{SecureRandom.hex(8)}@example.com" }
  let(:valid_password) { 'SecureP@ss123!' }

  # Enable federation for all tests
  around do |example|
    original_secret = ENV['FEDERATION_SECRET']
    ENV['FEDERATION_SECRET'] = 'test_federation_secret_32chars!'
    example.run
  ensure
    ENV['FEDERATION_SECRET'] = original_secret
  end

  # Helper: compute email hash (same algorithm as production)
  def compute_email_hash(email)
    Onetime::Utils::EmailHash.compute(email)
  end

  # Helper: create a pending subscription record
  def create_pending_subscription(email:, status: 'active', planid: 'pro_monthly')
    hash = compute_email_hash(email)
    pending = Billing::PendingFederatedSubscription.new(hash)
    pending.subscription_status = status
    pending.planid = planid
    pending.subscription_period_end = (Time.now + 30 * 24 * 60 * 60).to_i.to_s
    pending.region = 'US'
    pending.received_at = Time.now.to_i.to_s
    pending.save
    pending
  end

  # Helper: create account via HTTP
  def create_account(email:, password:)
    post_json '/auth/create-account', {
      login: email,
      'login-confirm': email,
      password: password,
      'password-confirm': password,
    }
    last_response
  end

  def signup_customer
    response = create_account(email: test_email, password: valid_password)
    expect(response.status).to be_between(200, 201)
    customer = OT::Customer.find_by_email(test_email)
    expect(customer).to be_a(OT::Customer)
    expect(customer.mailbox_verified?).to be(false)
    customer
  end

  def verify_mailbox(customer)
    result = Auth::Operations::SetCustomerVerification.new(
      customer: customer, verified: true, verified_by: 'cli_provision',
    ).call
    expect(result).to eq(:success)
  end

  # Helper: find pending by email
  def find_pending_by_email(email)
    hash = compute_email_hash(email)
    Billing::PendingFederatedSubscription.find_by_email_hash(hash)
  end

  %w[active trialing past_due].each do |status|
    it "preserves the pending #{status} subscription at signup and applies it after verification" do
      create_pending_subscription(email: test_email, status: status, planid: 'pro_monthly')
      customer = signup_customer
      org = customer.organization_instances.first

      expect(org).to be_a(OT::Organization)
      expect(org.subscription_federated?).to be(false)
      expect(find_pending_by_email(test_email)).not_to be_nil

      verify_mailbox(customer)
      org.refresh!
      expect(org.subscription_status).to eq(status)
      expect(org.planid).to eq('pro_monthly')
      expect(org.subscription_federated?).to be(true)
      expect(find_pending_by_email(test_email)).to be_nil
    end
  end

  it 'leaves a canceled subscription unapplied even after verification' do
    create_pending_subscription(email: test_email, status: 'canceled')
    customer = signup_customer
    verify_mailbox(customer)

    expect(customer.organization_instances.first.subscription_federated?).to be(false)
  end

  it 'creates a workspace without subscription benefits when no pending record exists' do
    customer = signup_customer
    verify_mailbox(customer)

    expect(customer.organization_instances.first.subscription_federated?).to be(false)
  end

  it 'leaves an expired snapshot untouched at signup' do
    pending = create_pending_subscription(email: test_email)
    pending.subscription_period_end = (Time.now - 24 * 60 * 60).to_i.to_s
    pending.save

    customer = signup_customer
    expect(customer.organization_instances.first.subscription_federated?).to be(false)
    expect(find_pending_by_email(test_email)).to be_expired
  end
end
