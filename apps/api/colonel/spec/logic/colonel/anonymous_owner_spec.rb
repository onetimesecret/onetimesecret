# frozen_string_literal: true

require_relative File.join(Onetime::HOME, 'spec', 'spec_helper')
require 'colonel/logic'

RSpec.describe 'Colonel membership owner grants' do
  let(:colonel) do
    instance_double(Onetime::Customer, objid: 'cust_colonel', extid: 'ur_colonel',
      role: 'colonel', account_verified?: true, mailbox_verified?: true, anonymous?: false)
  end
  let(:org) do
    instance_double(Onetime::Organization, objid: 'org_internal', extid: 'or_target',
      display_name: 'Target Org', exists?: true)
  end
  let(:customer) do
    instance_double(Onetime::Customer, objid: 'cust_target', extid: 'ur_target',
      email: 'target@example.com', anonymous?: true)
  end

  def strategy_result(token)
    double('StrategyResult', session: elevated_session('ur_colonel'), user: colonel,
      auth_method: 'sessionauth', metadata: { confirm_token: token })
  end

  before do
    allow(Onetime::Organization).to receive(:find_by_extid).and_return(org)
    allow(Onetime::Customer).to receive(:load_by_extid_or_email).and_return(customer)
    allow(Onetime::ColonelAuditEvent).to receive(:record)
  end

  it 'reports the customer on a refused owner addition' do
    allow(org).to receive(:member?).with(customer).and_return(false)
    logic = ColonelAPI::Logic::Colonel::AddMembership.new(
      strategy_result(org.display_name),
      { 'org_id' => org.extid, 'customer' => customer.extid, 'role' => 'owner' },
    )
    logic.raise_concerns

    expect { logic.process }.to raise_error(Onetime::FormError, /anonymous/) do |error|
      expect(error.field).to eq(:customer)
    end
  end

  it 'reports the member on a refused promotion' do
    membership = instance_double(Onetime::OrganizationMembership, active?: true, role: 'member')
    allow(Onetime::OrganizationMembership)
      .to receive(:find_by_org_customer).with(org.objid, customer.objid).and_return(membership)
    logic = ColonelAPI::Logic::Colonel::SetMembershipRole.new(
      strategy_result(customer.email),
      { 'org_id' => org.extid, 'member_id' => customer.extid, 'role' => 'owner' },
    )
    logic.raise_concerns

    expect { logic.process }.to raise_error(Onetime::FormError, /anonymous/) do |error|
      expect(error.field).to eq(:member_id)
    end
  end
end
