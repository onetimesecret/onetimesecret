# frozen_string_literal: true

require_relative File.join(Onetime::HOME, 'spec', 'spec_helper')
require 'organizations/logic'

RSpec.describe 'Invitation management by id' do
  let(:customer) { double('Customer', extid: 'ur-owner', objid: 'customer-owner', anonymous?: false, mailbox_verified?: false) }
  let(:organization) { double('Organization', objid: 'org-123') }
  let(:invitation) do
    double('Invitation', objid: 'inv-123', organization_objid: 'org-123',
      pending?: true, role: 'member', resend_count: 0)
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

  # The status is checked in raise_concerns and the new token is written in
  # process. An invitation that is revoked, accepted or declined between the
  # two stays that way, and nobody is mailed (review finding R5-06).
  describe 'a resend of an invitation that changes after the check', :datastore do
    let(:suffix) { SecureRandom.hex(6) }
    let(:owner) { Onetime::Customer.create!(email: "resend-owner-#{suffix}@onetimesecret.com") }
    let(:organization) { Onetime::Organization.create!("Resend #{suffix}", owner) }
    let(:customer) { owner }
    let(:invitation) do
      Onetime::OrganizationMembership.create_invitation!(
        organization: organization,
        email: "resend-recipient-#{suffix}@onetimesecret.com",
        inviter: owner,
      )
    end
    let(:logic) do
      OrganizationAPI::Logic::Invitations::ResendInvitation.new(
        strategy_result, { 'extid' => organization.extid, 'id' => invitation.objid }
      )
    end

    before do
      allow(logic).to receive(:verify_authenticated!)
      allow(logic).to receive(:require_capability_in!)
      allow(logic).to receive(:enforce_invitation_create_rate_limit!)
      allow(Onetime::Jobs::Publisher).to receive(:enqueue_email).and_return(true)
      logic.raise_concerns
    end

    after do
      Onetime::OrganizationMembership.load(invitation.objid)&.destroy_with_index_cleanup!
      if @joined
        organization.remove_members_instance(@joined)
        @joined.destroy!
      end
      organization.destroy!
      owner.destroy!
    end

    def stored
      Onetime::OrganizationMembership.load(invitation.objid)
    end

    def expect_refused
      expect { logic.process }.to raise_error(OT::FormError) { |ex|
        expect(ex.error_key).to eq('api.organizations.invitations.errors.resend_only_pending')
      }
      expect(Onetime::Jobs::Publisher).not_to have_received(:enqueue_email)
      expect(organization.list_pending_invitations).to be_empty
      expect(Onetime::OrganizationMembership.token_lookup.values).not_to include(invitation.objid)
    end

    it 'does not write back an invitation that was revoked' do
      stored.revoke!

      expect_refused
      expect(stored).to be_nil
    end

    it 'does not write back an invitation that was accepted' do
      @joined = Onetime::Customer.create!(email: invitation.invited_email)
      stored.accept!(@joined)

      expect_refused
      expect(stored).to be_nil
      expect(organization.member?(@joined)).to be(true)
    end

    it 'does not return a declined invitation to pending' do
      stored.decline!

      expect_refused
      expect(stored.status).to eq('declined')
    end

    it 'mails the new link of one that is still pending' do
      old_token = invitation.token

      logic.process

      expect(stored.token).not_to eq(old_token)
      expect(stored.resend_count).to eq(1)
      expect(stored.invited_at).to be > invitation.invited_at
      expect(Onetime::OrganizationMembership.find_by_token(old_token)).to be_nil
      expect(Onetime::OrganizationMembership.find_by_token(stored.token)&.objid).to eq(invitation.objid)
      expect(Onetime::Jobs::Publisher).to have_received(:enqueue_email).with(
        :organization_invitation, hash_including(invite_token: stored.token), fallback: :sync,
      )
    end
  end

  # As above: the invitation is accepted between the check and the revocation.
  describe 'a revocation of an invitation that is accepted after the check', :datastore do
    let(:suffix) { SecureRandom.hex(6) }
    let(:owner) { Onetime::Customer.create!(email: "revoke-owner-#{suffix}@onetimesecret.com") }
    let(:recipient) { Onetime::Customer.create!(email: "revoke-recipient-#{suffix}@onetimesecret.com") }
    let(:organization) { Onetime::Organization.create!("Revoke #{suffix}", owner) }
    let(:customer) { owner }
    let(:invitation) do
      Onetime::OrganizationMembership.create_invitation!(
        organization: organization, email: recipient.email, inviter: owner,
      )
    end
    let(:logic) do
      OrganizationAPI::Logic::Invitations::RevokeInvitation.new(
        strategy_result, { 'extid' => organization.extid, 'id' => invitation.objid }
      )
    end

    before do
      allow(logic).to receive(:verify_authenticated!)
      allow(logic).to receive(:require_capability_in!)
      logic.raise_concerns
    end

    after { [organization, recipient, owner].each(&:destroy!) }

    it 'revokes one that is still pending' do
      expect(logic.process).to include(revoked: true)
      expect(Onetime::OrganizationMembership.load(invitation.objid)).to be_nil
    end

    it 'does not report an accepted one as revoked' do
      Onetime::OrganizationMembership.load(invitation.objid).accept!(recipient)

      expect { logic.process }.to raise_error(OT::FormError) { |ex|
        expect(ex.error_key).to eq('api.organizations.invitations.errors.revoke_only_pending')
      }
      expect(organization.member?(recipient)).to be(true)
    end
  end
end
