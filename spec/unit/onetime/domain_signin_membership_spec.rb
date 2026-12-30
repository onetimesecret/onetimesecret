# spec/unit/onetime/domain_signin_membership_spec.rb
#
# frozen_string_literal: true

# Run: tests/lanes/run unit --only spec/unit/onetime/domain_signin_membership_spec.rb
require 'spec_helper'
require 'onetime/domain_signin_membership'

# The rule of ADR-055 on its own, with no datastore. The sign-in routes that
# apply it are covered in
# apps/web/auth/spec/integration/full/domain_membership_signin_spec.rb.
RSpec.describe Onetime::DomainSigninMembership do
  let(:organization) { instance_double(Onetime::Organization, objid: 'org-1') }
  let(:domain) do
    instance_double(
      Onetime::CustomDomain,
      objid: 'dom-1',
      identifier: 'dom-1',
      display_domain: 'secrets.example.com',
      primary_organization: organization
    )
  end
  let(:customer) do
    instance_double(
      Onetime::Customer,
      objid: 'cust-1',
      email: 'person@example.com',
      provisioning_origin: 'canonical_signup',
      signup_domain_id: nil,
      domain_signup_joined_at: nil
    )
  end
  let(:membership) { nil }
  let(:invitation) { nil }
  let(:in_member_set) { false }

  before do
    allow(Onetime::OrganizationMembership).to receive(:find_by_org_customer)
      .with('org-1', 'cust-1').and_return(membership)
    allow(Onetime::OrganizationMembership).to receive(:find_pending_by_email)
      .with(organization, 'person@example.com').and_return(invitation)
    allow(organization).to receive(:member?).with(customer).and_return(in_member_set)
  end

  def decide(strategy: :custom, on: domain, sso: nil, names_domain: false)
    described_class.decide_for(
      customer: customer,
      domain_strategy: strategy,
      domain: on,
      tenant_sso_domain_id: sso,
      identity_names_domain: names_domain,
    )
  end

  def membership_double(active: true, access: true)
    instance_double(Onetime::OrganizationMembership, active?: active, can_access_domain?: access)
  end

  describe '.decide_for' do
    it 'reads nothing on a host that is not a custom domain', :aggregate_failures do
      %i[canonical subdomain invalid].push(nil).each do |strategy|
        decision = decide(strategy: strategy)

        expect(decision.allowed?).to be(true)
        expect(decision.reason).to eq(:not_a_custom_domain)
      end
      expect(Onetime::OrganizationMembership).not_to have_received(:find_by_org_customer)
    end

    it 'accepts the classification as a string too' do
      expect(decide(strategy: 'custom').reason).to eq(:not_a_member)
    end

    it 'refuses when the custom domain has no record' do
      expect(decide(on: nil)).to have_attributes(allowed: false, reason: :domain_not_found)
    end

    it 'refuses when the domain has no organization' do
      allow(domain).to receive(:primary_organization).and_return(nil)

      expect(decide).to have_attributes(allowed: false, reason: :domain_without_organization)
    end

    it 'refuses an account that has no customer record' do
      decision = described_class.decide_for(customer: nil, domain_strategy: :custom, domain: domain)

      expect(decision).to have_attributes(allowed: false, reason: :no_customer)
    end

    it 'refuses an account that is not a member' do
      expect(decide).to have_attributes(allowed: false, reason: :not_a_member, organization: organization)
    end

    context 'with an active membership that can access the domain' do
      let(:membership) { membership_double }

      it('allows') { expect(decide).to have_attributes(allowed: true, reason: :member) }
    end

    context 'with an active membership that is limited to another domain' do
      let(:membership) { membership_double(access: false) }
      let(:in_member_set) { true }

      it 'refuses' do
        expect(decide).to have_attributes(allowed: false, reason: :membership_for_another_domain)
      end
    end

    context 'with a membership that is not active' do
      let(:membership) { membership_double(active: false) }

      it('refuses') { expect(decide).to have_attributes(allowed: false, reason: :not_a_member) }
    end

    context 'with a place in the member set and no membership record' do
      let(:in_member_set) { true }

      it('allows') { expect(decide).to have_attributes(allowed: true, reason: :member_without_record) }
    end

    context 'with an invitation' do
      let(:invitation) { instance_double(Onetime::OrganizationMembership, pending?: true, expired?: false) }

      it('allows a pending one') { expect(decide).to have_attributes(allowed: true, reason: :invited) }

      it 'refuses an expired one' do
        allow(invitation).to receive(:expired?).and_return(true)

        expect(decide.allowed?).to be(false)
      end
    end

    context "with a sign-in through the domain's own SSO provider" do
      it 'allows an account that was created on the domain and is not a member' do
        allow(customer).to receive_messages(provisioning_origin: 'sso_jit', signup_domain_id: 'dom-1')

        expect(decide(sso: 'dom-1')).to have_attributes(allowed: true, reason: :tenant_sso)
      end

      it 'refuses an account that was not created on the domain and is not a member', :aggregate_failures do
        [nil, '', 'dom-2'].each do |created_on|
          allow(customer).to receive(:signup_domain_id).and_return(created_on)

          expect(decide(sso: 'dom-1')).to have_attributes(allowed: false, reason: :linked_identity_of_non_member)
        end
      end

      it 'allows an identity that is stored with this domain' do
        expect(decide(sso: 'dom-1', names_domain: true)).to have_attributes(allowed: true, reason: :tenant_sso)
      end

      it "does not allow for another domain's provider" do
        expect(decide(sso: 'dom-2', names_domain: true).allowed?).to be(false)
      end

      context 'when the account has an open invitation' do
        let(:invitation) { instance_double(Onetime::OrganizationMembership, pending?: true, expired?: false) }

        it 'refuses, because the join would use the invitation without the person' do
          expect(decide(sso: 'dom-1')).to have_attributes(allowed: false, reason: :linked_identity_of_non_member)
        end

        context 'with a membership that is not active' do
          let(:membership) { membership_double(active: false) }

          it 'refuses too' do
            expect(decide(sso: 'dom-1').allowed?).to be(false)
          end
        end
      end

      context 'when the account has a membership that is limited to a sibling domain' do
        let(:membership) { membership_double(access: false) }
        let(:in_member_set) { true }

        it 'refuses, because the SSO join does nothing for a member' do
          expect(decide(sso: 'dom-1')).to have_attributes(allowed: false, reason: :membership_for_another_domain)
        end
      end

      context 'when the account has a membership that can access the domain' do
        let(:membership) { membership_double }
        let(:in_member_set) { true }

        it 'allows as a member' do
          expect(decide(sso: 'dom-1')).to have_attributes(allowed: true, reason: :member)
        end
      end
    end

    context 'with an account that signed up on the domain and an open invitation' do
      let(:invitation) { instance_double(Onetime::OrganizationMembership, pending?: true, expired?: false) }

      before do
        allow(customer).to receive_messages(provisioning_origin: 'domain_signup', signup_domain_id: 'dom-1')
        allow(Onetime::OrganizationMembership).to receive(:ensure_membership)
      end

      it 'does not join, so that the invitation can be accepted', :aggregate_failures do
        expect(decide).to have_attributes(allowed: true, reason: :invited)
        expect(Onetime::OrganizationMembership).not_to have_received(:ensure_membership)
      end
    end
  end

  describe '.join_signup_domain!' do
    let(:customer) do
      instance_double(
        Onetime::Customer,
        objid: 'cust-1',
        email: 'person@example.com',
        provisioning_origin: 'domain_signup',
        signup_domain_id: 'dom-1',
        domain_signup_joined_at: nil
      )
    end

    let(:signup_open) { true }

    before do
      allow(customer).to receive(:domain_signup_joined_at!)
      allow(Onetime::OrganizationMembership).to receive(:ensure_membership)
      allow(Onetime::CustomDomain::SignupConfig).to receive(:find_by_domain_id).with('dom-1').and_return(nil)
      allow(Onetime::CustomDomain::SignupConfig).to receive_messages(
        global_signup_enabled: true,
        resolve_signup_enabled_for_custom_domain: signup_open,
      )
    end

    def join
      described_class.join_signup_domain!(customer, domain: domain, organization: organization)
    end

    it 'adds the account as a member with access to the sign-up domain alone', :aggregate_failures do
      expect(join).to eq(:joined)
      expect(Onetime::OrganizationMembership).to have_received(:ensure_membership).with(
        organization,
        customer,
        role: 'member',
        domain_scope_id: 'dom-1',
        provisioning_source: 'domain_signup',
        use_invitation: false
      )
      expect(customer).to have_received(:domain_signup_joined_at!).with(kind_of(Integer))
    end

    it 'does nothing for an account that was joined before', :aggregate_failures do
      allow(customer).to receive(:domain_signup_joined_at).and_return('1798588800')

      expect(join).to eq(:already_done)
      expect(Onetime::OrganizationMembership).not_to have_received(:ensure_membership)
    end

    it 'does nothing on a domain other than the sign-up domain', :aggregate_failures do
      allow(customer).to receive(:signup_domain_id).and_return('dom-2')

      expect(join).to eq(:other_domain)
      expect(customer).not_to have_received(:domain_signup_joined_at!)
    end

    it 'does nothing for an account that did not sign up on a custom domain', :aggregate_failures do
      %w[canonical_signup sso_jit invite].push(nil).each do |origin|
        allow(customer).to receive(:provisioning_origin).and_return(origin)

        expect(join).to eq(:not_a_domain_signup)
      end
      expect(Onetime::OrganizationMembership).not_to have_received(:ensure_membership)
    end

    it 'records a member as done without a second membership', :aggregate_failures do
      allow(organization).to receive(:member?).with(customer).and_return(true)

      expect(join).to eq(:already_member)
      expect(Onetime::OrganizationMembership).not_to have_received(:ensure_membership)
      expect(customer).to have_received(:domain_signup_joined_at!)
    end

    context 'when the domain does not offer sign-up now' do
      let(:signup_open) { false }

      it 'does not join and does not record it as done', :aggregate_failures do
        expect(join).to eq(:signup_closed)
        expect(Onetime::OrganizationMembership).not_to have_received(:ensure_membership)
        expect(customer).not_to have_received(:domain_signup_joined_at!)
      end
    end

    it 'leaves the account for a later sign-in when the sign-up domain is gone', :aggregate_failures do
      allow(Onetime::CustomDomain).to receive(:find_by_identifier).with('dom-1').and_return(nil)

      expect(described_class.join_signup_domain!(customer)).to eq(:domain_gone)
      expect(customer).not_to have_received(:domain_signup_joined_at!)
    end
  end
end
