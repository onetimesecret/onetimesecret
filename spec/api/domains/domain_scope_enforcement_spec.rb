# spec/integration/api/domains/domain_scope_enforcement_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration Tests for Domain-Scope Enforcement (Issue #3384)
# =============================================================================
#
# Verifies that domain-scoped SSO members cannot access domains, brand data,
# images, or perform member operations outside their scope.
#
# Background
# ----------
# OrganizationMembership#domain_scope_id stores the domain's objid when a user
# joins via SSO. can_access_domain?(domain) returns true only if the member is
# org-scoped (nil domain_scope_id) or domain_scope_id matches the domain's objid.
#
# The scope checks sit AFTER entitlement gates, so the test actor must be an
# admin (which carries custom_domains, manage_members, custom_branding) to
# exercise the scope enforcement code paths.
#
# REQUIREMENTS:
# - Valkey running on port 2163: pnpm run test:database:start
# - AUTHENTICATION_MODE=full
#
# RUN:
#   source .env.test && pnpm run test:rspec spec/integration/api/domains/domain_scope_enforcement_spec.rb
#
# =============================================================================

require 'spec_helper'

RSpec.describe 'Domain-scope enforcement (#3384)', type: :integration do
  before(:all) do
    require 'onetime'
    Onetime.boot! :test

    require 'domains/logic/base'
    require 'domains/logic/domains/list_domains'
    require 'domains/logic/domains/get_domain'
    require 'domains/logic/domains/get_domain_brand'
    require 'domains/logic/domains/get_domain_image'
    require 'domains/logic/domains/add_domain'
    require 'domains/logic/domains/get_dns_widget_token'
    require 'domains/logic/sso_config/get_sso_config'
    require 'domains/logic/sso_config/put_sso_config'
    require 'domains/logic/sso_config/patch_sso_config'
    require 'domains/logic/sso_config/delete_sso_config'
    require 'domains/logic/sso_config/run_diagnostics'
    require 'organizations/logic/base'
    require 'organizations/logic/invitations/create_invitation'
    require 'organizations/logic/invitations/resend_invitation'
    require 'organizations/logic/invitations/revoke_invitation'
    require 'organizations/logic/members/remove_member'
    require 'organizations/logic/members/update_member_role'
  end

  let(:run_id) { "scope_#{Familia.now.to_i}_#{SecureRandom.hex(4)}" }

  # Hostnames take no underscore (UpdateDomainContext#normalize_domain
  # refuses one), so the domains use a hyphenated run_id.
  let(:host_id) { run_id.tr('_', '-') }

  # Owner creates and owns the org
  let!(:owner) do
    Onetime::Customer.create!(email: "#{run_id}_owner@test.com")
  end

  let!(:organization) do
    org = Onetime::Organization.create!("Scope Test Org #{run_id}", owner, "#{run_id}_org@test.com")
    org.materialize_standalone_entitlements! if org.respond_to?(:materialize_standalone_entitlements!)
    owner_m = Onetime::OrganizationMembership.find_by_org_customer(org.objid, owner.objid)
    owner_m&.materialize_for_role! if owner_m&.respond_to?(:materialize_for_role!)
    org
  end

  # Domain A: the domain our scoped admin is locked to
  let!(:domain_a) do
    domain = Onetime::CustomDomain.new
    domain.display_domain = "#{host_id}-a.example.com"
    domain.org_id = organization.objid
    domain.save
    organization.domains.add(domain.objid)
    domain
  end

  # Domain B: a different domain in the same org (off-limits to scoped admin)
  let!(:domain_b) do
    domain = Onetime::CustomDomain.new
    domain.display_domain = "#{host_id}-b.example.com"
    domain.org_id = organization.objid
    domain.save
    organization.domains.add(domain.objid)
    domain
  end

  # Domain-scoped admin: has admin entitlements but is scoped to domain_a.
  # Admin role is required because scope checks sit after entitlement gates
  # (custom_domains, manage_members, custom_branding).
  let!(:scoped_admin) do
    Onetime::Customer.create!(email: "#{run_id}_scoped@test.com")
  end

  let!(:scoped_membership) do
    membership = organization.add_members_instance(
      scoped_admin,
      through_attrs: {
        role: 'admin',
        status: 'active',
        domain_scope_id: domain_a.objid,
      },
    )
    membership.materialize_for_role! if membership.respond_to?(:materialize_for_role!)
    membership
  end

  # Org-scoped admin: has admin entitlements with no domain restriction.
  # Used as regression control — should see all domains.
  let!(:org_admin) do
    Onetime::Customer.create!(email: "#{run_id}_orgadmin@test.com")
  end

  let!(:org_admin_membership) do
    membership = organization.add_members_instance(
      org_admin,
      through_attrs: {
        role: 'admin',
        status: 'active',
      },
    )
    membership.materialize_for_role! if membership.respond_to?(:materialize_for_role!)
    membership
  end

  # A regular member to use as a target for member operations
  let!(:target_member) do
    customer = Onetime::Customer.create!(email: "#{run_id}_target@test.com")
    membership = organization.add_members_instance(
      customer,
      through_attrs: { role: 'member', status: 'active' },
    )
    membership.materialize_for_role! if membership.respond_to?(:materialize_for_role!)
    customer
  end

  after do
    organization.list_domains.each { |d| d.destroy! rescue nil }
    # Clean up all memberships
    [scoped_admin, org_admin, target_member].each do |user|
      m = Onetime::OrganizationMembership.find_by_org_customer(organization.objid, user.objid)
      m&.destroy! rescue nil
    end
    organization&.destroy! rescue nil
    [scoped_admin, org_admin, target_member, owner].each { |u| u&.destroy! rescue nil }
  end

  # Build a StrategyResult double wired to the given customer + the org under test.
  # Matches the metadata shape that OrganizationContext consumes.
  def strategy_result_for(customer)
    double(
      'StrategyResult',
      session: {},
      user: customer,
      authenticated?: true,
      auth_method: 'sessionauth',
      metadata: { organization_context: { organization: organization } },
    )
  end

  # ==========================================================================
  # Fixture sanity: verify the admin actor passes entitlement gates
  # ==========================================================================

  describe 'fixture sanity', :shared_db_state do
    it 'scoped admin has custom_domains entitlement' do
      expect(scoped_membership.can?('custom_domains')).to be(true),
        'Admin must have custom_domains to exercise scope checks'
    end

    it 'scoped admin has manage_members capability' do
      expect(scoped_membership.has_capability?('manage_members')).to be(true),
        'Admin must have manage_members to exercise scope checks on invitation/member ops'
    end

    it 'scoped admin is domain-scoped to domain_a' do
      expect(scoped_membership.domain_scoped?).to be(true)
      expect(scoped_membership.domain_scope_id).to eq(domain_a.objid)
    end

    it 'org admin is org-scoped (nil domain_scope_id)' do
      expect(org_admin_membership.org_scoped?).to be(true)
      expect(org_admin_membership.domain_scope_id.to_s).to be_empty
    end
  end

  # ==========================================================================
  # ListDomains: domain-scoped admin sees only their domain
  # ==========================================================================

  describe 'ListDomains scope filtering', :shared_db_state do
    it 'domain-scoped admin sees only their scoped domain' do
      logic = DomainsAPI::Logic::Domains::ListDomains.new(
        strategy_result_for(scoped_admin),
        {},
      )
      logic.raise_concerns
      result = logic.process

      domain_names = result[:records].map { |d| d[:display_domain] }
      expect(domain_names).to include(domain_a.display_domain)
      expect(domain_names).not_to include(domain_b.display_domain),
        "Domain-scoped admin should not see domain_b (#{domain_b.display_domain})"
      expect(result[:count]).to eq(1)
    end

    it 'org-scoped admin sees all domains (no regression)' do
      logic = DomainsAPI::Logic::Domains::ListDomains.new(
        strategy_result_for(org_admin),
        {},
      )
      logic.raise_concerns
      result = logic.process

      domain_names = result[:records].map { |d| d[:display_domain] }
      expect(domain_names).to include(domain_a.display_domain)
      expect(domain_names).to include(domain_b.display_domain)
      expect(result[:count]).to eq(2)
    end
  end

  # ==========================================================================
  # GetDomain: domain-scoped admin denied for out-of-scope domain
  # ==========================================================================

  describe 'GetDomain scope enforcement', :shared_db_state do
    it 'domain-scoped admin can access their scoped domain' do
      logic = DomainsAPI::Logic::Domains::GetDomain.new(
        strategy_result_for(scoped_admin),
        { 'extid' => domain_a.extid },
      )
      expect { logic.raise_concerns }.not_to raise_error
    end

    it 'domain-scoped admin is denied access to a different domain' do
      logic = DomainsAPI::Logic::Domains::GetDomain.new(
        strategy_result_for(scoped_admin),
        { 'extid' => domain_b.extid },
      )
      expect { logic.raise_concerns }.to raise_error(OT::RecordNotFound, 'Domain not found')
    end

    it 'org-scoped admin can access any domain' do
      logic = DomainsAPI::Logic::Domains::GetDomain.new(
        strategy_result_for(org_admin),
        { 'extid' => domain_b.extid },
      )
      expect { logic.raise_concerns }.not_to raise_error
    end
  end

  # ==========================================================================
  # GetDomainBrand: domain-scoped admin denied for out-of-scope domain
  # ==========================================================================

  describe 'GetDomainBrand scope enforcement', :shared_db_state do
    it 'domain-scoped admin is denied brand access for out-of-scope domain' do
      logic = DomainsAPI::Logic::Domains::GetDomainBrand.new(
        strategy_result_for(scoped_admin),
        { 'extid' => domain_b.extid },
      )
      expect { logic.raise_concerns }.to raise_error(OT::RecordNotFound, 'Domain not found')
    end

    it 'domain-scoped admin can access brand for their scoped domain' do
      logic = DomainsAPI::Logic::Domains::GetDomainBrand.new(
        strategy_result_for(scoped_admin),
        { 'extid' => domain_a.extid },
      )
      expect { logic.raise_concerns }.not_to raise_error
    end
  end

  # ==========================================================================
  # GetDomainImage: domain-scoped admin denied for out-of-scope domain
  # ==========================================================================

  describe 'GetDomainImage scope enforcement', :shared_db_state do
    it 'domain-scoped admin is denied image access for out-of-scope domain' do
      # GetDomainLogo is the concrete subclass
      logic = DomainsAPI::Logic::Domains::GetDomainLogo.new(
        strategy_result_for(scoped_admin),
        { 'extid' => domain_b.extid },
      )
      # Scope check fires before the image-exists check, so we get
      # "Domain not found" not "Image not found"
      expect { logic.raise_concerns }.to raise_error(OT::RecordNotFound, 'Domain not found')
    end
  end

  # ==========================================================================
  # authorize_domain_config!: domain-scoped admin denied config writes
  # ==========================================================================
  #
  # authorize_domain_config! is the shared policy used by all config write
  # endpoints (ApiConfig, HomepageConfig, SenderConfig, SsoConfig, UpdateBrand,
  # UpdateImage, RemoveImage). Testing the policy directly covers all of them.
  #

  describe 'authorize_domain_config! scope enforcement', :shared_db_state do
    # authorize_domain_config! gates on manage_org (owner-level) before the
    # scope check. An admin never reaches the scope code. To exercise the
    # scope check itself, we create a second owner scoped to domain_a.
    # This is artificial but tests the defense-in-depth layer.
    let!(:scoped_owner) do
      customer = Onetime::Customer.create!(email: "#{run_id}_scopedowner@test.com")
      # Transfer ownership is complex, so we add as admin and set owner role
      membership = organization.add_members_instance(
        customer,
        through_attrs: {
          role: 'owner',
          status: 'active',
          domain_scope_id: domain_a.objid,
        },
      )
      membership.materialize_for_role! if membership.respond_to?(:materialize_for_role!)
      customer
    end

    after do
      m = Onetime::OrganizationMembership.find_by_org_customer(organization.objid, scoped_owner.objid)
      m&.destroy! rescue nil
      scoped_owner&.destroy! rescue nil
    end

    # Build a minimal logic class that includes the policy for testing
    let(:policy_test_class) do
      Class.new(DomainsAPI::Logic::Base) do
        include DomainsAPI::Policies::DomainConfigAuthorization

        attr_reader :custom_domain, :organization

        def config_entitlement
          'custom_branding'
        end

        def config_entitlement_error
          'Custom branding requires the custom_branding entitlement.'
        end

        def process_params; end

        def raise_concerns
          authorize_domain_config!(params['extid'])
        end

        def process
          { authorized: true }
        end
      end
    end

    it 'domain-scoped owner is denied config write for out-of-scope domain' do
      logic = policy_test_class.new(
        strategy_result_for(scoped_owner),
        { 'extid' => domain_b.extid },
      )
      expect { logic.raise_concerns }.to raise_error(OT::RecordNotFound, 'Domain not found')
    end

    it 'org-scoped owner can write config for any domain' do
      logic = policy_test_class.new(
        strategy_result_for(owner),
        { 'extid' => domain_b.extid },
      )
      expect { logic.raise_concerns }.not_to raise_error
    end

    it 'admin is blocked by manage_org capability before scope check' do
      # Documents the layered defense: admins never reach the scope check
      # because manage_org is owner-only.
      logic = policy_test_class.new(
        strategy_result_for(scoped_admin),
        { 'extid' => domain_a.extid },
      )
      expect { logic.raise_concerns }.to raise_error(OT::CapabilityRequired)
    end
  end

  # ==========================================================================
  # Member operations: domain-scoped admin cannot create/remove/invite
  # ==========================================================================
  #
  # CreateInvitation, ResendInvitation, RevokeInvitation, UpdateMemberRole,
  # and RemoveMember all gate on domain_scoped? before other role checks.
  #
  # The error_type is :forbidden but the HTTP status is 422 (FormError maps
  # to 422 via otto_hooks.rb). The :forbidden value appears in the response
  # JSON's error_type field, not as the HTTP status code.
  #

  describe 'CreateInvitation scope enforcement', :shared_db_state do
    it 'domain-scoped admin cannot create invitations' do
      logic = OrganizationAPI::Logic::Invitations::CreateInvitation.new(
        strategy_result_for(scoped_admin),
        { 'extid' => organization.extid, 'email' => "invite-#{run_id}@test.com", 'role' => 'member' },
      )
      expect { logic.raise_concerns }.to raise_error(OT::FormError) do |e|
        expect(e.error_type).to eq(:forbidden)
        expect(e.error_key).to eq('api.organizations.errors.domain_scoped_forbidden')
      end
    end

    it 'org-scoped admin can create invitations' do
      logic = OrganizationAPI::Logic::Invitations::CreateInvitation.new(
        strategy_result_for(org_admin),
        { 'extid' => organization.extid, 'email' => "invite-#{run_id}@test.com", 'role' => 'member' },
      )
      expect { logic.raise_concerns }.not_to raise_error
    end
  end

  # ==========================================================================
  # AddDomain: a domain-scoped admin cannot add domains to the organization
  # ==========================================================================
  #
  # A domain-scoped membership covers one domain. A domain it adds would sit
  # outside its own scope, so AddDomain refuses it the way the organization
  # APIs refuse org-wide actions (require_org_wide_capability!).
  #
  describe 'AddDomain scope enforcement', :shared_db_state do
    def add_domain_logic(customer)
      DomainsAPI::Logic::Domains::AddDomain.new(
        strategy_result_for(customer),
        { 'domain' => "#{host_id}-new.example.com" },
      )
    end

    it 'domain-scoped admin cannot add a domain' do
      expect { add_domain_logic(scoped_admin).raise_concerns }.to raise_error(Onetime::Forbidden) do |e|
        expect(e.error_key).to eq('api.organizations.errors.domain_scoped_forbidden')
      end
    end

    it 'domain-scoped admin cannot add a domain by naming the organization' do
      logic = DomainsAPI::Logic::Domains::AddDomain.new(
        strategy_result_for(scoped_admin),
        { 'domain' => "#{host_id}-new.example.com", 'org_id' => organization.extid },
      )
      expect { logic.raise_concerns }.to raise_error(Onetime::Forbidden) do |e|
        expect(e.error_key).to eq('api.organizations.errors.domain_scoped_forbidden')
      end
    end

    it 'org-scoped admin can add a domain' do
      expect { add_domain_logic(org_admin).raise_concerns }.not_to raise_error
    end
  end

  # GetDnsWidgetToken answers for the named domain's validation strategy
  # when the caller can reach that domain, and for the install's otherwise.
  describe 'GetDnsWidgetToken scope enforcement', :shared_db_state do
    def named_domain_for(customer, domain)
      logic = DomainsAPI::Logic::Domains::GetDnsWidgetToken.new(
        strategy_result_for(customer),
        { 'domain' => domain.display_domain },
      )
      logic.send(:named_domain)
    end

    it 'domain-scoped admin gets the install answer for a sibling domain' do
      expect(named_domain_for(scoped_admin, domain_b)).to be_nil
    end

    it 'domain-scoped admin gets the answer for their scoped domain' do
      expect(named_domain_for(scoped_admin, domain_a)&.objid).to eq(domain_a.objid)
    end

    it 'org-scoped admin gets the answer for any domain' do
      expect(named_domain_for(org_admin, domain_b)&.objid).to eq(domain_b.objid)
    end
  end

  # A domain's SSO settings need manage_org and manage_sso (owner by
  # default), so only a domain-scoped owner reaches these checks. The IdP a
  # config names decides identity for the whole organization, so changing it
  # needs an org-wide membership; the settings also list the organization's
  # proven email domains, which name its other custom domains.
  describe 'SSO settings scope enforcement', :shared_db_state do
    let!(:scoped_owner) do
      customer   = Onetime::Customer.create!(email: "#{run_id}_sso_scopedowner@test.com")
      membership = organization.add_members_instance(
        customer,
        through_attrs: { role: 'owner', status: 'active', domain_scope_id: domain_a.objid },
      )
      membership.materialize_for_role! if membership.respond_to?(:materialize_for_role!)
      customer
    end

    let(:entra_params) do
      {
        'extid' => domain_a.extid,
        'provider_type' => 'entra_id',
        'display_name' => 'Scoped Entra',
        'client_id' => 'scoped-client-id',
        'client_secret' => 'scoped-client-secret',
        'tenant_id' => '12345678-1234-1234-1234-123456789abc',
        'enabled' => 'true',
      }
    end

    before do
      conf             = OT.conf.dup
      conf['features'] = (conf['features'] || {}).merge(
        'organizations' => (conf.dig('features', 'organizations') || {}).merge('sso_enabled' => true),
      )
      allow(OT).to receive(:conf).and_return(OT::Config.wrap(conf))
    end

    after do
      Onetime::CustomDomain::SsoConfig.delete_for_domain!(domain_a.identifier) rescue nil
      m = Onetime::OrganizationMembership.find_by_org_customer(organization.objid, scoped_owner.objid)
      m&.destroy! rescue nil
      scoped_owner&.destroy! rescue nil
    end

    def sso_logic(klass, customer, params = {})
      klass.new(strategy_result_for(customer), { 'extid' => domain_a.extid }.merge(params))
    end

    def store_config(grant_org_scope: false, enabled: false)
      Onetime::CustomDomain::SsoConfig.create!(
        domain_id: domain_a.identifier,
        provider_type: 'entra_id',
        display_name: 'Stored Entra',
        client_id: 'stored-client-id',
        client_secret: 'stored-client-secret',
        tenant_id: '12345678-1234-1234-1234-123456789abc',
        enabled: enabled,
        grant_org_scope: grant_org_scope,
      )
    end

    def expect_domain_scoped_forbidden(&)
      expect(&).to raise_error(Onetime::Forbidden) do |e|
        expect(e.error_key).to eq('api.organizations.errors.domain_scoped_forbidden')
      end
    end

    it 'domain-scoped owner cannot create the config' do
      expect_domain_scoped_forbidden { sso_logic(DomainsAPI::Logic::SsoConfig::PutSsoConfig, scoped_owner, entra_params).raise_concerns }
    end

    context 'with a stored config' do
      before { store_config }

      it 'domain-scoped owner cannot change or delete it', :aggregate_failures do
        expect_domain_scoped_forbidden { sso_logic(DomainsAPI::Logic::SsoConfig::PutSsoConfig, scoped_owner, entra_params).raise_concerns }
        expect_domain_scoped_forbidden do
          sso_logic(DomainsAPI::Logic::SsoConfig::PatchSsoConfig, scoped_owner, 'display_name' => 'Renamed').raise_concerns
        end
        expect_domain_scoped_forbidden do
          sso_logic(DomainsAPI::Logic::SsoConfig::PatchSsoConfig, scoped_owner, 'grant_org_scope' => 'true').raise_concerns
        end
        expect_domain_scoped_forbidden { sso_logic(DomainsAPI::Logic::SsoConfig::DeleteSsoConfig, scoped_owner).raise_concerns }
      end

      # Switching SSO off is a change too: the rule does not judge direction.
      it 'domain-scoped owner cannot switch it off' do
        expect_domain_scoped_forbidden do
          sso_logic(DomainsAPI::Logic::SsoConfig::PatchSsoConfig, scoped_owner, 'enabled' => 'false').raise_concerns
        end
      end

      it 'org-scoped owner can change it, grant_org_scope included', :aggregate_failures do
        params = entra_params.merge('grant_org_scope' => 'true')
        expect { sso_logic(DomainsAPI::Logic::SsoConfig::PutSsoConfig, owner, params).raise_concerns }.not_to raise_error
        expect do
          sso_logic(DomainsAPI::Logic::SsoConfig::PatchSsoConfig, owner, 'grant_org_scope' => 'true').raise_concerns
        end.not_to raise_error
        expect { sso_logic(DomainsAPI::Logic::SsoConfig::DeleteSsoConfig, owner).raise_concerns }.not_to raise_error
      end

      context 'with a site operator' do
        let!(:colonel_user) do
          customer             = Onetime::Customer.create!(email: "#{run_id}_sso_colonel@test.com")
          customer.role        = 'colonel'
          customer.verified    = 'true'
          customer.verified_by = 'email'
          customer.save
          customer
        end

        after do
          m = Onetime::OrganizationMembership.find_by_org_customer(organization.objid, colonel_user.objid)
          m&.destroy! rescue nil
          colonel_user&.destroy! rescue nil
        end

        it 'is not refused without a membership' do
          expect { sso_logic(DomainsAPI::Logic::SsoConfig::PutSsoConfig, colonel_user, entra_params).raise_concerns }.not_to raise_error
        end

        it 'is refused with a domain-scoped membership' do
          membership = organization.add_members_instance(
            colonel_user,
            through_attrs: { role: 'owner', status: 'active', domain_scope_id: domain_a.objid },
          )
          membership.materialize_for_role! if membership.respond_to?(:materialize_for_role!)

          expect_domain_scoped_forbidden { sso_logic(DomainsAPI::Logic::SsoConfig::PutSsoConfig, colonel_user, entra_params).raise_concerns }
        end
      end

      # Diagnostics can switch a passing config on; a domain-scoped caller
      # still runs the checks, but activation is refused.
      it 'diagnostics never activate for a domain-scoped owner', :aggregate_failures do
        scoped = sso_logic(DomainsAPI::Logic::SsoConfig::RunDiagnostics, scoped_owner, 'activate' => true)
        scoped.raise_concerns
        org_wide = sso_logic(DomainsAPI::Logic::SsoConfig::RunDiagnostics, owner, 'activate' => true)
        org_wide.raise_concerns

        expect(scoped.send(:activation_permitted?)).to be(false)
        expect(org_wide.send(:activation_permitted?)).to be(true)
      end
    end

    context 'with both domains proven' do
      before do
        [domain_a, domain_b].each do |domain|
          domain.ownership_verified   = true
          domain.verified_by_override = true
          domain.save
        end
        store_config
      end

      def verified_email_domains_for(customer)
        logic = sso_logic(DomainsAPI::Logic::SsoConfig::GetSsoConfig, customer)
        logic.raise_concerns
        logic.success_data[:record][:verified_email_domains]
      end

      it 'lists only the scoped domain to a domain-scoped owner' do
        expect(verified_email_domains_for(scoped_owner)).to eq([domain_a.display_domain])
      end

      it 'lists every proven domain to an org-scoped owner' do
        expect(verified_email_domains_for(owner)).to eq([domain_a.display_domain, domain_b.display_domain].sort)
      end
    end
  end

  describe 'RemoveMember scope enforcement', :shared_db_state do
    it 'domain-scoped admin cannot remove members' do
      logic = OrganizationAPI::Logic::Members::RemoveMember.new(
        strategy_result_for(scoped_admin),
        { 'extid' => organization.extid, 'member_extid' => target_member.extid },
      )
      expect { logic.raise_concerns }.to raise_error(OT::FormError) do |e|
        expect(e.error_type).to eq(:forbidden)
        expect(e.error_key).to eq('api.organizations.errors.domain_scoped_forbidden')
      end
    end

    it 'org-scoped admin can remove members' do
      logic = OrganizationAPI::Logic::Members::RemoveMember.new(
        strategy_result_for(org_admin),
        { 'extid' => organization.extid, 'member_extid' => target_member.extid },
      )
      # Should pass raise_concerns (role validation allows admin to remove member)
      expect { logic.raise_concerns }.not_to raise_error
    end
  end

  describe 'UpdateMemberRole scope enforcement', :shared_db_state do
    # UpdateMemberRole gates on manage_org (owner-only) before the scope check,
    # so an admin actor hits CapabilityRequired first. A domain-scoped owner is
    # required to reach (and exercise) the scope guard.
    let!(:scoped_owner) do
      customer = Onetime::Customer.create!(email: "#{run_id}_role_scopedowner@test.com")
      membership = organization.add_members_instance(
        customer,
        through_attrs: {
          role: 'owner',
          status: 'active',
          domain_scope_id: domain_a.objid,
        },
      )
      membership.materialize_for_role! if membership.respond_to?(:materialize_for_role!)
      customer
    end

    after do
      m = Onetime::OrganizationMembership.find_by_org_customer(organization.objid, scoped_owner.objid)
      m&.destroy! rescue nil
      scoped_owner&.destroy! rescue nil
    end

    it 'domain-scoped owner cannot change member roles' do
      logic = OrganizationAPI::Logic::Members::UpdateMemberRole.new(
        strategy_result_for(scoped_owner),
        { 'extid' => organization.extid, 'member_extid' => target_member.extid, 'role' => 'admin' },
      )
      expect { logic.raise_concerns }.to raise_error(OT::FormError) do |e|
        expect(e.error_type).to eq(:forbidden)
        expect(e.error_key).to eq('api.organizations.errors.domain_scoped_forbidden')
      end
    end
  end

  # ==========================================================================
  # GetPermissions bulk mode: domain-scoped admin sees filtered domains
  # ==========================================================================

  describe 'GetPermissions bulk mode scope filtering', :shared_db_state do
    before(:all) do
      require 'account/logic/account/get_permissions'
    end

    def create_auth_result(customer)
      Otto::Security::Authentication::StrategyResult.new(
        session: { 'authenticated' => true, 'external_id' => customer.extid },
        user: customer,
        auth_method: 'sessionauth',
        strategy_name: 'sessionauth',
        metadata: { ip: '127.0.0.1' },
      )
    end

    it 'domain-scoped admin sees only their scoped domain in bulk permissions' do
      auth_result = create_auth_result(scoped_admin)
      logic = AccountAPI::Logic::Account::GetPermissions.new(auth_result, {}, 'en')
      logic.process_params
      logic.raise_concerns
      result = logic.process

      org_data = result[:organizations].find { |o| o[:extid] == organization.extid }
      expect(org_data).not_to be_nil, 'Scoped admin should see their organization'

      domain_extids = org_data[:domains].map { |d| d[:extid] }
      expect(domain_extids).to include(domain_a.extid)
      expect(domain_extids).not_to include(domain_b.extid),
        "Domain-scoped admin should not see domain_b in bulk permissions"
    end

    it 'org-scoped admin sees all domains in bulk permissions' do
      auth_result = create_auth_result(org_admin)
      logic = AccountAPI::Logic::Account::GetPermissions.new(auth_result, {}, 'en')
      logic.process_params
      logic.raise_concerns
      result = logic.process

      org_data = result[:organizations].find { |o| o[:extid] == organization.extid }
      expect(org_data).not_to be_nil

      domain_extids = org_data[:domains].map { |d| d[:extid] }
      expect(domain_extids).to include(domain_a.extid)
      expect(domain_extids).to include(domain_b.extid)
    end
  end

  # ==========================================================================
  # GetPermissions single-resource mode: domain-scoped admin denied
  # ==========================================================================

  describe 'GetPermissions single-resource scope enforcement', :shared_db_state do
    before(:all) do
      require 'account/logic/account/get_permissions'
    end

    def create_auth_result(customer)
      Otto::Security::Authentication::StrategyResult.new(
        session: { 'authenticated' => true, 'external_id' => customer.extid },
        user: customer,
        auth_method: 'sessionauth',
        strategy_name: 'sessionauth',
        metadata: { ip: '127.0.0.1' },
      )
    end

    it 'domain-scoped admin is denied single-resource lookup for out-of-scope domain' do
      auth_result = create_auth_result(scoped_admin)
      params = { 'resource_type' => 'domain', 'resource_id' => domain_b.extid }
      logic = AccountAPI::Logic::Account::GetPermissions.new(auth_result, params, 'en')
      logic.process_params

      expect { logic.raise_concerns }.to raise_error(OT::RecordNotFound, 'Domain not found')
    end

    it 'domain-scoped admin can lookup their scoped domain' do
      auth_result = create_auth_result(scoped_admin)
      params = { 'resource_type' => 'domain', 'resource_id' => domain_a.extid }
      logic = AccountAPI::Logic::Account::GetPermissions.new(auth_result, params, 'en')
      logic.process_params

      expect { logic.raise_concerns }.not_to raise_error
    end
  end

  # ==========================================================================
  # Customer#custom_domains_list: the domain-context picker's source
  # ==========================================================================
  #
  # custom_domains_list feeds the bootstrap custom_domains list
  # (DomainSerializer) and the domain-context admission check
  # (UpdateDomainContext#valid_domain?). It lists, per organization, only the
  # domains the customer's active membership can access.
  #

  describe 'Customer#custom_domains_list scope filtering', :shared_db_state do
    def listed_ids(customer)
      customer.custom_domains_list.map(&:objid)
    end

    it 'domain-scoped admin lists only their scoped domain' do
      expect(listed_ids(scoped_admin)).to eq([domain_a.objid])
    end

    it 'org-scoped admin lists every domain of the organization' do
      expect(listed_ids(org_admin)).to contain_exactly(domain_a.objid, domain_b.objid)
    end

    it 'owner lists every domain of the organization' do
      expect(listed_ids(owner)).to contain_exactly(domain_a.objid, domain_b.objid)
    end

    context 'with a membership that is not active' do
      let!(:inactive_member) do
        customer   = Onetime::Customer.create!(email: "#{run_id}_inactive@test.com")
        membership = organization.add_members_instance(
          customer,
          through_attrs: { role: 'member', status: 'accepted' },
        )
        membership.materialize_for_role! if membership.respond_to?(:materialize_for_role!)
        customer
      end

      after do
        Onetime::OrganizationMembership.find_by_org_customer(organization.objid, inactive_member.objid)&.destroy!
        inactive_member.destroy!
      end

      it 'is still a participant of the organization', :aggregate_failures do
        expect(inactive_member.organization_instances.map(&:objid)).to include(organization.objid)
        expect(Onetime::OrganizationMembership.find_by_org_customer(organization.objid, inactive_member.objid)&.active?).to be(false)
      end

      it 'lists no domains from that organization' do
        expect(inactive_member.custom_domains_list).to be_empty
      end
    end

    context 'with an archived organization' do
      before { organization.archive!('domain-scope spec') }

      it 'lists no domains from that organization', :aggregate_failures do
        expect(owner.custom_domains_list).to be_empty
        expect(org_admin.custom_domains_list).to be_empty
        expect(scoped_admin.custom_domains_list).to be_empty
      end
    end

    # memberships doctor leaves such a membership in place without --repair,
    # relying on this: a scope that names no domain reaches none.
    context 'with a domain scope whose domain was deleted' do
      let!(:dangling_member) do
        customer = Onetime::Customer.create!(email: "#{run_id}_dangling@test.com")
        organization.add_members_instance(
          customer,
          through_attrs: { role: 'admin', status: 'active', domain_scope_id: "deleted-#{run_id}" },
        )
        customer
      end

      after do
        Onetime::OrganizationMembership.find_by_org_customer(organization.objid, dangling_member.objid)&.destroy!
        dangling_member.destroy!
      end

      it 'lists no domains from that organization' do
        expect(dangling_member.custom_domains_list).to be_empty
      end
    end

    context 'with no membership record' do
      let!(:unrecorded_member) do
        customer = Onetime::Customer.create!(email: "#{run_id}_unrecorded@test.com")
        organization.add_members_instance(
          customer,
          through_attrs: { role: 'member', status: 'active' },
        )
        Onetime::OrganizationMembership.find_by_org_customer(organization.objid, customer.objid).destroy!
        customer
      end

      after do
        unrecorded_member.destroy!
      end

      it 'is still a participant of the organization', :aggregate_failures do
        expect(unrecorded_member.organization_instances.map(&:objid)).to include(organization.objid)
        expect(Onetime::OrganizationMembership.find_by_org_customer(organization.objid, unrecorded_member.objid)).to be_nil
      end

      it 'lists no domains from that organization' do
        expect(unrecorded_member.custom_domains_list).to be_empty
      end
    end
  end

  # ==========================================================================
  # Bootstrap (GET /bootstrap/me) and POST /api/account/update-domain-context
  # ==========================================================================
  #
  # Both read Customer#custom_domains_list. A served domain is required for
  # either to list or accept it (CustomDomain#served_as_tenant?), so the
  # fixtures are served here, and each example also asserts the scoped
  # domain is present so a sibling cannot look hidden for that reason.
  #

  describe 'domain-context picker scope', :shared_db_state do
    before(:all) do
      require 'core/views/serializers'
      require 'account/logic'
    end

    before do
      allow(Onetime::CustomDomain).to receive(:serve_unverified?).and_return(true)
    end

    describe 'DomainSerializer' do
      def bootstrap_for(customer, domain_context: nil)
        Core::Views::DomainSerializer.serialize(
          'authenticated' => true,
          'cust' => customer,
          'sess' => { 'domain_context' => domain_context },
          'features' => { 'domains' => { 'enabled' => true } },
          'domain_strategy' => :canonical,
          'display_domain' => nil,
        )
      end

      it 'lists only the scoped domain for a domain-scoped admin' do
        expect(bootstrap_for(scoped_admin)['custom_domains']).to eq([domain_a.display_domain])
      end

      it 'lists both domains for an org-scoped admin' do
        expect(bootstrap_for(org_admin)['custom_domains'])
          .to eq([domain_a.display_domain, domain_b.display_domain].sort)
      end

      it 'omits a stored sibling domain_context for a domain-scoped admin' do
        result = bootstrap_for(scoped_admin, domain_context: domain_b.display_domain)
        expect(result['domain_context']).to be_nil
      end

      it 'keeps a stored domain_context the membership can access' do
        result = bootstrap_for(scoped_admin, domain_context: domain_a.display_domain)
        expect(result['domain_context']).to eq(domain_a.display_domain)
      end
    end

    describe 'UpdateDomainContext' do
      let(:session) { { 'domain_context' => nil } }

      before do
        allow(OT.conf).to receive(:get).and_call_original
        allow(OT.conf).to receive(:get).with('features.domains.enabled', false).and_return(true)
      end

      def update_context_for(customer, domain)
        result = Otto::Security::Authentication::StrategyResult.new(
          session: session,
          user: customer,
          auth_method: 'sessionauth',
          strategy_name: 'sessionauth',
          metadata: {},
        )
        AccountAPI::Logic::Account::UpdateDomainContext.new(result, { 'domain' => domain })
      end

      it 'accepts the scoped domain for a domain-scoped admin', :aggregate_failures do
        logic = update_context_for(scoped_admin, domain_a.display_domain)
        expect { logic.raise_concerns }.not_to raise_error
        logic.process
        expect(session['domain_context']).to eq(domain_a.display_domain)
      end

      it 'rejects a sibling domain for a domain-scoped admin', :aggregate_failures do
        logic = update_context_for(scoped_admin, domain_b.display_domain)
        expect { logic.raise_concerns }.to raise_error(Onetime::FormError, 'Invalid domain')
        logic.process
        expect(session['domain_context']).to be_nil
      end

      it 'accepts either domain for an org-scoped admin' do
        [domain_a, domain_b].each do |domain|
          logic = update_context_for(org_admin, domain.display_domain)
          expect { logic.raise_concerns }.not_to raise_error
        end
      end

      context 'with a sibling domain stored before the scope check' do
        let(:session) { { 'domain_context' => domain_b.display_domain } }

        it 'does not echo it as the previous domain context', :aggregate_failures do
          logic = update_context_for(scoped_admin, domain_a.display_domain)
          logic.raise_concerns
          logic.process
          expect(logic.success_data[:domain_context]).to eq(domain_a.display_domain)
          expect(logic.success_data[:previous_domain_context]).to be_nil
        end

        it 'echoes it for a member whose scope reaches it' do
          logic = update_context_for(org_admin, domain_a.display_domain)
          logic.raise_concerns
          logic.process
          expect(logic.success_data[:previous_domain_context]).to eq(domain_b.display_domain)
        end
      end
    end
  end
end
