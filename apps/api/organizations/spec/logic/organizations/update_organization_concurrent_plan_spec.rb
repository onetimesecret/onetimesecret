# apps/api/organizations/spec/logic/organizations/update_organization_concurrent_plan_spec.rb
#
# frozen_string_literal: true

# UpdateOrganization on real records: the settings write must not carry the
# rest of the organization, as loaded, back to the datastore.
#
# Run: tests/lanes/run unit --only apps/api/organizations/spec/logic/organizations/update_organization_concurrent_plan_spec.rb

require_relative File.join(Onetime::HOME, 'spec', 'spec_helper')
require 'organizations/logic'

RSpec.describe OrganizationAPI::Logic::Organizations::UpdateOrganization, :datastore do
  let(:suffix) { "#{Familia.now.to_i}_#{SecureRandom.hex(4)}" }
  let(:owner) { Onetime::Customer.create!(email: "org_update_#{suffix}@onetimesecret.com") }
  let(:contact_email) { "contact_#{suffix}@onetimesecret.com" }
  let(:organization) { Onetime::Organization.create!("Update #{suffix}", owner, contact_email) }
  let(:new_email) { "billing_#{suffix}@onetimesecret.com" }

  let(:params) do
    {
      'extid' => organization.extid,
      'display_name' => 'Renamed',
      'description' => 'New description',
      'billing_email' => new_email,
    }
  end

  let(:strategy_result) do
    double('StrategyResult', session: {}, user: owner, authenticated?: true, metadata: {})
  end

  let(:logic) { described_class.new(strategy_result, params) }

  before do
    stub_const('Billing::WebhookSyncFlag', Class.new do
      def self.skip_stripe_sync?(_org_extid) = true
    end)

    organization.planid                  = 'identity_plus_v1'
    organization.subscription_status     = 'active'
    organization.stripe_subscription_id  = "sub_#{suffix}"
    organization.subscription_period_end = Familia.now.to_i + 86_400
    organization.complimentary           = 'true'
    organization.save
  end

  after do
    remove_organization(organization)
    owner.destroy! if owner.exists?
  end

  def remove_organization(org)
    membership = Onetime::OrganizationMembership.find_by_org_customer(org.objid, owner.objid)
    membership.destroy! if membership&.exists?
    Onetime::Organization.load(org.objid)&.destroy!
  end

  # What the subscription webhook writes, on its own copy of the record.
  def cancel_subscription!
    org                         = Onetime::Organization.load(organization.objid)
    org.planid                  = 'free_v1'
    org.subscription_status     = 'canceled'
    org.stripe_subscription_id  = nil
    org.subscription_period_end = nil
    org.complimentary           = nil
    org.save
  end

  def stored
    Onetime::Organization.load(organization.objid)
  end

  it 'keeps a cancellation that arrives between the load and the write' do
    logic.raise_concerns
    cancel_subscription!
    logic.process

    expect(stored.planid).to eq('free_v1')
    expect(stored.subscription_status).to eq('canceled')
    expect(stored.stripe_subscription_id.to_s).to be_empty
    expect(stored.subscription_period_end.to_s).to be_empty
    expect(stored.complimentary.to_s).to be_empty
    expect(Onetime::Organization.stripe_subscription_id_index.get("sub_#{suffix}")).to be_nil
  end

  it 'writes the submitted settings and stamps the update' do
    before_update = stored.updated.to_f

    logic.raise_concerns
    logic.process

    expect(stored.display_name).to eq('Renamed')
    expect(stored.description).to eq('New description')
    expect(stored.billing_email).to eq(new_email)
    expect(stored.contact_email).to eq(new_email)
    expect(stored.planid).to eq('identity_plus_v1')
    expect(stored.updated.to_f).to be > before_update
  end

  it 'moves the contact and billing address indexes to the new address' do
    logic.raise_concerns
    logic.process

    expect(Onetime::Organization.contact_email_index.get(new_email)).to eq(organization.objid)
    expect(Onetime::Organization.billing_email_index.get(new_email)).to eq(organization.objid)
    expect(Onetime::Organization.contact_email_index.get(contact_email)).to be_nil
  end

  it 'refuses an address that another organization has, and changes nothing' do
    other = Onetime::Organization.create!("Other #{suffix}", owner, new_email)

    logic.raise_concerns
    expect { logic.process }.to raise_error(Familia::RecordExistsError)

    expect(stored.contact_email).to eq(contact_email)
    expect(stored.display_name).not_to eq('Renamed')
  ensure
    remove_organization(other) if other
  end
end
