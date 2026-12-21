# frozen_string_literal: true

require_relative File.join(Onetime::HOME, 'spec', 'spec_helper')
require 'organizations/logic'

RSpec.describe 'Invitation management by id' do
  let(:customer) { double('Customer', extid: 'ur-owner', objid: 'customer-owner') }
  let(:organization) { double('Organization', objid: 'org-123') }
  let(:invitation) do
    double('Invitation', objid: 'inv-123', organization_objid: 'org-123',
      pending?: true, resend_count: 0)
  end
  let(:strategy_result) do
    double('StrategyResult', session: {}, user: customer,
      authenticated?: true, metadata: {})
  end

  [
    OrganizationAPI::Logic::Invitations::ResendInvitation,
    OrganizationAPI::Logic::Invitations::RevokeInvitation,
  ].each do |logic_class|
    it "loads the #{logic_class.name.split('::').last} invitation by id after authorization" do
      logic = logic_class.new(strategy_result, { 'extid' => 'on-org', 'id' => 'inv-123' })
      allow(logic).to receive(:verify_authenticated!)
      allow(logic).to receive(:load_organization).with('on-org').and_return(organization)
      allow(logic).to receive(:require_capability_in!).with(organization, 'manage_members')
      allow(logic).to receive(:membership_in).with(organization).and_return(nil)
      allow(logic).to receive(:enforce_invitation_create_rate_limit!) if logic.respond_to?(:enforce_invitation_create_rate_limit!, true)

      expect(Onetime::OrganizationMembership).to receive(:load).with('inv-123').and_return(invitation)
      expect(Onetime::OrganizationMembership).not_to receive(:find_by_token)

      expect { logic.raise_concerns }.not_to raise_error
    end
  end
end
