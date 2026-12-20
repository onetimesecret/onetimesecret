# spec/unit/onetime/application/authorization_policies_mailbox_spec.rb
# frozen_string_literal: true

require 'spec_helper'

# #4735 (RISK-2026-10-10-02): has_system_role? gates on MAILBOX proof, not on
# the generic verified? flag. An SSO JIT account is verified on the IdP's
# say-so (verified_by: 'sso'); separately granting it a system role must not
# make the role effective until an operator confirms the address.
RSpec.describe Onetime::Application::AuthorizationPolicies do
  let(:harness_class) do
    Class.new do
      include Onetime::Application::AuthorizationPolicies
      attr_reader :cust

      def initialize(cust)
        @cust = cust
      end
    end
  end

  def customer(role:, verified_by:, verified: true)
    cust = Onetime::Customer.new(email: "policy-#{SecureRandom.hex(4)}@example.com")
    cust.role        = role
    cust.verified    = verified
    cust.verified_by = verified_by
    cust
  end

  def policy_for(cust) = harness_class.new(cust)

  describe '#has_system_role?' do
    it 'grants the role to a colonel verified by email' do
      expect(policy_for(customer(role: 'colonel', verified_by: 'email')).has_system_role?(:colonel)).to be(true)
    end

    %w[cli_provision colonel_admin].each do |provenance|
      it "grants the role to a colonel verified by #{provenance}" do
        expect(policy_for(customer(role: 'colonel', verified_by: provenance)).has_system_role?(:colonel)).to be(true)
      end
    end

    %w[sso stripe_payment autoverify legacy invite_token].each do |provenance|
      it "refuses the role to a colonel verified by #{provenance} (no mailbox proof)" do
        cust = customer(role: 'colonel', verified_by: provenance)
        expect(cust.verified?).to be(true)
        expect(policy_for(cust).has_system_role?(:colonel)).to be(false)
      end
    end

    it 'refuses the role to a verified colonel with no provenance recorded' do
      expect(policy_for(customer(role: 'colonel', verified_by: nil)).has_system_role?(:colonel)).to be(false)
    end

    it 'refuses the role to an unverified colonel whatever the provenance says' do
      expect(policy_for(customer(role: 'colonel', verified_by: 'email', verified: false)).has_system_role?(:colonel)).to be(false)
    end

    it 'applies to admin and staff too' do
      sso_admin = customer(role: 'admin', verified_by: 'sso')
      expect(policy_for(sso_admin).has_system_role?(:admin)).to be(false)
      expect(policy_for(sso_admin).has_system_role?(:staff)).to be(false)

      email_admin = customer(role: 'admin', verified_by: 'email')
      expect(policy_for(email_admin).has_system_role?(:admin)).to be(true)
      expect(policy_for(email_admin).has_system_role?(:staff)).to be(true)
    end
  end

  # A colonel without mailbox proof is refused, but "Requires site admin"
  # reads as nonsense to the person who holds the role. The refusal names the
  # cause and the operator's fix instead (seen after the rc0 upgrade, where
  # older colonels carry verified_by: 'legacy').
  describe '#verify_one_of_roles! refusal message' do
    def refusal_for(cust, **opts)
      policy_for(cust).verify_one_of_roles!(**opts)
      nil
    rescue Onetime::Forbidden => ex
      ex.message
    end

    it 'explains the missing mailbox proof to a colonel verified as legacy' do
      message = refusal_for(customer(role: 'colonel', verified_by: 'legacy'), colonel: true)

      expect(message).to include('colonel role is not active')
      expect(message).to include('bin/ots customers verify EMAIL')
    end

    it 'explains the missing mailbox proof to an admin on an admin gate' do
      message = refusal_for(customer(role: 'admin', verified_by: 'sso'), admin: true)

      expect(message).to include('admin role is not active')
    end

    it 'does not put the account email in the message' do
      cust    = customer(role: 'colonel', verified_by: 'legacy')
      message = refusal_for(cust, colonel: true)

      expect(message).not_to include(cust.email)
    end

    it 'keeps the generic message for a customer who does not hold the role' do
      expect(refusal_for(customer(role: 'customer', verified_by: 'legacy'), colonel: true)).to eq('Requires site admin')
    end

    it 'keeps the generic message for an admin on a colonel-only gate' do
      expect(refusal_for(customer(role: 'admin', verified_by: 'legacy'), colonel: true)).to eq('Requires site admin')
    end

    it "keeps a caller's own error message" do
      message = refusal_for(customer(role: 'colonel', verified_by: 'legacy'), colonel: true, error_message: 'Custom refusal')

      expect(message).to eq('Custom refusal')
    end

    it 'does not raise for a colonel with mailbox proof' do
      expect(refusal_for(customer(role: 'colonel', verified_by: 'email'), colonel: true)).to be_nil
    end
  end
end
