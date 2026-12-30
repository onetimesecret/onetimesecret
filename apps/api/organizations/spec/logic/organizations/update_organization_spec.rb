# apps/api/organizations/spec/logic/organizations/update_organization_spec.rb
#
# frozen_string_literal: true

# Tests for UpdateOrganization logic, focusing on billing email sync.
#
# Run: pnpm run test:rspec apps/api/organizations/spec/logic/organizations/update_organization_spec.rb

require_relative File.join(Onetime::HOME, 'spec', 'spec_helper')
require 'organizations/logic'

RSpec.describe OrganizationAPI::Logic::Organizations::UpdateOrganization do
  let(:customer) do
    instance_double(
      Onetime::Customer,
      objid: 'cust-123',
      custid: 'cust-123',
      extid: 'ext-cust-123',
      email: 'owner@example.com',
      anonymous?: false,
      account_verified?: true, mailbox_verified?: true,
      role: 'customer',
      default_org_id: '',
      organization_instances: [organization]
    )
  end

  let(:organization) do
    instance_double(
      Onetime::Organization,
      objid: 'org-123',
      extid: 'ext-org-123',
      display_name: 'Test Org',
      description: 'Test description',
      billing_email: 'billing@example.com',
      contact_email: 'billing@example.com',
      stripe_customer_id: nil,
      is_default: true,
      archived?: false,
      created: Time.now.to_i,
      updated: Time.now.to_i,
      member_count: 1,
      persist_fields!: true
    )
  end

  let(:owner_customer) do
    instance_double(Onetime::Customer, extid: 'ext-cust-123')
  end

  let(:session) { { 'csrf' => 'test-csrf-token' } }

  let(:strategy_result) do
    double('StrategyResult',
      session: session,
      user: customer,
      authenticated?: true,
      metadata: {}
    )
  end

  let(:params) do
    {
      'extid' => 'ext-org-123',
      'display_name' => 'Updated Org',
      'description' => 'Updated description',
      'billing_email' => 'new-billing@example.com'
    }
  end

  # membership with management capabilities
  let(:membership) do
    instance_double(
      Onetime::OrganizationMembership,
      active?: true,
      domain_scoped?: false,
      has_capability?: true  # Owner has management capabilities
    )
  end

  subject(:logic) { described_class.new(strategy_result, params) }

  before do
    allow(OT).to receive(:info)
    allow(OT).to receive(:ld)
    allow(OT).to receive(:li)
    allow(OT).to receive(:lw)
    allow(OT).to receive(:le)

    # Stub WebhookSyncFlag to not skip Stripe sync (default behavior for OTS-initiated changes)
    stub_const('Billing::WebhookSyncFlag', Class.new do
      def self.skip_stripe_sync?(_org_extid)
        false
      end
    end)

    allow(Onetime::Organization).to receive(:find_by_extid)
      .with('ext-org-123')
      .and_return(organization)
    allow(organization).to receive(:owner?).with(customer).and_return(true)
    allow(organization).to receive(:owner).and_return(owner_customer)
    allow(organization).to receive(:display_name=)
    allow(organization).to receive(:description=)
    allow(organization).to receive(:billing_email=)
    allow(organization).to receive(:contact_email=)
    allow(organization).to receive(:safe_dump).and_return({
      objid: 'org-123',
      extid: 'ext-org-123',
      display_name: 'Updated Org',
      description: 'Updated description',
      billing_email: 'new-billing@example.com',
      contact_email: 'new-billing@example.com',
      is_default: true,
      created: Time.now.to_i,
      updated: Time.now.to_i,
      member_count: 1
    })

    # stub membership lookup for entitlement checks
    allow(Onetime::OrganizationMembership).to receive(:find_by_org_customer)
      .with('org-123', 'cust-123')
      .and_return(membership)
  end

  # Helper to run full logic flow (raise_concerns sets @organization, then process uses it)
  def run_logic
    logic.raise_concerns
    logic.process
  end

  describe '#process_params' do
    it 'extracts extid from params' do
      expect(logic.extid).to eq('ext-org-123')
    end

    it 'extracts display_name from params' do
      expect(logic.display_name).to eq('Updated Org')
    end

    it 'extracts description from params' do
      expect(logic.description).to eq('Updated description')
    end

    it 'extracts billing_email from params' do
      expect(logic.billing_email).to eq('new-billing@example.com')
    end

    context 'backwards compatibility with contact_email' do
      let(:params) do
        {
          'extid' => 'ext-org-123',
          'display_name' => 'Updated Org',
          'description' => '',
          'contact_email' => 'legacy-contact@example.com'
        }
      end

      it 'uses contact_email when billing_email not provided' do
        expect(logic.billing_email).to eq('legacy-contact@example.com')
      end
    end

    context 'when billing_email takes precedence' do
      let(:params) do
        {
          'extid' => 'ext-org-123',
          'display_name' => 'Updated Org',
          'description' => '',
          'billing_email' => 'billing@example.com',
          'contact_email' => 'contact@example.com'
        }
      end

      it 'prefers billing_email over contact_email' do
        expect(logic.billing_email).to eq('billing@example.com')
      end
    end

    it 'strips whitespace from display_name' do
      params['display_name'] = '  Spaced Name  '
      expect(logic.display_name).to eq('Spaced Name')
    end
  end

  describe '#raise_concerns' do
    context 'when customer is anonymous' do
      let(:customer) do
        instance_double(
          Onetime::Customer,
          objid: 'anon-123',
          anonymous?: true,
          role: 'anonymous'
        )
      end

      it 'raises unauthorized error' do
        expect { logic.raise_concerns }.to raise_error(
          Onetime::FormError, /Authentication required/
        )
      end
    end

    context 'when extid is empty' do
      let(:params) do
        {
          'extid' => '',
          'display_name' => 'Updated Org',
          'description' => '',
          'billing_email' => ''
        }
      end

      it 'raises form error for missing extid' do
        expect { logic.raise_concerns }.to raise_error(Onetime::FormError) do |error|
          expect(error.error_key).to eq('api.organizations.errors.extid_required')
        end
      end
    end

    context 'when organization not found' do
      before do
        allow(Onetime::Organization).to receive(:find_by_extid)
          .with('ext-org-123')
          .and_return(nil)
      end

      it 'raises not found error' do
        expect { logic.raise_concerns }.to raise_error(Onetime::RecordNotFound) do |error|
          expect(error.error_key).to eq('api.organizations.errors.organization_not_found')
        end
      end
    end

    it 'denies a domain-scoped actor before changing organization details' do
      allow(membership).to receive(:domain_scoped?).and_return(true)
      expect { logic.raise_concerns }.to raise_error(Onetime::Forbidden) do |error|
        expect(error.error_key).to eq('api.organizations.errors.domain_scoped_forbidden')
      end
      expect(organization).not_to have_received(:billing_email=)
    end

    context 'when user lacks manage_org capability' do
      let(:membership) do
        instance_double(
          Onetime::OrganizationMembership,
          active?: true,
          has_capability?: false  # Member without manage_org capability
        )
      end

      it 'raises capability required error' do
        expect { logic.raise_concerns }.to raise_error(Onetime::CapabilityRequired) do |error|
          expect(error.capability).to eq('manage_org')
        end
      end
    end

    context 'when user is not a member of the organization' do
      before do
        allow(Onetime::OrganizationMembership).to receive(:find_by_org_customer)
          .with('org-123', 'cust-123')
          .and_return(nil)
      end

      it 'raises membership required error' do
        expect { logic.raise_concerns }.to raise_error(Onetime::Forbidden) do |error|
          expect(error.error_key).to eq('api.organizations.errors.organization_member_required')
        end
      end
    end

    context 'when display_name and description are at their limits' do
      let(:params) do
        {
          'extid' => 'ext-org-123',
          'display_name' => 'x' * Onetime::Operations::Org::Create::MAX_DISPLAY_NAME,
          'description' => 'x' * Onetime::Operations::Org::Create::MAX_DESCRIPTION,
          'billing_email' => '',
        }
      end

      it 'accepts both fields at their maximum lengths' do
        expect { logic.raise_concerns }.not_to raise_error
      end
    end

    context 'when display_name is too long' do
      let(:params) do
        {
          'extid' => 'ext-org-123',
          'display_name' => 'x' * (Onetime::Operations::Org::Create::MAX_DISPLAY_NAME + 1),
          'description' => '',
          'billing_email' => ''
        }
      end

      it 'raises form error for name too long' do
        expect { logic.raise_concerns }.to raise_error(Onetime::FormError) do |error|
          expect(error.error_key).to eq('api.organizations.errors.display_name_too_long')
        end
      end
    end

    context 'when description is too long' do
      let(:params) do
        {
          'extid' => 'ext-org-123',
          'display_name' => 'Valid Name',
          'description' => 'x' * (Onetime::Operations::Org::Create::MAX_DESCRIPTION + 1),
          'billing_email' => ''
        }
      end

      it 'raises form error for description too long' do
        expect { logic.raise_concerns }.to raise_error(Onetime::FormError) do |error|
          expect(error.error_key).to eq('api.organizations.errors.description_too_long')
        end
      end
    end

    context 'with valid params' do
      it 'does not raise any error' do
        expect { logic.raise_concerns }.not_to raise_error
      end

      it 'loads the organization' do
        logic.raise_concerns
        expect(logic.organization).to eq(organization)
      end
    end
  end

  describe '#form_fields' do
    it 'returns hash with form field values' do
      fields = logic.form_fields
      expect(fields[:extid]).to eq('ext-org-123')
      expect(fields[:display_name]).to eq('Updated Org')
      expect(fields[:description]).to eq('Updated description')
      expect(fields[:billing_email]).to eq('new-billing@example.com')
    end
  end

  describe '#process' do
    context 'when organization has no Stripe customer' do
      before do
        allow(organization).to receive(:stripe_customer_id).and_return(nil)
      end

      it 'updates billing_email locally' do
        expect(organization).to receive(:billing_email=).with('new-billing@example.com')
        expect(organization).to receive(:contact_email=).with('new-billing@example.com')
        expect(organization).to receive(:persist_fields!)
          .with(:display_name, :description, :billing_email, :contact_email)
        run_logic
      end

      it 'does not attempt Stripe sync' do
        expect(Stripe::Customer).not_to receive(:update)
        run_logic
      end

      it 'returns success data' do
        result = run_logic
        expect(result).to have_key(:user_id)
        expect(result).to have_key(:record)
      end

      # The org is the user's own default workspace (owned, is_default).
      it "marks the record as the current user's default" do
        expect(run_logic[:record][:is_current_user_default]).to be(true)
      end
    end

    context 'when organization has Stripe customer' do
      let(:stripe_customer_id) { 'cus_test123' }

      before do
        allow(organization).to receive(:stripe_customer_id).and_return(stripe_customer_id)
        allow(organization).to receive(:billing_email).and_return('old-billing@example.com')
      end

      it 'syncs billing_email to Stripe' do
        expect(Stripe::Customer).to receive(:update)
          .with(stripe_customer_id, { email: 'new-billing@example.com' })
        run_logic
      end

      it 'logs the sync operation' do
        allow(Stripe::Customer).to receive(:update)
        expect(OT).to receive(:info).with(/Syncing billing email to Stripe/, anything)
        run_logic
      end
    end

    context 'when Stripe sync fails' do
      let(:stripe_customer_id) { 'cus_test123' }

      before do
        allow(organization).to receive(:stripe_customer_id).and_return(stripe_customer_id)
        allow(organization).to receive(:billing_email).and_return('old-billing@example.com')
      end

      it 'logs error but local update succeeds' do
        allow(Stripe::Customer).to receive(:update)
          .and_raise(Stripe::StripeError.new('API error'))

        expect(OT).to receive(:le).with(/Failed to sync billing email/, anything)

        # Should not raise - local update still succeeds
        result = run_logic
        expect(result).to have_key(:record)
      end

      it 'handles Stripe customer not found gracefully' do
        allow(Stripe::Customer).to receive(:update)
          .and_raise(Stripe::InvalidRequestError.new('No such customer', nil))

        expect(OT).to receive(:lw).with(/Stripe customer not found/, anything)

        # Should not raise
        result = run_logic
        expect(result).to have_key(:record)
      end
    end

    context 'when billing_email unchanged' do
      let(:params) do
        {
          'extid' => 'ext-org-123',
          'display_name' => 'Updated Org',
          'description' => 'Updated description',
          'billing_email' => 'billing@example.com' # Same as current
        }
      end

      before do
        allow(organization).to receive(:stripe_customer_id).and_return('cus_test123')
        allow(organization).to receive(:billing_email).and_return('billing@example.com')
      end

      it 'skips Stripe sync when email unchanged' do
        expect(Stripe::Customer).not_to receive(:update)
        run_logic
      end
    end

    context 'when billing_email is empty' do
      let(:params) do
        {
          'extid' => 'ext-org-123',
          'display_name' => 'Updated Org',
          'description' => '',
          'billing_email' => ''
        }
      end

      before do
        allow(organization).to receive(:stripe_customer_id).and_return('cus_test123')
      end

      it 'does not update billing_email' do
        expect(organization).not_to receive(:billing_email=)
        expect(organization).to receive(:persist_fields!).with(:display_name)
        expect(Stripe::Customer).not_to receive(:update)
        run_logic
      end
    end
  end
end
