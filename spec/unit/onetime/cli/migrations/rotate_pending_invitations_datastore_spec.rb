# frozen_string_literal: true

require 'spec_helper'
require 'onetime/cli'

RSpec.describe Onetime::CLI::RotatePendingInvitationsCommand, :datastore do
  let(:suffix) { SecureRandom.hex(6) }
  let(:owner) { Onetime::Customer.create!(email: "invite-owner-#{suffix}@onetimesecret.com") }
  let(:organization) { Onetime::Organization.create!("Invitation #{suffix}", owner) }
  let(:invitation) do
    Onetime::OrganizationMembership.create_invitation!(
      organization: organization,
      email: "invite-recipient-#{suffix}@onetimesecret.com",
      inviter: owner,
    )
  end

  before do
    invitation
    allow(subject).to receive(:boot_application!)
    allow(Onetime::Organization).to receive(:instances).and_return([organization.objid])
    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email) do |_, details, **|
      @mailed_token = details[:invite_token]
      true
    end
  end

  after do
    allow(Onetime::Organization).to receive(:instances).and_call_original
    Onetime::OrganizationMembership.load(invitation.objid)&.destroy_with_index_cleanup!
    organization.destroy!
    owner.destroy!
  end

  it 'rejects the old Redis token and sends the new token in the replacement email' do
    old_token = invitation.token
    expect(Onetime::OrganizationMembership.find_by_token(old_token)&.objid).to eq(invitation.objid)

    expect { subject.call(run: true) }.to output(/Rotated and queued\/delivered: 1\. Failed: 0/).to_stdout

    new_token = @mailed_token
    expect(new_token).not_to eq(old_token)
    expect(Onetime::OrganizationMembership.find_by_token(old_token)).to be_nil
    expect(Onetime::OrganizationMembership.find_by_token(new_token)&.objid).to eq(invitation.objid)
    expect(Onetime::Jobs::Publisher).to have_received(:enqueue_email).with(
      :organization_invitation,
      hash_including(invite_token: new_token),
      fallback: :sync_raise,
    )
  end

  it 'leaves expired invitation tokens unchanged during preview and rotation' do
    invitation.invited_at = Familia.now.to_f - Onetime::OrganizationMembership::INVITATION_TTL_SECONDS - 60
    invitation.save
    old_token = invitation.token
    expect(invitation).to be_expired

    expect { subject.call }.to output(/Pending invitations: 0/).to_stdout
    expect { subject.call(run: true) }.to output(/Rotated and queued\/delivered: 0\. Failed: 0/).to_stdout

    expect(Onetime::OrganizationMembership.load(invitation.objid).token).to eq(old_token)
    expect(Onetime::OrganizationMembership.find_by_token(old_token)&.objid).to eq(invitation.objid)
    expect(Onetime::Jobs::Publisher).not_to have_received(:enqueue_email)
  end
end
