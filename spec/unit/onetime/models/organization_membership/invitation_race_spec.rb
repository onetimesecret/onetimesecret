# spec/unit/onetime/models/organization_membership/invitation_race_spec.rb
#
# frozen_string_literal: true

# An invitation is accepted by one request while another one revokes it. Each
# request works with the copy it loaded. The invitation is then either
# accepted or revoked, and an organization never has an entry in its members
# without a membership, which no member list shows and no removal finds.
#
# Real datastore: the outcome depends on WATCH and on what is stored.
#
# Run: tests/lanes/run unit --only spec/unit/onetime/models/organization_membership/invitation_race_spec.rb
require 'spec_helper'

RSpec.describe 'An invitation accepted and revoked at the same time', :datastore do
  let(:suffix) { "#{Familia.now.to_i}_#{SecureRandom.hex(4)}" }
  let(:model) { Onetime::OrganizationMembership }
  let(:owner) { Onetime::Customer.create!(email: "race_owner_#{suffix}@onetimesecret.com") }
  let(:invitee) { Onetime::Customer.create!(email: "race_invitee_#{suffix}@onetimesecret.com") }
  let(:org) { Onetime::Organization.create!("Race #{suffix}", owner) }
  let!(:invitation) do
    model.create_invitation!(organization: org, email: invitee.email, role: 'admin', inviter: owner)
  end

  after do
    [org, invitee, owner].each { |record| record.destroy! rescue nil } # rubocop:disable Style/RescueModifier
  end

  # The copy a request has loaded.
  def copy = model.load(invitation.objid)

  def membership = model.find_by_org_customer(org.objid, invitee.objid)

  def expect_no_trace_of_a_join
    expect(org.member?(invitee)).to be(false)
    expect(invitee.participations.to_a.map(&:to_s)).not_to include(org.members.dbkey)
    expect(membership).to be_nil
  end

  def expect_invitation_gone
    expect(copy).to be_nil
    expect(org.pending_invitations.to_a).not_to include(invitation.objid)
    expect(model.token_lookup[invitation.token]).to be_nil
  end

  # Runs the block on another connection, right after an acceptance has read
  # the stored invitation as pending and before it commits. The thread starts
  # first, so that it does not inherit the pinned connection.
  def after_the_check(&change)
    moment = Queue.new
    # rubocop:disable-next ThreadSafety/NewThread -- another request
    other  = Thread.new { moment.pop(timeout: 15) && change.call }
    allow(model).to receive(:load).and_wrap_original do |original, objid, *rest|
      original.call(objid, *rest).tap do
        if objid == invitation.objid && Fiber[:ots_pinned_dbclient_stack] && moment.empty? && other.alive?
          moment << true
          other.join
        end
      end
    end
    other
  end

  describe 'when it is revoked first' do
    it 'refuses the acceptance and adds nobody' do
      accepting = copy
      expect(copy.revoke!).to be(true)

      expect { accepting.accept!(invitee, provisioning_source: 'invited') }
        .to raise_error(model::InvitationNotPending)
      expect_no_trace_of_a_join
      expect_invitation_gone
    end

    it 'refuses the acceptance when the revocation comes after the check' do
      accepting   = copy
      withdrawing = copy
      other       = after_the_check { withdrawing.revoke! }

      expect { accepting.accept!(invitee) }.to raise_error(model::InvitationNotPending)
      expect(other.value).to be(true)
      expect_no_trace_of_a_join
      expect_invitation_gone
    end

    it 'adds a customer who joins another way with the given role, not the invited one' do
      withdrawing = copy
      after_the_check { withdrawing.revoke! }

      joined = model.ensure_membership(org, invitee, role: 'member', provisioning_source: 'sso')

      expect(joined).to have_attributes(role: 'member', status: 'active', invited_by: nil)
      expect(org.member?(invitee)).to be(true)
      expect_invitation_gone
    end
  end

  it 'refuses the acceptance of an invitation declined in the meantime' do
    accepting = copy
    copy.decline!

    expect { accepting.accept!(invitee) }.to raise_error(model::InvitationNotPending)
    expect_no_trace_of_a_join
    expect(copy.status).to eq('declined')
  end

  describe 'when it is accepted first' do
    it 'tells the revocation that it came too late and keeps the member' do
      withdrawing = copy
      copy.accept!(invitee, provisioning_source: 'invited')

      expect(withdrawing.revoke!).to be(false)
      expect(org.member?(invitee)).to be(true)
      expect(membership).to have_attributes(role: 'admin', status: 'active', invited_by: owner.objid, token: nil)
      expect_invitation_gone
    end

    it 'answers a second acceptance by the same customer as done' do
      second = copy
      # The second request passed the member check before the first one wrote.
      allow(second).to receive(:organization).and_return(org)
      allow(org).to receive(:member?).and_return(false, false, true)
      copy.accept!(invitee)

      expect(second.accept!(invitee)).to be(true)
      expect(membership.role).to eq('admin')
    end
  end

  it 'uses up the link that a resend made after the copy was loaded' do
    accepting = copy
    resent    = copy
    resent.rotate_token!(resend: true)
    resent_at = copy.invited_at

    accepting.accept!(invitee)

    expect(model.token_lookup[resent.token]).to be_nil
    expect_invitation_gone
    expect(membership).to have_attributes(invited_at: resent_at, resend_count: 1)
  end

  it 'keeps the invitation and its link when the membership cannot be written' do
    accepting = copy
    allow(Onetime).to receive(:with_pinned_dbclient).and_raise(Redis::CannotConnectError)

    expect { accepting.accept!(invitee) }.to raise_error(Redis::CannotConnectError)
    expect_no_trace_of_a_join
    expect(model.find_by_token(invitation.token)&.objid).to eq(invitation.objid)
    expect(org.pending_invitations.to_a).to include(invitation.objid)
  end
end
