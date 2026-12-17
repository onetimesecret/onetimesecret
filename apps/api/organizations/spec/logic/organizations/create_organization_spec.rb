# apps/api/organizations/spec/logic/organizations/create_organization_spec.rb
#
# frozen_string_literal: true

require_relative File.join(Onetime::HOME, 'spec', 'spec_helper')
require 'organizations/logic'

RSpec.describe OrganizationAPI::Logic::Organizations::CreateOrganization do
  let(:customer) do
    instance_double(
      Onetime::Customer,
      objid: 'cust-123',
      custid: 'cust-123',
      extid: 'ext-cust-123',
      email: 'owner@example.com',
      anonymous?: false,
      default_org_id: '',
      organization_instances: organization_instances
    )
  end

  let(:organization_instances) { double('SortedSet', to_a: [], size: 0, first: nil) }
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
      'display_name' => 'Organization',
      'description' => 'A test organization',
      'contact_email' => 'contact@example.com'
    }
  end

  subject(:logic) { described_class.new(strategy_result, params) }

  # Source now uses the category-aware `logger` (Onetime::LoggerMethods) instead
  # of the OT.ld/OT.lw shims, and passes masked_name/extid as structured kwargs
  # rather than interpolating them into the message string.
  let(:org_logger_double) do
    instance_double(SemanticLogger::Logger, info: nil, debug: nil, warn: nil, error: nil)
  end

  before do
    allow(OT).to receive(:info)
    allow(OT).to receive(:ld)
    allow(OT).to receive(:li)
    # Stub at the get_logger level (not allow(logic).to receive(:logger)) so we
    # don't force eager instantiation of the memoized `subject(:logic)` in the
    # before hook, which would freeze display_name before per-example params edits.
    allow(Onetime).to receive(:get_logger).and_call_original
    allow(Onetime).to receive(:get_logger).with('Org').and_return(org_logger_double)
  end

  describe '#process_params' do
    it 'extracts display_name from params' do
      expect(logic.display_name).to eq('Organization')
    end

    it 'extracts description from params' do
      expect(logic.description).to eq('A test organization')
    end

    it 'extracts contact_email from params' do
      expect(logic.contact_email).to eq('contact@example.com')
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
          organization_instances: organization_instances
        )
      end

      it 'raises unauthorized error' do
        expect { logic.raise_concerns }.to raise_error(
          Onetime::FormError, /Authentication required/
        )
      end
    end

    context 'when display_name is empty' do
      let(:params) { { 'display_name' => '', 'description' => '', 'contact_email' => '' } }

      it 'raises form error for missing name' do
        expect { logic.raise_concerns }.to raise_error(Onetime::FormError) do |error|
          expect(error.error_key).to eq('api.organizations.errors.display_name_required')
        end
      end
    end

    context 'when display_name and description are at their limits' do
      let(:params) do
        {
          'display_name' => 'x' * described_class::MAX_DISPLAY_NAME,
          'description' => 'x' * described_class::MAX_DESCRIPTION,
          'contact_email' => '',
        }
      end

      it 'accepts both fields at their maximum lengths' do
        expect { logic.raise_concerns }.not_to raise_error
      end
    end

    context 'when display_name is too long' do
      let(:params) do
        {
          'display_name' => 'x' * (described_class::MAX_DISPLAY_NAME + 1),
          'description' => '',
          'contact_email' => '',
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
          'display_name' => 'Valid Name',
          'description' => 'x' * (described_class::MAX_DESCRIPTION + 1),
          'contact_email' => '',
        }
      end

      it 'raises form error for description too long' do
        expect { logic.raise_concerns }.to raise_error(Onetime::FormError) do |error|
          expect(error.error_key).to eq('api.organizations.errors.description_too_long')
        end
      end
    end

    # Shared limits (#3907): the admin create operation is the single source of
    # truth. If these fail, someone re-hardcoded a limit on one surface.
    context 'field limits' do
      it 'shares MAX_DISPLAY_NAME and MAX_DESCRIPTION with Operations::Org::Create' do
        expect(described_class::MAX_DISPLAY_NAME)
          .to eq(Onetime::Operations::Org::Create::MAX_DISPLAY_NAME)
        expect(described_class::MAX_DESCRIPTION)
          .to eq(Onetime::Operations::Org::Create::MAX_DESCRIPTION)
      end
    end

    context 'when contact_email already exists' do
      before do
        allow(Onetime::Organization).to receive(:contact_email_exists?)
          .with('taken@example.com').and_return(true)
      end

      let(:params) do
        { 'display_name' => 'Valid Name', 'description' => '', 'contact_email' => 'taken@example.com' }
      end

      it 'raises form error for duplicate email' do
        expect { logic.raise_concerns }.to raise_error(Onetime::FormError) do |error|
          expect(error.error_key).to eq('api.organizations.errors.contact_email_exists')
        end
      end
    end

    context 'with valid params' do
      before do
        allow(Onetime::Organization).to receive(:contact_email_exists?).and_return(false)
      end

      it 'does not raise any error' do
        expect { logic.raise_concerns }.not_to raise_error
      end
    end
  end

  describe '#check_organization_quota!' do
    let(:primary_org) do
      instance_double(
        Onetime::Organization,
        objid: 'org-primary',
        is_default: true,
        archived?: false,
        entitlements: entitlements
      )
    end

    let(:entitlements) { double('SortedSet', any?: has_entitlements) }
    let(:has_entitlements) { false }
    let(:organization_instances) { double('SortedSet', to_a: [primary_org], size: 1, first: primary_org) }

    before do
      allow(Onetime::Organization).to receive(:contact_email_exists?).and_return(false)
      allow(primary_org).to receive(:respond_to?).with(:at_limit?).and_return(true)
      allow(primary_org).to receive(:owner?).with(customer).and_return(true)
    end

    # The billing context is the customer's OWN billing organization and the
    # usage is the organizations they OWN. Shared lookup fixture: another
    # owner's default (with entitlements) listed first, the customer's
    # archived default second, their live owned default third.
    context 'with the shared lookup fixture', billing: true do
      include_context 'default workspace lookup fixture'

      let(:organization_instances) { double('SortedSet', to_a: lookup_fixture_orgs, size: 3, first: foreign_default) }
      let(:foreign_entitlements) { double('SortedSet', any?: true) }

      before do
        stub_workspace_ownership(customer)
        [foreign_default, owned_default].each do |org|
          allow(org).to receive(:respond_to?).with(:at_limit?).and_return(true)
        end
        allow(foreign_default).to receive(:entitlements).and_return(foreign_entitlements)
        allow(foreign_default).to receive(:at_limit?).and_return(true)
        allow(owned_default).to receive(:entitlements).and_return(entitlements)
      end

      context 'when the owned default is at its limit' do
        let(:has_entitlements) { true }

        it 'checks the owned default against the count of owned organizations only' do
          allow(owned_default).to receive(:at_limit?).with('organizations', 1).and_return(true)

          expect { logic.raise_concerns }.to raise_error(Onetime::FormError) do |error|
            expect(error.error_key).to eq('api.organizations.errors.organization_limit_reached')
          end
          expect(foreign_default).not_to have_received(:at_limit?)
        end
      end

      context 'when the owned default is under its limit' do
        let(:has_entitlements) { true }

        it 'allows creation although the joined organization is at its limit' do
          allow(owned_default).to receive(:at_limit?).with('organizations', 1).and_return(false)

          expect { logic.raise_concerns }.not_to raise_error
          expect(foreign_default).not_to have_received(:at_limit?)
        end
      end

      context 'when the customer owns no live organization' do
        let(:organization_instances) { double('SortedSet', to_a: [foreign_default, archived_default], size: 2, first: foreign_default) }

        it 'skips the quota check instead of drawing it from the joined organization' do
          expect { logic.raise_concerns }.not_to raise_error
          expect(foreign_default).not_to have_received(:at_limit?)
        end
      end
    end

    context 'when no primary organization exists (first org creation)' do
      let(:organization_instances) { double('SortedSet', to_a: [], size: 0, first: nil) }

      it 'skips quota check' do
        expect { logic.raise_concerns }.not_to raise_error
      end
    end

    context 'when billing is disabled (no entitlements)' do
      let(:has_entitlements) { false }

      it 'skips quota check (standalone mode)' do
        expect { logic.raise_concerns }.not_to raise_error
      end
    end

    context 'when billing is enabled and at limit', billing: true do
      let(:has_entitlements) { true }

      before do
        allow(primary_org).to receive(:at_limit?)
          .with('organizations', 1).and_return(true)
      end

      it 'raises upgrade_required error' do
        expect { logic.raise_concerns }.to raise_error(Onetime::FormError) do |error|
          expect(error.error_key).to eq('api.organizations.errors.organization_limit_reached')
        end
      end
    end

    # Validation ordering: input errors before quota errors (#2256)
    context 'when at limit with invalid display_name', billing: true do
      let(:has_entitlements) { true }
      let(:params) { { 'display_name' => '', 'description' => '', 'contact_email' => '' } }

      before do
        allow(primary_org).to receive(:at_limit?)
          .with('organizations', 1).and_return(true)
      end

      it 'returns validation error before quota error' do
        # User should see "name required" not "upgrade required"
        expect { logic.raise_concerns }.to raise_error(Onetime::FormError) do |error|
          expect(error.error_key).to eq('api.organizations.errors.display_name_required')
        end
      end
    end

    context 'when billing is enabled and under limit', billing: true do
      let(:has_entitlements) { true }

      before do
        allow(primary_org).to receive(:at_limit?)
          .with('organizations', 1).and_return(false)
      end

      it 'allows organization creation' do
        expect { logic.raise_concerns }.not_to raise_error
      end
    end
  end

  describe '#process' do
    let(:new_organization) do
      instance_double(
        Onetime::Organization,
        objid: 'org-new-123',
        extid: 'ext-org-new',
        display_name: 'Organization',
        description: '',
        contact_email: 'contact@example.com',
        is_default: false,
        created: Time.now.to_i,
        updated: Time.now.to_i,
        owner_id: 'cust-123',
        member_count: 1,
        save: true
      )
    end

    # Mock owner for serialize_organization's owner_extid lookup
    let(:owner_customer) do
      instance_double(Onetime::Customer, extid: 'urcust123')
    end

    before do
      allow(Onetime::Organization).to receive(:contact_email_exists?).and_return(false)
      allow(Onetime::Organization).to receive(:create!)
        .and_return(new_organization)
      allow(new_organization).to receive(:description=)
      allow(new_organization).to receive(:owner?).with(customer).and_return(true)
      allow(new_organization).to receive(:owner).and_return(owner_customer)
      allow(new_organization).to receive(:safe_dump).and_return({
        objid: 'org-new-123',
        extid: 'ext-org-new',
        display_name: 'Organization',
        description: '',
        contact_email: 'contact@example.com',
        is_default: false,
        created: Time.now.to_i,
        updated: Time.now.to_i,
        owner_id: 'cust-123',
        member_count: 1,
      })
    end

    it 'creates organization with display_name and customer' do
      expect(Onetime::Organization).to receive(:create!)
        .with('Organization', customer, 'contact@example.com')
        .and_return(new_organization)
      logic.process
    end

    it 'sets description if provided' do
      expect(new_organization).to receive(:description=).with('A test organization')
      expect(new_organization).to receive(:save)
      logic.process
    end

    it 'returns success data with serialized organization' do
      result = logic.process
      expect(result).to have_key(:user_id)
      expect(result).to have_key(:record)
      expect(result[:user_id]).to eq('ext-cust-123')
    end

    context 'when contact_email is empty' do
      let(:params) do
        { 'display_name' => 'Organization', 'description' => '', 'contact_email' => '' }
      end

      it 'passes nil for contact_email' do
        expect(Onetime::Organization).to receive(:create!)
          .with('Organization', customer, nil)
          .and_return(new_organization)
        logic.process
      end
    end

    # PII masking in debug logs (#2256)
    context 'with short display_name (1-3 chars)' do
      let(:params) do
        { 'display_name' => 'AB', 'description' => '', 'contact_email' => '' }
      end

      it 'masks short organization name in debug logs' do
        expect(org_logger_double).to receive(:debug)
          .with(/Creating organization/, hash_including(masked_name: '[2chars]'))
        logic.process
      end
    end

    context 'with normal display_name (>3 chars)' do
      it 'masks organization name showing only first 3 chars' do
        # Default params has display_name: 'Organization' which masks to 'Org...'
        expect(org_logger_double).to receive(:debug)
          .with(/Creating organization/, hash_including(masked_name: 'Org...'))
        logic.process
      end
    end
  end

  describe '#form_fields' do
    it 'returns hash with form field values' do
      fields = logic.form_fields
      expect(fields[:display_name]).to eq('Organization')
      expect(fields[:description]).to eq('A test organization')
      expect(fields[:contact_email]).to eq('contact@example.com')
    end
  end

  describe 'distributed locking behavior' do
    let(:new_organization) do
      instance_double(
        Onetime::Organization,
        objid: 'org-new-123',
        extid: 'ext-org-new',
        display_name: 'Organization',
        description: '',
        contact_email: 'contact@example.com',
        is_default: false,
        created: Time.now.to_i,
        updated: Time.now.to_i,
        owner_id: 'cust-123',
        member_count: 1,
        save: true
      )
    end

    # Mock owner for serialize_organization's owner_extid lookup
    let(:owner_customer) do
      instance_double(Onetime::Customer, extid: 'urcust123')
    end

    let(:lock) { instance_double(Familia::Lock) }
    let(:lock_token) { 'lock-token-abc123' }

    before do
      allow(Familia::Lock).to receive(:new).and_return(lock)
      allow(Onetime::Organization).to receive(:contact_email_exists?).and_return(false)
      allow(Onetime::Organization).to receive(:create!).and_return(new_organization)
      allow(new_organization).to receive(:description=)
      allow(new_organization).to receive(:owner?).with(customer).and_return(true)
      allow(new_organization).to receive(:owner).and_return(owner_customer)
      allow(new_organization).to receive(:safe_dump).and_return({
        objid: 'org-new-123',
        extid: 'ext-org-new',
        display_name: 'Organization',
        description: '',
        contact_email: 'contact@example.com',
        is_default: false,
        created: Time.now.to_i,
        updated: Time.now.to_i,
        owner_id: 'cust-123',
        member_count: 1,
      })
    end

    context 'when lock is successfully acquired' do
      before do
        allow(lock).to receive(:acquire).with(ttl: 30).and_return(lock_token)
        allow(lock).to receive(:release).with(lock_token).and_return(true)
      end

      it 'acquires and releases the lock' do
        expect(lock).to receive(:acquire).with(ttl: 30).and_return(lock_token)
        expect(lock).to receive(:release).with(lock_token)
        logic.process
      end

      it 'creates the organization inside the lock' do
        expect(Onetime::Organization).to receive(:create!)
        logic.process
      end
    end

    context 'when lock acquisition fails (concurrent request)' do
      before do
        allow(lock).to receive(:acquire).with(ttl: 30).and_return(false)
      end

      it 'raises conflict error without creating organization' do
        expect(Onetime::Organization).not_to receive(:create!)
        expect { logic.process }.to raise_error(Onetime::FormError) do |error|
          expect(error.error_key).to eq('api.organizations.errors.creation_in_progress')
        end
      end

      it 'does not attempt to release lock' do
        expect(lock).not_to receive(:release)
        expect { logic.process }.to raise_error(Onetime::FormError)
      end
    end

    context 'when organization creation fails' do
      before do
        allow(lock).to receive(:acquire).with(ttl: 30).and_return(lock_token)
        allow(lock).to receive(:release).with(lock_token).and_return(true)
        allow(Onetime::Organization).to receive(:create!)
          .and_raise(StandardError, 'Database error')
      end

      it 'still releases the lock' do
        expect(lock).to receive(:release).with(lock_token)
        expect { logic.process }.to raise_error(StandardError, 'Database error')
      end
    end

    context 'when lock release fails' do
      before do
        allow(lock).to receive(:acquire).with(ttl: 30).and_return(lock_token)
        allow(lock).to receive(:release).with(lock_token)
          .and_raise(Redis::ConnectionError, 'Connection lost')
      end

      it 'logs warning but does not raise' do
        expect(org_logger_double).to receive(:warn).with(/Lock release failed/, any_args)
        result = logic.process
        expect(result).to have_key(:record)
      end
    end
  end
end
