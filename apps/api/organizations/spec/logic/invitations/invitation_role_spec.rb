# apps/api/organizations/spec/logic/invitations/invitation_role_spec.rb
#
# frozen_string_literal: true

require_relative File.join(Onetime::HOME, 'spec', 'spec_helper')
require 'organizations/logic'

# manage_members can be granted to one member. The grant lets that person
# invite members. An invitation with the admin role needs the role itself, the
# same rule that `assignable_roles` in the account permissions reports.
RSpec.describe 'The role of an invitation and the role of its sender', :datastore do
  let(:suffix) { SecureRandom.hex(6) }
  let(:owner) { create_customer('owner') }
  let(:actor) { create_customer('actor') }
  let(:organization) { Onetime::Organization.create!("Invite roles #{suffix}", owner) }
  let(:invited_email) { "invitee-#{suffix}@onetimesecret.com" }
  let(:refusal) { 'api.organizations.invitations.errors.admin_role_required' }

  before { allow(Onetime::Jobs::Publisher).to receive(:enqueue_email).and_return(true) }

  after do
    organization.list_pending_invitations.each(&:destroy_with_index_cleanup!)
    organization.destroy!
    [actor, owner].each(&:destroy!)
  end

  def create_customer(name, role: 'customer')
    customer             = Onetime::Customer.create!(email: "invite-role-#{name}-#{suffix}@onetimesecret.com")
    customer.role        = role
    customer.verified    = 'true'
    customer.verified_by = 'email'
    customer.save
    customer
  end

  def join(customer, role)
    membership = Onetime::OrganizationMembership.ensure_membership(organization, customer, role: role)
    membership.change_role!(role) if membership.role != role
    membership
  end

  def join_with_grant(customer)
    join(customer, 'member').tap { |membership| membership.grant_entitlement('manage_members') }
  end

  def logic(logic_class, customer, params)
    result = double('StrategyResult', session: {}, user: customer, authenticated?: true, metadata: {})
    logic_class.new(result, { 'extid' => organization.extid }.merge(params))
  end

  def invite(customer, role)
    logic(OrganizationAPI::Logic::Invitations::CreateInvitation, customer, 'email' => invited_email, 'role' => role)
      .tap(&:raise_concerns)
      .process
  end

  def resend(customer, invitation)
    logic(OrganizationAPI::Logic::Invitations::ResendInvitation, customer, 'id' => invitation.objid)
      .tap(&:raise_concerns)
      .process
  end

  def pending_invitation(role)
    Onetime::OrganizationMembership.create_invitation!(
      organization: organization, email: invited_email, role: role, inviter: owner,
    )
  end

  def stored_invitation
    Onetime::OrganizationMembership.find_pending_by_email(organization, invited_email)
  end

  def refuse_for_role
    raise_error(OT::FormError) do |error|
      expect(error.error_key).to eq(refusal)
      expect(error.error_type).to eq(:forbidden)
      expect(error.field).to eq('role')
    end
  end

  describe 'a member who was granted manage_members' do
    before { join_with_grant(actor) }

    it 'invites a member' do
      invite(actor, 'member')

      expect(stored_invitation.role).to eq('member')
    end

    it 'cannot invite an admin', :aggregate_failures do
      expect { invite(actor, 'admin') }.to refuse_for_role
      expect(stored_invitation).to be_nil
      expect(Onetime::Jobs::Publisher).not_to have_received(:enqueue_email)
    end

    it 'resends the invitation of a member' do
      invitation = pending_invitation('member')

      resend(actor, invitation)

      expect(stored_invitation.resend_count).to eq(1)
    end

    it 'cannot resend the invitation of an admin', :aggregate_failures do
      invitation = pending_invitation('admin')

      expect { resend(actor, invitation) }.to refuse_for_role
      expect(stored_invitation.token).to eq(invitation.token)
      expect(stored_invitation.resend_count).to eq(0)
      expect(Onetime::Jobs::Publisher).not_to have_received(:enqueue_email)
    end
  end

  it 'refuses an admin invitation from someone who was an admin and is now a member' do
    membership = join(actor, 'admin')
    membership.grant_entitlement('manage_members')
    membership.change_role!('member')

    expect { invite(actor, 'admin') }.to refuse_for_role
  end

  %w[admin owner].each do |role|
    it "lets an #{role} invite an admin and resend the invitation", :aggregate_failures do
      sender = role == 'owner' ? owner : actor.tap { |customer| join(customer, 'admin') }

      invite(sender, 'admin')
      expect(stored_invitation.role).to eq('admin')

      resend(sender, stored_invitation)
      expect(stored_invitation.resend_count).to eq(1)
    end
  end

  describe 'a site operator' do
    let(:actor) { create_customer('actor', role: 'colonel') }

    def operator_logic(params)
      logic(OrganizationAPI::Logic::Invitations::CreateInvitation, actor, params).tap do |instance|
        allow(instance).to receive(:has_system_role?).with('colonel').and_return(true)
        allow(instance).to receive(:require_elevation!)
      end
    end

    it 'invites an admin after step-up, without a membership', :aggregate_failures do
      request = operator_logic('email' => invited_email, 'role' => 'admin')
      request.raise_concerns
      request.process

      expect(request).to have_received(:require_elevation!)
      expect(stored_invitation.role).to eq('admin')
    end

    it 'is asked for step-up when their own membership is a member with the grant' do
      join_with_grant(actor)
      request = operator_logic('email' => invited_email, 'role' => 'admin')
      request.raise_concerns

      expect(request).to have_received(:require_elevation!)
    end
  end
end
