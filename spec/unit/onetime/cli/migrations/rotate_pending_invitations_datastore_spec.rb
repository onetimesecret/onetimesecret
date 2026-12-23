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

  # A run mails each replacement before it moves on, so minutes can pass
  # between the listing and an invitation's turn. Each example changes the
  # second invitation while the first replacement is being mailed.
  describe 'an invitation that changes after it was listed' do
    let(:second) do
      Onetime::OrganizationMembership.create_invitation!(
        organization: organization,
        email: "invite-second-#{suffix}@onetimesecret.com",
        inviter: owner,
      )
    end

    before { second }

    after do
      Onetime::OrganizationMembership.load(second.objid)&.destroy_with_index_cleanup!
      next unless @joined

      organization.remove_members_instance(@joined)
      @joined.destroy!
    end

    def while_the_first_is_mailed
      allow(Onetime::Jobs::Publisher).to receive(:enqueue_email) do |_, details, **|
        unless @other
          @other = [invitation, second].find { |inv| inv.invited_email != details[:invited_email] }
          yield Onetime::OrganizationMembership.load(@other.objid)
        end
        true
      end
    end

    it 'does not bring back or mail an invitation that was revoked' do
      while_the_first_is_mailed(&:revoke!)

      expect { subject.call(run: true) }
        .to output(/Rotated and queued\/delivered: 1\. Failed: 0\.\nNo longer pending, left alone: 1/).to_stdout

      expect(Onetime::OrganizationMembership.load(@other.objid)).to be_nil
      expect(organization.list_pending_invitations.size).to eq(1)
      expect(Onetime::Jobs::Publisher).to have_received(:enqueue_email).once
    end

    it 'does not return an accepted invitation to pending' do
      while_the_first_is_mailed do |other|
        @joined = Onetime::Customer.create!(email: other.invited_email)
        other.accept!(@joined)
      end

      expect { subject.call(run: true) }
        .to output(/Rotated and queued\/delivered: 1\. Failed: 0\.\nNo longer pending, left alone: 1/).to_stdout

      expect(Onetime::OrganizationMembership.load(@other.objid)).to be_nil
      expect(organization.member?(@joined)).to be(true)
      expect(organization.list_pending_invitations.size).to eq(1)
      expect(Onetime::Jobs::Publisher).to have_received(:enqueue_email).once
    end
  end

  # The command loads the invitation again when its turn comes. Each example
  # changes it after that load: the inviter is read between the load and the
  # write (review finding R5-06).
  describe 'an invitation that changes after it was loaded again' do
    after do
      next unless @joined

      organization.remove_members_instance(@joined)
      @joined.destroy!
    end

    def once_it_is_loaded_again
      objid = invitation.objid
      allow_any_instance_of(Onetime::OrganizationMembership).to receive(:inviter).and_wrap_original do |original, *args|
        unless @changed
          @changed = true
          yield Onetime::OrganizationMembership.load(objid)
        end
        original.call(*args)
      end
    end

    def expect_it_left_alone
      expect { subject.call(run: true) }
        .to output(/Rotated and queued\/delivered: 0\. Failed: 0\.\nNo longer pending, left alone: 1/).to_stdout
      expect(@changed).to be(true)
      expect(Onetime::Jobs::Publisher).not_to have_received(:enqueue_email)
      expect(organization.list_pending_invitations).to be_empty
      expect(Onetime::OrganizationMembership.token_lookup.values).not_to include(invitation.objid)
    end

    it 'does not write back an invitation that was revoked' do
      once_it_is_loaded_again(&:revoke!)

      expect_it_left_alone
      expect(Onetime::OrganizationMembership.load(invitation.objid)).to be_nil
    end

    it 'does not write back an invitation that was accepted' do
      once_it_is_loaded_again do |stored|
        @joined = Onetime::Customer.create!(email: stored.invited_email)
        stored.accept!(@joined)
      end

      expect_it_left_alone
      expect(Onetime::OrganizationMembership.load(invitation.objid)).to be_nil
      expect(organization.member?(@joined)).to be(true)
    end

    it 'does not return a declined invitation to pending' do
      once_it_is_loaded_again(&:decline!)

      expect_it_left_alone
      expect(Onetime::OrganizationMembership.load(invitation.objid).status).to eq('declined')
    end
  end

  describe '--only' do
    let(:second) do
      Onetime::OrganizationMembership.create_invitation!(
        organization: organization,
        email: "invite-second-#{suffix}@onetimesecret.com",
        inviter: owner,
      )
    end

    before { second }

    after { Onetime::OrganizationMembership.load(second.objid)&.destroy_with_index_cleanup! }

    it 'rotates the named invitation and leaves the others with their links' do
      kept_token       = invitation.token
      kept_invited_at  = Onetime::OrganizationMembership.load(invitation.objid).invited_at.to_f
      old_second_token = second.token

      expect { subject.call(run: true, only: [second.objid]) }
        .to output(/Pending invitations: 1\n.*Rotated and queued\/delivered: 1\. Failed: 0/m).to_stdout

      untouched = Onetime::OrganizationMembership.load(invitation.objid)
      expect(untouched.token).to eq(kept_token)
      expect(untouched.invited_at.to_f).to eq(kept_invited_at)
      expect(Onetime::OrganizationMembership.find_by_token(kept_token)&.objid).to eq(invitation.objid)
      expect(Onetime::OrganizationMembership.find_by_token(old_second_token)).to be_nil
      expect(Onetime::Jobs::Publisher).to have_received(:enqueue_email).once
    end
  end
end
