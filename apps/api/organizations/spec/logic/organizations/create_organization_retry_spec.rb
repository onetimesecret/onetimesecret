# frozen_string_literal: true

require_relative File.join(Onetime::HOME, 'spec', 'spec_helper')
require 'organizations/logic'

RSpec.describe OrganizationAPI::Logic::Organizations::CreateOrganization, :datastore do
  let(:owner) { Onetime::Customer.create!(email: "workspace_#{SecureRandom.hex(8)}@example.com") }
  let(:request_id) { SecureRandom.urlsafe_base64(16)[0, 21] }
  let(:params) { { 'display_name' => 'Workspace Alpha', 'creation_request_id' => request_id } }

  def create_workspace(fields = params, customer = owner)
    strategy = double('StrategyResult', session: {}, user: customer, authenticated?: true, metadata: {})
    logic    = described_class.new(strategy, fields)
    logic.raise_concerns
    logic.process.fetch(:record)
  end

  def remove_customer(customer)
    customer.organization_instances.to_a.each do |org|
      Onetime::OrganizationMembership.find_by_org_customer(org.objid, customer.objid)&.destroy!
      org.destroy!
    end
    customer.destroy!
  end

  after { remove_customer(owner) }

  it 'returns the saved workspace after a lost reply without using another slot', :aggregate_failures do
    original     = create_workspace
    retry_record = create_workspace
    expect(retry_record[:extid]).to eq(original[:extid])
    expect(retry_record).not_to have_key(:creation_request_id)
    expect(owner.organization_instances.to_a.map(&:extid)).to eq([original[:extid]])
  end

  it 'refreshes memberships read before the first request completed' do
    saved = create_workspace
    Onetime::MembershipSnapshot.open
    allow(Onetime::MembershipSnapshot.for(owner)).to receive(:organizations).and_return([])
    expect(create_workspace[:extid]).to eq(saved[:extid])
  ensure
    Onetime::MembershipSnapshot.close
  end

  it 'replays before checking a used contact address or a now-full quota', :aggregate_failures do
    fields   = params.merge('contact_email' => owner.email, 'description' => 'Team')
    original = create_workspace(fields)
    primary  = owner.organization_instances.to_a.first
    allow(Onetime::Application::OrganizationLoader).to receive(:owned_default_organization).and_return(primary)
    allow(primary).to receive(:entitlements).and_return(['manage_orgs'])
    allow(primary).to receive(:at_limit?).with('organizations', 1).and_return(true)
    expect(create_workspace(fields)[:extid]).to eq(original[:extid])
    expect { create_workspace(params.merge('creation_request_id' => 'x' * 21)) }
      .to raise_error(Onetime::FormError) { |e| expect(e.error_key).to end_with('organization_limit_reached') }
  end

  it 'allows a separate request to use the same name' do
    first = create_workspace
    expect(create_workspace(params.merge('creation_request_id' => 'b' * 21))[:extid]).not_to eq(first[:extid])
  end

  it 'keeps identical requests from different owners separate' do
    other = Onetime::Customer.create!(email: "other_#{SecureRandom.hex(8)}@example.com")
    first = create_workspace
    expect(create_workspace(params, other)[:extid]).not_to eq(first[:extid])
  ensure
    remove_customer(other) if other
  end

  it 'refuses a reused ID with changed fields without overwriting the workspace', :aggregate_failures do
    create_workspace
    expect { create_workspace(params.merge('display_name' => 'Other')) }.to raise_error(Onetime::FormError)
    expect(owner.organization_instances.to_a.map(&:display_name)).to eq(['Workspace Alpha'])
  end

  it 'rejects a malformed request ID before writing', :aggregate_failures do
    expect { create_workspace(params.merge('creation_request_id' => 'short')) }.to raise_error(Onetime::FormError)
    expect(owner.organization_instances.to_a).to be_empty
  end
end
