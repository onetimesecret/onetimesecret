# apps/web/billing/spec/controllers/custom_domain_session_scope_spec.rb
#
# frozen_string_literal: true

# On a custom domain a session reaches only the billing of the organization
# that owns the domain (Onetime::Session::OrganizationScope).
#
# Run: tests/lanes/run billing --only apps/web/billing/spec/controllers/custom_domain_session_scope_spec.rb
require_relative '../support/billing_spec_helper'
require 'billing/controllers/plans'

RSpec.describe Billing::Controllers::Plans, 'on a custom domain' do
  let(:controller) { described_class.allocate }
  let(:customer) { double('Customer', objid: 'cust_1', extid: 'ur_1', anonymous?: false) }
  let(:domain_org) { instance_double(Onetime::Organization, objid: 'org_domain', extid: 'on_domain', member?: true, owner?: true) }
  let(:other_org) { instance_double(Onetime::Organization, objid: 'org_other', extid: 'on_other', member?: true, owner?: true) }
  let(:domain) { instance_double(Onetime::CustomDomain, org_id: 'org_domain', identifier: 'dom_1') }
  let(:domains) { [domain] }
  let(:strategy_result) do
    double('StrategyResult',
      metadata: { organization_context: { session_scope: Onetime::Session::OrganizationScope.new(domains) } })
  end

  before do
    allow(controller).to receive_messages(
      strategy_result: strategy_result,
      cust: customer,
      billing_logger: double('billing_logger', info: nil, warn: nil, error: nil),
      org_has_blocking_active_subscription?: false,
    )
    allow(Onetime::Organization).to receive(:find_by_extid).with('on_domain').and_return(domain_org)
    allow(Onetime::Organization).to receive(:find_by_extid).with('on_other').and_return(other_org)
  end

  it 'loads the organization that owns the domain' do
    expect(controller.send(:load_organization, 'on_domain')).to be(domain_org)
  end

  it 'refuses another organization that the caller owns' do
    expect { controller.send(:load_organization, 'on_other') }.to raise_error(Onetime::Forbidden, 'Organization not found')
  end

  it 'starts a checkout only for the organization that owns the domain', :aggregate_failures do
    expect(controller.send(:checkout_guard_redirect, domain_org)).to be_nil
    expect(controller.send(:checkout_guard_redirect, other_org)).to eq('/account?billing_error=not_authorized')
    expect(controller.send(:checkout_guard_redirect, nil)).to eq('/account?billing_error=not_authorized')
  end

  it 'opens no portal for another organization and creates none', :aggregate_failures do
    res = double('Response', do_not_cache!: nil)
    allow(res).to receive(:redirect)
    allow(controller).to receive_messages(res: res, default_organization_for: other_org)
    expect(controller).not_to receive(:find_or_create_default_organization)

    controller.customer_portal_redirect

    expect(res).to have_received(:redirect).with('/account?billing_error=not_authorized')
  end

  context 'with no custom domain on the request' do
    let(:domains) { [] }

    it 'reaches every organization of the caller', :aggregate_failures do
      expect(controller.send(:load_organization, 'on_other')).to be(other_org)
      expect(controller.send(:checkout_guard_redirect, other_org)).to be_nil
      expect(controller.send(:checkout_guard_redirect, nil)).to be_nil
    end
  end
end
