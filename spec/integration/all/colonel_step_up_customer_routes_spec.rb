# spec/integration/all/colonel_step_up_customer_routes_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration (Rack-level, real middleware stack, real Valkey)
# =============================================================================
#
# The colonel role lets an account act in any organization through the customer
# APIs, without a membership. The console asks for a step-up window before it
# changes a membership, deletes an organization or removes a domain or its
# config. These examples pin that the customer routes ask for the same window
# when it is the colonel role that permits the action, and only then.
#
# RUN: tests/lanes/run simple --only spec/integration/all/colonel_step_up_customer_routes_spec.rb
#
# =============================================================================

require_relative '../../spec_helper'
require_relative '../integration_spec_helper'

RSpec.describe 'Colonel step-up on the customer APIs', type: :integration do
  include Rack::Test::Methods

  before(:all) do
    require 'onetime'
    Onetime.boot! :test
    Onetime::Application::Registry.prepare_application_registry
  end

  before do
    @orig_admin     = OT.conf.get('site.admin')&.dup
    @orig_site_host = OT.conf.get('site.host')
    @orig_domains   = OT.conf.get('features.domains')&.dup
    @orig_orgs      = OT.conf.get('features.organizations')&.dup
    configure!
  end

  after do
    OT.conf.get('site')['admin']             = @orig_admin
    OT.conf.get('site')['host']              = @orig_site_host
    OT.conf.get('features')['domains']       = @orig_domains
    OT.conf.get('features')['organizations'] = @orig_orgs
    Onetime::Application::Registry.generate_rack_url_map
  end

  def app
    @app ||= Onetime::Application::Registry.generate_rack_url_map
  end

  def configure!(elevation: true)
    OT.conf.get('site')['admin']             = (@orig_admin || {}).merge(
      'allowed_hosts' => ['*'], 'allowed_cidrs' => [],
      'elevation' => { 'enabled' => elevation, 'window' => 600, 'reauth_grace' => 0 },
    )
    OT.conf.get('site')['host']              = 'example.com'
    OT.conf.get('features')['domains']       = (@orig_domains || {}).merge('default' => 'example.com')
    OT.conf.get('features')['organizations'] = (@orig_orgs || {}).merge(
      'sso_enabled' => true, 'custom_mail_enabled' => true, 'incoming_secrets_enabled' => true,
    )
  end

  def create_customer(role: 'customer')
    cust             = Onetime::Customer.create!(email: "#{role}-#{SecureRandom.hex(6)}@example.com")
    cust.role        = role
    cust.verified    = 'true'
    cust.verified_by = 'email'
    cust.save
    cust
  end

  def add_member(org, customer, role)
    membership = Onetime::OrganizationMembership.ensure_membership(org, customer, role: role)
    membership.change_role!(role) if membership.role != role
    membership
  end

  def role_of(org, customer)
    Onetime::OrganizationMembership.find_by_org_customer(org.objid, customer.objid)&.role
  end

  def window(extid: colonel.extid, expires_in: 600)
    { 'elevated_until' => { 'extid' => extid, 'exp' => Familia.now.to_i + expires_in } }
  end

  let(:colonel) { create_customer(role: 'colonel') }
  let(:owner) { create_customer }
  let(:member) { create_customer }
  let(:org) { Onetime::Organization.create!('Another workspace', owner) }
  let(:org_path) { "/api/organizations/#{org.extid}" }
  let(:domain) { Onetime::CustomDomain.create!("tenant-#{SecureRandom.hex(4)}.example.org", org.objid) }

  # The CSRF token is seeded as well: without it a change is refused before
  # any role is read.
  def api(verb, path, as: colonel, params: {}, session: {})
    csrf_token = Rack::Protection::AuthenticityToken.random_token
    env 'rack.session', {
      'external_id' => as.extid,
      'account_id' => 1,
      'authenticated' => true,
      'csrf' => csrf_token,
      Onetime::Session::Surface::KEY => Onetime::Session::Surface::CANONICAL,
    }.merge(session)
    header 'X-CSRF-Token', csrf_token
    header 'Host', 'example.com'
    header 'Accept', 'application/json'
    public_send(verb, path, params)
    last_response.status
  end

  def json_body = JSON.parse(last_response.body)

  def expect_step_up_refusal
    expect(last_response.status).to eq(403)
    expect(json_body).to include('error_code' => 'elevation_required', 'window' => 600)
  end

  describe 'without a membership' do
    before { add_member(org, member, 'member') }

    it 'changes a role only with a live window' do
      path = "#{org_path}/members/#{member.extid}/role"

      api(:patch, path, params: { 'role' => 'admin' })
      expect_step_up_refusal
      expect(json_body['error']).to include('Admin area')
      expect(role_of(org, member)).to eq('member')

      expect(api(:patch, path, params: { 'role' => 'admin' }, session: window)).to eq(200)
      expect(role_of(org, member)).to eq('admin')
    end

    it 'removes a member only with a live window' do
      path = "#{org_path}/members/#{member.extid}"

      api(:delete, path)
      expect_step_up_refusal
      expect(role_of(org, member)).to eq('member')

      expect(api(:delete, path, session: window)).to eq(200)
      expect(role_of(org, member)).to be_nil
    end

    it 'invites a member only with a live window' do
      invite  = { 'email' => "new-#{SecureRandom.hex(4)}@example.com", 'role' => 'admin' }
      pending = -> { Onetime::OrganizationMembership.find_pending_by_email(org, invite['email']) }

      api(:post, "#{org_path}/invitations", params: invite)
      expect_step_up_refusal
      expect(pending.call).to be_nil

      expect(api(:post, "#{org_path}/invitations", params: invite, session: window)).to eq(200)
      expect(pending.call).not_to be_nil
    end

    it 'resends an invitation only with a live window' do
      invitation = Onetime::OrganizationMembership.create_invitation!(
        organization: org, email: "new-#{SecureRandom.hex(4)}@example.com", role: 'member', inviter: owner,
      )
      path       = "#{org_path}/invitations/#{invitation.objid}/resend"

      api(:post, path)
      expect_step_up_refusal

      expect(api(:post, path, session: window)).to eq(200)
    end

    it 'deletes an organization only with a live window' do
      Onetime::Organization.create!('Second workspace', owner)

      api(:delete, org_path)
      expect_step_up_refusal
      expect(Onetime::Organization.find_by_extid(org.extid)).not_to be_nil

      expect(api(:delete, org_path, session: window)).to eq(200)
      expect(Onetime::Organization.find_by_extid(org.extid)).to be_nil
    end

    it 'refuses an expired window and one that names another account' do
      path = "#{org_path}/members/#{member.extid}"

      api(:delete, path, session: window(expires_in: -1))
      expect_step_up_refusal
      api(:delete, path, session: window(extid: owner.extid))
      expect_step_up_refusal
      expect(role_of(org, member)).to eq('member')
    end

    it 'does not ask when step-up is turned off' do
      configure!(elevation: false)

      expect(api(:delete, "#{org_path}/members/#{member.extid}")).to eq(200)
    end

    it 'keeps reads and other changes open' do
      expect(api(:get, org_path)).to eq(200)
      expect(api(:put, org_path, params: { 'display_name' => 'Renamed' })).to eq(200)
    end
  end

  describe 'domain configs' do
    before { allow_any_instance_of(Onetime::Organization).to receive(:can?).and_return(true) }

    # A new domain has a homepage and an API config. The others are not
    # configured, so there the window leads on to the lookup.
    {
      'homepage-config' => 200, 'api-config' => 200, 'sso' => 404, 'email-config' => 404,
      'incoming-config' => 404, 'signin-config' => 404, 'signup-config' => 404
    }.each do |kind, answer|
      it "deletes the #{kind} of another organization only with a live window" do
        path = "/api/domains/#{domain.extid}/#{kind}"

        api(:delete, path)
        expect_step_up_refusal

        expect(api(:delete, path, session: window)).to eq(answer)
      end
    end

    it 'refuses an API key, which has no window' do
      Onetime::CustomDomain::HomepageConfig.upsert(domain_id: domain.identifier, enabled: true)
      basic_authorize(colonel.email, colonel.regenerate_apitoken)
      header 'Host', 'example.com'
      delete "/api/domains/#{domain.extid}/homepage-config"

      expect_step_up_refusal
      expect(Onetime::CustomDomain::HomepageConfig.find_by_domain_id(domain.identifier)).not_to be_nil
    end
  end

  # Removing a domain needs a membership even from a colonel, but not one with
  # the authority to do it.
  it 'removes a domain through a plain membership only with a live window' do
    add_member(org, colonel, 'member')
    path = "/api/domains/#{domain.extid}/remove"

    api(:post, path)
    expect_step_up_refusal
    expect(Onetime::CustomDomain.find_by_extid(domain.extid)).not_to be_nil

    expect(api(:post, path, session: window)).to eq(200)
    expect(Onetime::CustomDomain.find_by_extid(domain.extid)).to be_nil
  end

  describe 'with a membership of its own' do
    it 'does not ask a colonel who owns the organization' do
      own    = Onetime::Organization.create!('Own workspace', colonel)
      add_member(own, member, 'member')
      target = "/api/organizations/#{own.extid}/members/#{member.extid}"

      expect(api(:patch, "#{target}/role", params: { 'role' => 'admin' })).to eq(200)
      expect(api(:delete, target)).to eq(200)
    end

    it 'asks an organization admin for what an admin may not do' do
      other_admin = create_customer
      add_member(org, colonel, 'admin')
      add_member(org, other_admin, 'admin')
      add_member(org, member, 'member')

      expect(api(:delete, "#{org_path}/members/#{member.extid}")).to eq(200)

      api(:delete, "#{org_path}/members/#{other_admin.extid}")
      expect_step_up_refusal
      expect(role_of(org, other_admin)).to eq('admin')
    end
  end

  describe 'with per-member overrides' do
    it 'does not count a granted capability as authority of its own' do
      add_member(org, colonel, 'member').grant_capability('manage_org')

      api(:delete, org_path)
      expect_step_up_refusal
      expect(Onetime::Organization.find_by_extid(org.extid)).not_to be_nil
    end

    it 'does not count a granted entitlement as authority of its own' do
      add_member(org, colonel, 'member').grant_entitlement('custom_domains')

      api(:post, "/api/domains/#{domain.extid}/remove")
      expect_step_up_refusal
      expect(Onetime::CustomDomain.find_by_extid(domain.extid)).not_to be_nil
    end

    it 'asks when a capability of the role was revoked' do
      add_member(org, member, 'member')
      add_member(org, colonel, 'owner').revoke_capability('manage_org')

      api(:patch, "#{org_path}/members/#{member.extid}/role", params: { 'role' => 'admin' })
      expect_step_up_refusal
    end
  end

  it 'does not ask a customer who owns the organization' do
    add_member(org, member, 'member')

    expect(api(:delete, "#{org_path}/members/#{member.extid}", as: owner)).to eq(200)
  end

  it 'answers an ordinary refusal to a customer without access' do
    add_member(org, member, 'member')

    expect(api(:delete, org_path, as: member)).to eq(403)
    expect(json_body['error_code']).not_to eq('elevation_required')
  end

  # The console's own add grants any role up to owner, as a role change does.
  it 'adds a member in the console only with a live window' do
    path    = "/api/colonel/organizations/#{org.extid}/members"
    params  = { 'customer' => colonel.extid, 'role' => 'owner' }
    header 'X-OTS-Confirm', Rack::Utils.escape(org.display_name)

    api(:post, path, params: params)
    expect_step_up_refusal
    expect(role_of(org, colonel)).to be_nil

    expect(api(:post, path, params: params, session: window)).to eq(200)
    expect(role_of(org, colonel)).to eq('owner')
  end
end
