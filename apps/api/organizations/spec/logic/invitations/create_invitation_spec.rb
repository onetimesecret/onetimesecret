# apps/api/organizations/spec/logic/invitations/create_invitation_spec.rb
#
# frozen_string_literal: true

require_relative File.join(Onetime::HOME, 'spec', 'spec_helper')
require 'organizations/logic'

RSpec.describe OrganizationAPI::Logic::Invitations::CreateInvitation do
  let(:customer) do
    instance_double(
      Onetime::Customer,
      objid: 'cust-owner-123',
      custid: 'cust-owner-123',
      extid: 'ext-cust-owner',
      email: 'owner@example.com',
      anonymous?: false,
      account_verified?: true, mailbox_verified?: true,
      role: 'customer'
    )
  end

  let(:organization) do
    instance_double(
      Onetime::Organization,
      objid: 'org-123',
      extid: 'ext-org-123',
      display_name: 'Test Organization'
    )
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
      'email' => 'invitee@example.com',
      'role' => 'member'
    }
  end

  subject(:logic) { described_class.new(strategy_result, params) }

  before do
    # Ensure I18n is usable for code paths calling I18n.t — without this,
    # enforce_available_locales! raises InvalidLocale before default: falls back.
    I18n.available_locales = [:en] unless I18n.available_locales.include?(:en)
    I18n.default_locale = :en

    allow(OT).to receive(:info)
    allow(OT).to receive(:ld)
    allow(OT).to receive(:li)
    allow(OT::Utils).to receive(:obscure_email).and_return('inv***@example.com')
  end

  describe '#process_params' do
    it 'extracts email from params and downcases it' do
      params['email'] = 'UPPER@EXAMPLE.COM'
      new_logic = described_class.new(strategy_result, params)
      expect(new_logic.email).to eq('upper@example.com')
    end

    it 'extracts role from params' do
      expect(logic.role).to eq('member')
    end

    it 'defaults role to member when empty' do
      params['role'] = ''
      new_logic = described_class.new(strategy_result, params)
      expect(new_logic.role).to eq('member')
    end

    it 'strips whitespace from email' do
      params['email'] = '  spaced@example.com  '
      new_logic = described_class.new(strategy_result, params)
      expect(new_logic.email).to eq('spaced@example.com')
    end
  end

  describe '#raise_concerns' do
    # Default membership mock for require_capability_in! check
    let(:owner_membership) do
      instance_double(
        Onetime::OrganizationMembership,
        active?: true,
        admin?: true,
        domain_scoped?: false
      )
    end

    before do
      allow(Onetime::Organization).to receive(:find_by_extid)
        .with('ext-org-123').and_return(organization)
      allow(organization).to receive(:owner?).with(customer).and_return(true)
      allow(Onetime::Customer).to receive(:find_by_email).and_return(nil)
      allow(Onetime::OrganizationMembership).to receive(:find_pending_by_email).and_return(nil)
      # Mock membership lookup for require_capability_in!
      allow(Onetime::OrganizationMembership).to receive(:find_by_org_customer)
        .with('org-123', 'cust-owner-123').and_return(owner_membership)
      allow(owner_membership).to receive(:has_capability?).with('manage_members').and_return(true)
    end

    context 'when customer is anonymous' do
      let(:customer) do
        instance_double(
          Onetime::Customer,
          objid: 'anon-123',
          anonymous?: true
        )
      end

      it 'raises unauthorized error' do
        expect { logic.raise_concerns }.to raise_error(
          Onetime::FormError, /Authentication required/
        )
      end
    end

    context 'when organization not found' do
      before do
        allow(Onetime::Organization).to receive(:find_by_extid).and_return(nil)
      end

      it 'raises not found error' do
        expect { logic.raise_concerns }.to raise_error(Onetime::RecordNotFound) do |error|
          expect(error.error_key).to eq('api.organizations.errors.organization_not_found')
        end
      end
    end

    context 'when user is not a member' do
      before do
        allow(organization).to receive(:owner?).with(customer).and_return(false)
        # No membership found - user is not a member of the organization
        allow(Onetime::OrganizationMembership).to receive(:find_by_org_customer)
          .with('org-123', 'cust-owner-123').and_return(nil)
      end

      it 'raises authorization error' do
        expect { logic.raise_concerns }.to raise_error(Onetime::Forbidden) do |error|
          expect(error.error_key).to eq('api.organizations.errors.organization_member_required')
        end
      end
    end

    context 'when user lacks manage_members capability' do
      let(:member_without_capability) do
        instance_double(Onetime::OrganizationMembership, active?: true, domain_scoped?: false)
      end

      before do
        allow(organization).to receive(:owner?).with(customer).and_return(false)
        allow(Onetime::OrganizationMembership).to receive(:find_by_org_customer)
          .with('org-123', 'cust-owner-123').and_return(member_without_capability)
        allow(member_without_capability).to receive(:has_capability?).with('manage_members').and_return(false)
      end

      it 'raises capability required error' do
        expect { logic.raise_concerns }.to raise_error(Onetime::CapabilityRequired)
      end
    end

    context 'when the plan omits manage_members for an active admin' do
      let(:admin_membership) do
        Onetime::OrganizationMembership.new(
          organization_objid: organization.objid,
          customer_objid: customer.objid,
          role: 'admin',
        )
      end

      before do
        allow(organization).to receive_messages(entitlements: ['api_access'], planid: 'free')
        admin_membership.save
        admin_membership.materialize_for_role!(organization)
        allow(Onetime::OrganizationMembership).to receive(:find_by_org_customer)
          .with(organization.objid, customer.objid).and_return(admin_membership)
      end

      after { admin_membership.destroy_with_index_cleanup! }

      it 'allows the admin to invite despite the missing plan entitlement', :aggregate_failures do
        expect(admin_membership.has_capability?('manage_members')).to be(true)
        expect(admin_membership.can?('manage_members')).to be(false)
        expect { logic.raise_concerns }.not_to raise_error
      end

      it 'denies the admin an invitation after their capability is revoked' do
        admin_membership.revoke_entitlement('manage_members')

        expect { logic.raise_concerns }.to raise_error(Onetime::CapabilityRequired)
      end
    end

    context 'when email is empty' do
      let(:params) { { 'extid' => 'ext-org-123', 'email' => '', 'role' => 'member' } }

      it 'raises form error for missing email' do
        expect { logic.raise_concerns }.to raise_error(Onetime::FormError) do |error|
          expect(error.error_key).to eq('api.organizations.invitations.errors.email_required')
        end
      end
    end

    context 'when email format is invalid' do
      let(:params) { { 'extid' => 'ext-org-123', 'email' => 'not-an-email', 'role' => 'member' } }

      it 'raises form error for invalid email' do
        expect { logic.raise_concerns }.to raise_error(Onetime::FormError) do |error|
          expect(error.error_key).to eq('api.organizations.invitations.errors.invalid_email_format')
        end
      end
    end

    # The invitation stores the normalized address and opens an account for
    # it, so the mail has to go to the same characters.
    context 'when normalization changes the email' do
      it 'refuses an address that case folding turns into a different one' do
        params['email'] = "invitee@stra\u00DFe.example.com"

        expect { logic.raise_concerns }.to raise_error(Onetime::FormError) do |error|
          expect(error.error_key).to eq('api.organizations.invitations.errors.invalid_email_format')
        end
      end

      it 'takes a decomposed address in its stored form' do
        params['email'] = "Jose\u0301@example.com"

        expect(logic.email).to eq("jos\u00E9@example.com")
        expect(OT::Utils.normalize_email(logic.email)).to eq(logic.email)
      end
    end

    context 'when role is invalid' do
      let(:params) { { 'extid' => 'ext-org-123', 'email' => 'test@example.com', 'role' => 'superuser' } }

      it 'raises form error for invalid role' do
        expect { logic.raise_concerns }.to raise_error(Onetime::FormError) do |error|
          expect(error.error_key).to eq('api.organizations.invitations.errors.invalid_role')
        end
      end
    end

    context 'when role is owner' do
      let(:params) { { 'extid' => 'ext-org-123', 'email' => 'test@example.com', 'role' => 'owner' } }

      # Note: 'owner' is not in the allowed list ['member', 'admin'],
      # so role validation fires before the explicit "Cannot invite as owner" check
      it 'raises form error for invalid role' do
        expect { logic.raise_concerns }.to raise_error(Onetime::FormError) do |error|
          expect(error.error_key).to eq('api.organizations.invitations.errors.invalid_role')
        end
      end
    end

    context 'when user is already a member' do
      let(:existing_customer) do
        instance_double(Onetime::Customer, objid: 'existing-cust')
      end

      before do
        allow(Onetime::Customer).to receive(:find_by_email)
          .with('invitee@example.com').and_return(existing_customer)
        allow(organization).to receive(:member?).with(existing_customer).and_return(true)
      end

      it 'raises form error for existing member' do
        expect { logic.raise_concerns }.to raise_error(Onetime::FormError) do |error|
          expect(error.error_key).to eq('api.organizations.invitations.errors.user_already_member')
        end
      end
    end

    context 'when invitation is already pending' do
      let(:pending_invite) do
        instance_double(Onetime::OrganizationMembership, pending?: true)
      end

      before do
        allow(Onetime::OrganizationMembership).to receive(:find_pending_by_email)
          .and_return(pending_invite)
      end

      it 'raises form error for duplicate invitation' do
        expect { logic.raise_concerns }.to raise_error(Onetime::FormError) do |error|
          expect(error.error_key).to eq('api.organizations.invitations.errors.invitation_already_pending')
        end
      end
    end

    context 'when admin role is specified' do
      let(:params) { { 'extid' => 'ext-org-123', 'email' => 'admin@example.com', 'role' => 'admin' } }

      it 'allows admin role' do
        expect { logic.raise_concerns }.not_to raise_error
      end
    end

    context 'with valid params and owner permission' do
      it 'does not raise any error' do
        expect { logic.raise_concerns }.not_to raise_error
      end

      it "charges the inviter's per-customer budget last" do
        allow(logic).to receive(:enforce_invitation_create_rate_limit!)

        logic.raise_concerns

        expect(logic).to have_received(:enforce_invitation_create_rate_limit!).with('ext-cust-owner')
      end

      it 'does not charge a refused invitation' do
        allow(Onetime::OrganizationMembership).to receive(:find_pending_by_email).and_return(double('pending'))
        allow(logic).to receive(:enforce_invitation_create_rate_limit!)

        expect { logic.raise_concerns }.to raise_error(Onetime::FormError)
        expect(logic).not_to have_received(:enforce_invitation_create_rate_limit!)
      end

      it 'refuses once the inviter is locked out' do
        allow(logic).to receive(:enforce_invitation_create_rate_limit!)
          .and_raise(Onetime::LimitExceeded.new('Too many invitations sent. Please try again later.'))

        expect { logic.raise_concerns }.to raise_error(Onetime::LimitExceeded)
      end
    end

    context 'with valid params and admin permission' do
      let(:admin_membership) do
        instance_double(Onetime::OrganizationMembership, admin?: true, active?: true, domain_scoped?: false)
      end

      before do
        allow(organization).to receive(:owner?).with(customer).and_return(false)
        allow(Onetime::OrganizationMembership).to receive(:find_by_org_customer)
          .with('org-123', 'cust-owner-123').and_return(admin_membership)
        allow(admin_membership).to receive(:has_capability?).with('manage_members').and_return(true)
      end

      it 'allows admin to create invitation' do
        expect { logic.raise_concerns }.not_to raise_error
      end
    end
  end

  describe '#process' do
    let(:new_membership) do
      instance_double(
        Onetime::OrganizationMembership,
        objid: 'membership-new-123',
        token: 'invite-token-abc',
        safe_dump: { 'id' => 'membership-new-123', 'role' => 'member', 'status' => 'pending' }
      )
    end

    let(:owner_membership) do
      instance_double(Onetime::OrganizationMembership, active?: true, domain_scoped?: false)
    end

    before do
      allow(Onetime::Organization).to receive(:find_by_extid).and_return(organization)
      allow(organization).to receive(:owner?).with(customer).and_return(true)
      allow(Onetime::Customer).to receive(:find_by_email).and_return(nil)
      allow(Onetime::OrganizationMembership).to receive(:find_pending_by_email).and_return(nil)
      allow(Onetime::OrganizationMembership).to receive(:create_invitation!)
        .and_return(new_membership)
      allow(Onetime::Jobs::Publisher).to receive(:enqueue_email)
      # Mock membership lookup for require_capability_in!
      allow(Onetime::OrganizationMembership).to receive(:find_by_org_customer)
        .with('org-123', 'cust-owner-123').and_return(owner_membership)
      allow(owner_membership).to receive(:has_capability?).with('manage_members').and_return(true)

      # Call raise_concerns to set up @organization
      logic.raise_concerns
    end

    it 'creates invitation membership' do
      expect(Onetime::OrganizationMembership).to receive(:create_invitation!)
        .with(
          organization: organization,
          email: 'invitee@example.com',
          role: 'member',
          inviter: customer
        )
        .and_return(new_membership)
      logic.process
    end

    it 'queues invitation email' do
      expect(Onetime::Jobs::Publisher).to receive(:enqueue_email)
        .with(
          :organization_invitation,
          hash_including(
            invited_email: 'invitee@example.com',
            organization_name: 'Test Organization',
            inviter_email: 'owner@example.com',
            role: 'member',
            invite_token: 'invite-token-abc'
          ),
          fallback: :sync
        )
      logic.process
    end

    it 'returns success data with membership record' do
      result = logic.process
      expect(result).to have_key(:user_id)
      expect(result).to have_key(:record)
      expect(result[:user_id]).to eq('ext-cust-owner')
      expect(result[:record]).to include('id' => 'membership-new-123')
    end

    it 'logs the invitation creation' do
      expect(OT).to receive(:info).with(/Created invitation/)
      logic.process
    end

    # #3812 regression: blank ("") locales are truthy and would slip past the
    # `locale || cust.locale || OT.default_locale` chain — a blank request
    # locale must fall through to the inviter's stored locale, and a blank
    # stored locale must fall through to the default.
    describe 'locale normalization on the :organization_invitation email' do
      def enqueued_invitation_locale
        captured = []
        allow(Onetime::Jobs::Publisher).to receive(:enqueue_email) do |template, payload, **_kwargs|
          captured << payload[:locale] if template == :organization_invitation
          nil
        end

        logic.process

        expect(captured.size).to eq(1),
          "Expected exactly one :organization_invitation email, got #{captured.size}"
        captured.first
      end

      context 'when the request locale is blank and the inviter has a stored locale' do
        let(:params) do
          { 'extid' => 'ext-org-123', 'email' => 'invitee@example.com', 'role' => 'member', 'locale' => '' }
        end

        before { allow(customer).to receive(:locale).and_return('fr') }

        it 'falls through to the inviter locale' do
          expect(enqueued_invitation_locale).to eq('fr')
        end
      end

      context 'when both the request locale and the inviter locale are blank' do
        let(:params) do
          { 'extid' => 'ext-org-123', 'email' => 'invitee@example.com', 'role' => 'member', 'locale' => '' }
        end

        before { allow(customer).to receive(:locale).and_return('') }

        it 'falls back to the default locale' do
          expect(enqueued_invitation_locale).to eq(OT.default_locale)
        end
      end

      context 'when the request carries a locale' do
        let(:params) do
          { 'extid' => 'ext-org-123', 'email' => 'invitee@example.com', 'role' => 'member', 'locale' => 'de' }
        end

        before { allow(customer).to receive(:locale).and_return('fr') }

        it 'wins over the inviter locale' do
          expect(enqueued_invitation_locale).to eq('de')
        end
      end
    end
  end

  describe '#form_fields' do
    it 'returns hash with email and role' do
      fields = logic.form_fields
      expect(fields[:email]).to eq('invitee@example.com')
      expect(fields[:role]).to eq('member')
    end
  end

  describe '#valid_email?' do
    it 'validates correct email format' do
      expect(logic.send(:valid_email?, 'test@example.com')).to be_truthy
    end

    it 'validates email with subdomain' do
      expect(logic.send(:valid_email?, 'test@sub.example.com')).to be_truthy
    end

    it 'rejects email without @' do
      expect(logic.send(:valid_email?, 'notanemail')).to be_falsey
    end

    it 'rejects email without domain' do
      expect(logic.send(:valid_email?, 'test@')).to be_falsey
    end

    it 'rejects email with spaces' do
      expect(logic.send(:valid_email?, 'test @example.com')).to be_falsey
    end
  end

  describe '#note_member_counts' do
    let(:entitlements) { double('SortedSet', any?: has_entitlements) }
    let(:has_entitlements) { false }
    let(:owner_membership) do
      instance_double(Onetime::OrganizationMembership, active?: true, admin?: true, domain_scoped?: false)
    end

    before do
      allow(Onetime::Organization).to receive(:find_by_extid)
        .with('ext-org-123').and_return(organization)
      allow(organization).to receive(:owner?).with(customer).and_return(true)
      allow(organization).to receive(:respond_to?).with(:at_limit?).and_return(true)
      allow(organization).to receive(:entitlements).and_return(entitlements)
      allow(organization).to receive(:member_count).and_return(5)
      allow(organization).to receive(:pending_invitation_count).and_return(2)
      # Per-role counts default to zero unless a context overrides them.
      allow(organization).to receive(:member_count_by_role).and_return(0)
      allow(organization).to receive(:pending_invitation_count_by_role).and_return(0)
      allow(organization).to receive(:at_limit?).and_return(false)
      allow(Onetime::Customer).to receive(:find_by_email).and_return(nil)
      allow(Onetime::OrganizationMembership).to receive(:find_pending_by_email).and_return(nil)
      # Mock membership lookup for require_capability_in!
      allow(Onetime::OrganizationMembership).to receive(:find_by_org_customer)
        .with('org-123', 'cust-owner-123').and_return(owner_membership)
      allow(owner_membership).to receive(:has_capability?).with('manage_members').and_return(true)
    end

    context 'when billing is disabled (no entitlements)' do
      let(:has_entitlements) { false }

      it 'skips quota check (standalone mode)' do
        expect { logic.raise_concerns }.not_to raise_error
      end
    end

    context 'when billing is enabled and at aggregate limit', billing: true do
      let(:has_entitlements) { true }

      before do
        # Current count: 5 members + 2 pending = 7 total
        allow(organization).to receive(:at_limit?)
          .with('total_members_per_org', 7).and_return(true)
      end

      it 'allows the invitation and logs the count' do
        expect(OT).to receive(:info).with(/at or past total_members_per_org \(count: 7\)/)
        expect { logic.raise_concerns }.not_to raise_error
      end
    end

    context 'when at role-specific limit but under aggregate cap', billing: true do
      let(:has_entitlements) { true }

      before do
        # 3 regular members, 1 pending member invite, role-specific cap reached.
        allow(organization).to receive(:member_count_by_role).with('member').and_return(3)
        allow(organization).to receive(:pending_invitation_count_by_role).with('member').and_return(1)
        allow(organization).to receive(:at_limit?)
          .with('role_members_per_org', 4).and_return(true)
      end

      it 'allows the invitation and logs the count' do
        expect(OT).to receive(:info).with(/at or past role_members_per_org \(count: 4\)/)
        expect { logic.raise_concerns }.not_to raise_error
      end
    end

    context 'when inviting an admin and at role_admins_per_org', billing: true do
      let(:has_entitlements) { true }
      let(:params) { { 'extid' => 'ext-org-123', 'email' => 'newadmin@example.com', 'role' => 'admin' } }

      before do
        allow(organization).to receive(:member_count_by_role).with('admin').and_return(2)
        allow(organization).to receive(:pending_invitation_count_by_role).with('admin').and_return(0)
        allow(organization).to receive(:at_limit?)
          .with('role_admins_per_org', 2).and_return(true)
      end

      it 'allows the invitation and logs the count' do
        expect(OT).to receive(:info).with(/at or past role_admins_per_org \(count: 2\)/)
        expect { logic.raise_concerns }.not_to raise_error
      end
    end

    context 'when inviting an admin and role_admins_per_org is 0', billing: true do
      let(:has_entitlements) { true }
      let(:params) { { 'extid' => 'ext-org-123', 'email' => 'newadmin@example.com', 'role' => 'admin' } }

      before do
        allow(organization).to receive(:at_limit?)
          .with('role_admins_per_org', 0).and_return(true)
      end

      it 'allows the invitation and logs the count' do
        expect(OT).to receive(:info).with(/at or past role_admins_per_org \(count: 0\)/)
        expect { logic.raise_concerns }.not_to raise_error
      end
    end

    context 'when at a plan count with invalid email', billing: true do
      let(:has_entitlements) { true }
      let(:params) { { 'extid' => 'ext-org-123', 'email' => 'not-valid', 'role' => 'admin' } }

      before do
        allow(organization).to receive(:at_limit?)
          .with('role_admins_per_org', 0).and_return(true)
      end

      it 'returns the email validation error' do
        expect { logic.raise_concerns }.to raise_error(Onetime::FormError) do |error|
          expect(error.error_key).to eq('api.organizations.invitations.errors.invalid_email_format')
        end
      end
    end

    context 'when billing is enabled and under all limits', billing: true do
      let(:has_entitlements) { true }

      before do
        # Default mocks already return false from at_limit?, but assert
        # the aggregate-cap check still fires with the correct total.
        allow(organization).to receive(:at_limit?)
          .with('total_members_per_org', 7).and_return(false)
      end

      it 'allows invitation creation' do
        expect { logic.raise_concerns }.not_to raise_error
      end
    end
  end
end
