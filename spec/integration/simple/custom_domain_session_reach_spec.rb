# spec/integration/simple/custom_domain_session_reach_spec.rb
#
# frozen_string_literal: true

# What a signed-in session reaches on a custom domain
# (Onetime::Session::OrganizationScope), through the mounted routes: only the
# organization that owns the domain, and the operations on the whole account
# only for an account created there. The same session rules do not apply on the
# canonical host or to an API key.

require_relative '../integration_spec_helper'

RSpec.describe 'Session reach on a custom domain', type: :integration do
  include_context 'auth_rack_test'

  let(:run_id) { SecureRandom.hex(6) }
  let(:password) { 'Session-Reach1234!' }
  let(:tenant_owner) { Onetime::Customer.create!(email: "reach-owner-#{run_id}@example.com") }
  let(:tenant_org) { Onetime::Organization.create!("Tenant #{run_id}", tenant_owner) }
  let(:tenant_domain) { serve_domain(tenant_org) }
  let(:own_org) { Onetime::Organization.create!("Own #{run_id}", customer) }
  let(:own_domain) { serve_domain(own_org) }

  # Belongs to the organization that owns the domain and to one of their own.
  let(:customer) do
    Onetime::Customer.new(email: "reach-#{run_id}@example.com").tap do |account|
      account.update_passphrase(password)
      account.verified = 'true'
      account.apitoken = SecureRandom.hex(20)
      account.save
    end
  end

  before(:all) { Onetime.boot! :test }

  around do |example|
    app
    original_config   = OT.conf.get('features.domains')
    original_features = Onetime::Runtime.features
    begin
      OT.conf.get('features')['domains'] = original_config.merge('enabled' => true, 'default' => 'canonical.example.com')
      Onetime::Runtime.features          = original_features.with(domains_enabled: true)
      Onetime::Middleware::DomainStrategy.initialize_from_config
      example.run
    ensure
      OT.conf.get('features')['domains'] = original_config
      Onetime::Runtime.features          = original_features
      Onetime::Middleware::DomainStrategy.initialize_from_config
    end
  end

  before do
    clear_cookies
    header 'Authorization', nil
    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email).and_return(true)
    own_org
    own_domain
    tenant_org.add_members_instance(customer, through_attrs: { role: 'member', status: 'active' }).materialize_for_role!
  end

  def serve_domain(org)
    domain                      = Onetime::CustomDomain.new(display_domain: "reach-#{SecureRandom.hex(6)}.tenant-example.com", org_id: org.objid)
    domain.ownership_verified   = true
    domain.verified_by_override = true
    domain.verified             = true
    domain.save
    Onetime::CustomDomain.display_domain_index.put(domain.display_domain, domain.identifier)
    org.domains.add(domain.objid)
    Onetime::CustomDomain::SigninConfig.create!(domain_id: domain.identifier, enabled: true, signin_enabled: true)
    Onetime::CustomDomain::ApiConfig.create!(domain_id: domain.identifier, enabled: true)
    domain
  end

  def sign_in_on(host)
    header 'Host', host
    post_json '/auth/login', { login: customer.email, password: password }
    expect(last_response.status).to eq(200), last_response.body
  end

  def get_json(path)
    get path, {}, { 'HTTP_ACCEPT' => 'application/json' }
    last_response
  end

  def receipt_in(org, value)
    receipt, = Onetime::Receipt.spawn_pair(customer.objid, 3600, value, org_id: org&.objid)
    customer.add_receipt(receipt)
    receipt
  end

  context 'on the domain of one organization of an account that has another' do
    before { sign_in_on(tenant_domain.display_domain) }

    it 'selects the organization that owns the domain, whatever the request names', :aggregate_failures do
      header 'O-Organization-ID', own_org.objid
      expect(get_json('/bootstrap/me').status).to eq(200)
      expect(json_response.dig('organization', 'extid')).to eq(tenant_org.extid)
      expect(json_response['custom_domains']).to eq([tenant_domain.display_domain])
    end

    it 'lists only that organization', :aggregate_failures do
      expect(get_json('/api/organizations/').status).to eq(200), last_response.body
      expect(json_response['records'].map { |r| r['extid'] }).to eq([tenant_org.extid])

      expect(get_json('/api/account/permissions').status).to eq(200), last_response.body
      expect(json_response['organizations'].map { |r| r['extid'] }).to eq([tenant_org.extid])
    end

    it 'answers the other organization and its domain as not found', :aggregate_failures do
      expect(get_json("/api/organizations/#{tenant_org.extid}").status).to eq(200), last_response.body
      expect(get_json("/api/organizations/#{own_org.extid}").status).to eq(404), last_response.body
      expect(get_json("/api/organizations/#{own_org.extid}/members").status).to eq(404), last_response.body
      expect(get_json("/api/account/permissions?resource_type=organization&resource_id=#{own_org.extid}").status).to eq(404)
      expect(get_json("/api/account/permissions?resource_type=domain&resource_id=#{own_domain.extid}").status).to eq(404)
      expect(get_json("/api/domains/#{own_domain.extid}").status).to be_between(400, 499)
      expect(last_response.body).to include('Domain not found')
      expect(last_response.body).not_to include(own_domain.display_domain)
      expect(get_json("/api/domains/#{own_domain.extid}/brand").status).to eq(404), last_response.body
      expect(get_json("/api/domains/?org_id=#{own_org.extid}").status).to be_between(400, 499)
      expect(last_response.body).to include('Organization not found or access denied')
    end

    it 'does not switch to the other organization, create one or join one', :aggregate_failures do
      post_json '/api/account/update-organization-context', { organization_id: own_org.objid }
      expect(last_response.status).to be_between(400, 499), last_response.body
      expect(last_response.body).to include('Invalid organization')

      expect { post_json '/api/organizations/', { display_name: 'New here' } }
        .not_to(change { customer.organization_instances.to_a.size })
      expect(last_response.status).to eq(403), last_response.body

      third_owner = Onetime::Customer.create!(email: "reach-third-#{run_id}@example.com")
      third       = Onetime::Organization.create!("Third #{run_id}", third_owner)
      invitation  = Onetime::OrganizationMembership.create_invitation!(
        organization: third, email: customer.email, inviter: third_owner, role: 'member',
      )
      post_json "/api/invite/#{invitation.token}/accept", {}
      expect(last_response.status).to eq(403), last_response.body
      expect(third.member?(customer)).to be(false)
    end

    it 'lists only the receipts filed in that organization', :aggregate_failures do
      here      = receipt_in(tenant_org, 'here')
      elsewhere = receipt_in(own_org, 'elsewhere')
      unfiled   = receipt_in(nil, 'unfiled')

      expect(get_json('/api/v3/receipt/recent').status).to eq(200), last_response.body
      expect(json_response['records'].map { |r| r['identifier'] }).to eq([here.identifier])
      [elsewhere, unfiled].each do |receipt|
        expect(last_response.body).not_to include(receipt.identifier)
        expect(last_response.body).not_to include(receipt.secret_identifier)
      end
    end

    it 'shares only through the domains of that organization', :aggregate_failures do
      expect { post_json '/api/v3/secret/conceal', { secret: { secret: 'x', ttl: 300, share_domain: own_domain.display_domain } } }
        .not_to(change { Onetime::Secret.instances.size })
      expect(last_response.status).to eq(403), last_response.body

      post_json '/api/v3/secret/conceal', { secret: { secret: 'x', ttl: 300, share_domain: tenant_domain.display_domain } }
      expect(last_response.status).to eq(200), last_response.body
    end

    it 'neither shows nor replaces the API key', :aggregate_failures do
      key = customer.apitoken
      expect(get_json('/api/account/').status).to eq(200), last_response.body
      expect(last_response.body).not_to include(key)

      post_json '/api/account/apitoken', {}
      expect(last_response.status).to eq(403), last_response.body
      expect(Onetime::Customer.load(customer.objid).apitoken?(key)).to be(true)
    end

    it 'issues no bearer token, and issues one to an API key', :aggregate_failures do
      allow(Onetime.auth_config).to receive(:paseto_enabled?).and_return(true)
      post_json '/api/v3/token', {}
      expect(last_response.status).to eq(403), last_response.body
      expect(last_response.body).to include('main site')

      clear_cookies
      basic_authorize customer.email, customer.apitoken
      post_json '/api/v3/token', {}
      expect(last_response.status).to eq(200), last_response.body
    end

    it 'refuses the other operations on the whole account', :aggregate_failures do
      post_json '/api/account/change-password', { password: password, newpassword: 'Changed-Pass1234!', 'password-confirm': 'Changed-Pass1234!' }
      expect(last_response.status).to eq(403), last_response.body
      post_json '/api/account/change-email', { password: password, new_email: "new-#{run_id}@example.com" }
      expect(last_response.status).to eq(403), last_response.body
      post_json '/api/account/resend-email-change-confirmation', {}
      expect(last_response.status).to eq(403), last_response.body
      post_json '/api/account/update-default-organization', { organization_id: tenant_org.objid }
      expect(last_response.status).to eq(403), last_response.body
      post_json '/api/account/destroy', { confirmation: password }
      expect(last_response.status).to eq(403), last_response.body

      stored = Onetime::Customer.load(customer.objid)
      expect(stored.passphrase?(password)).to be(true)
      expect(stored.pending_email_change.value.to_s).to eq('')
      expect(stored.default_org_id.to_s).to eq('')
    end
  end

  # The invitation lets the account sign in there (Onetime::DomainSigninMembership).
  context 'on a domain of an organization that has only invited the account' do
    it 'reaches no organization and creates none', :aggregate_failures do
      stranger = Onetime::Organization.create!("Stranger #{run_id}", tenant_owner)
      Onetime::OrganizationMembership.create_invitation!(
        organization: stranger, email: customer.email, inviter: tenant_owner, role: 'member',
      )
      sign_in_on(serve_domain(stranger).display_domain)

      expect(get_json('/api/organizations/').status).to eq(200), last_response.body
      expect(json_response['records']).to eq([])
      before = customer.organization_instances.to_a.map(&:objid)
      expect(get_json('/api/v3/receipt/recent').status).to be_between(400, 499), last_response.body
      expect(customer.organization_instances.to_a.map(&:objid)).to match_array(before)
    end
  end

  context 'on the domain that the account was created on' do
    before do
      customer.signup_domain_id = tenant_domain.identifier
      customer.save
      sign_in_on(tenant_domain.display_domain)
    end

    it 'allows the operations on the whole account, and still reaches one organization', :aggregate_failures do
      expect(get_json('/api/account/').status).to eq(200)
      expect(last_response.body).to include(customer.apitoken)
      post_json '/api/account/apitoken', {}
      expect(last_response.status).to eq(200), last_response.body
      expect(get_json("/api/organizations/#{own_org.extid}").status).to eq(404), last_response.body
    end
  end

  context 'on the canonical host' do
    before { sign_in_on('canonical.example.com') }

    it 'reaches every organization of the account and the operations on it', :aggregate_failures do
      expect(get_json('/api/organizations/').status).to eq(200)
      expect(json_response['records'].map { |r| r['extid'] }).to contain_exactly(own_org.extid, tenant_org.extid)
      expect(get_json("/api/domains/#{own_domain.extid}").status).to eq(200), last_response.body
      receipt = receipt_in(own_org, 'canonical')
      expect(get_json('/api/v3/receipt/recent').status).to eq(200), last_response.body
      expect(last_response.body).to include(receipt.identifier)
      post_json '/api/account/apitoken', {}
      expect(last_response.status).to eq(200), last_response.body
    end
  end

  it 'does not limit an API key, which belongs to the account (ADR-055)', :aggregate_failures do
    header 'Host', tenant_domain.display_domain
    basic_authorize customer.email, customer.apitoken
    receipt = receipt_in(own_org, 'by key')

    header 'O-Organization-ID', own_org.objid
    expect(get_json('/api/v2/receipt/recent').status).to eq(200), last_response.body
    expect(last_response.body).to include(receipt.identifier)
    expect(get_json('/api/account/').status).to eq(200)
    expect(last_response.body).to include(customer.apitoken)
  end
end
