# apps/web/auth/spec/integration/full/domain_membership_signin_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration (full mode)
# =============================================================================
#
# Membership decides who signs in on a custom domain (ADR-055, #4138).
#
# before_login (config/hooks/login.rb) asks Onetime::DomainSigninMembership
# once the credential is accepted. On a custom domain that has sign-in turned
# on, an account signs in only as an active member of the domain's
# organization with access to that domain, or with an open invitation from
# it. An account that signed up on the domain is made a member, with access
# to that domain alone, at its first sign-in.
#
# Drives POST /auth/login through the mounted application, so the domain
# comes from the Host header and DomainStrategy's classification. The rule
# itself, without HTTP, is in spec/unit/onetime/domain_signin_membership_spec.rb.
#
# Run with full-sqlite or full-pg-agnostic.
# =============================================================================

require_relative '../../spec_helper'

RSpec.describe 'membership decides sign-in on a custom domain (ADR-055, #4138)', type: :integration do
  include_context 'domains enabled'

  let(:run_id) { SecureRandom.hex(6) }
  let(:password) { AuthTestConstants::TEST_PASSWORD }
  let(:fixtures) { [] }

  # spec_helper.rb empties the auth database after every example.
  after do
    fixtures.reverse_each do |record|
      record.destroy! if record.respond_to?(:exists?) && record.exists?
    rescue StandardError => ex
      warn "[domain_membership_signin spec] cleanup failed: #{ex.class}: #{ex.message}"
    end
  end

  def new_customer(label)
    email = "#{label}-#{run_id}@integration-test.example.com"
    seed_account_with_password(email)
    Onetime::Customer.find_by_email(email).tap { |cust| fixtures << cust }
  end

  def new_organization(label, owner)
    Onetime::Organization.create!("#{label} #{run_id}", owner, "contact-#{label}-#{run_id}@test.local")
      .tap { |org| fixtures << org }
  end

  # A custom domain that has opted in to sign-in (off by default, ADR-024).
  def new_domain(label, organization)
    host            = "#{label}-#{run_id}.example.com"
    domain          = Onetime::CustomDomain.new(display_domain: host, org_id: organization.org_id)
    # Auth::PublicHost puts only a domain whose ownership is proven in an email.
    domain.verified = true
    domain.save
    Onetime::CustomDomain.display_domain_index.put(host, domain.domainid)
    fixtures << domain
    fixtures << Onetime::CustomDomain::SigninConfig.create!(
      domain_id: domain.identifier, enabled: true, signin_enabled: true, sso_enabled: false,
    )
    domain
  end

  def sign_in_on(host, customer)
    header 'Host', host
    csrf_json_post('/auth/login', { login: customer.email, password: password })
  end

  def membership_of(customer, org = organization)
    Onetime::OrganizationMembership.find_by_org_customer(org.objid, customer.objid)
  end

  let(:owner) { new_customer('owner') }
  let(:organization) { new_organization('Membership Org', owner) }
  let(:domain) { new_domain('members', organization) }
  let(:sibling) { new_domain('sibling', organization) }

  describe 'an account that is not a member' do
    let(:stranger) { new_customer('stranger') }

    it 'is refused on the custom domain with a reason', :aggregate_failures do
      response = sign_in_on(domain.display_domain, stranger)

      expect(response.status).to eq(403)
      body = JSON.parse(response.body)
      expect(body['error']).to eq(Auth::Config::Hooks::Login::NOT_A_DOMAIN_MEMBER)
      expect(body['reason']).to eq('not_a_domain_member')
      expect(body['success']).to be_nil
      expect(membership_of(stranger)).to be_nil
    end

    it 'gets no session on the custom domain' do
      sign_in_on(domain.display_domain, stranger)

      header 'Host', domain.display_domain
      json_get('/auth/account')
      expect(last_response.status).not_to eq(200)
    end

    it 'still signs in on the canonical host' do
      response = sign_in_on(canonical_host, stranger)

      expect(response.status).to eq(200), response.body[0, 300]
    end

    it 'gets the same answer as any account for a wrong password' do
      header 'Host', domain.display_domain
      response = csrf_json_post('/auth/login', { login: stranger.email, password: 'not-the-password-1!' })

      expect(response.status).to eq(401)
    end
  end

  describe 'members of the organization' do
    it 'lets the owner sign in, who signed up on the canonical host' do
      response = sign_in_on(domain.display_domain, owner)

      expect(response.status).to eq(200), response.body[0, 300]
    end

    it 'lets a member of the whole organization sign in' do
      member = new_customer('member')
      Onetime::OrganizationMembership.ensure_membership(organization, member, role: 'member')

      expect(sign_in_on(domain.display_domain, member).status).to eq(200)
    end

    it 'keeps a member whose access is limited to one domain off a sibling domain', :aggregate_failures do
      member = new_customer('scoped')
      Onetime::OrganizationMembership.ensure_membership(
        organization, member, role: 'member', domain_scope_id: domain.objid
      )

      expect(sign_in_on(domain.display_domain, member).status).to eq(200)

      clear_cookies
      expect(sign_in_on(sibling.display_domain, member).status).to eq(403)
    end

    it 'lets a legacy member sign in who has no membership record' do
      member = new_customer('legacy')
      Onetime::OrganizationMembership.ensure_membership(organization, member, role: 'member')
      membership_of(member).delete!
      expect(organization.member?(member)).to be(true)

      expect(sign_in_on(domain.display_domain, member).status).to eq(200)
    end
  end

  # The alert named the canonical host for every sign-in. It names the host
  # the sign-in was made on, when the account is a member there.
  describe 'the new sign-in alert email' do
    before { allow(Onetime::Jobs::Publisher).to receive(:enqueue_email).and_call_original }

    def alert_data
      alert = nil
      expect(Onetime::Jobs::Publisher).to have_received(:enqueue_email).with(:new_login_alert, anything, anything) do |_, data, _|
        alert = data
      end
      alert
    end

    it 'names the custom domain for a sign-in there', :aggregate_failures do
      expect(sign_in_on(domain.display_domain, owner).status).to eq(200)

      expect(alert_data[:display_domain]).to eq(domain.display_domain)
      expect(URI.parse(alert_data[:baseuri]).host).to eq(domain.display_domain)
    end

    it 'names the canonical host for a sign-in there', :aggregate_failures do
      expect(sign_in_on(canonical_host, owner).status).to eq(200)

      expect(alert_data[:display_domain]).to eq(canonical_host)
      expect(URI.parse(alert_data[:baseuri]).host).to eq(canonical_host)
    end
  end

  describe 'invitations' do
    let(:invitee) { new_customer('invitee') }

    def invite(customer, org = organization)
      Onetime::OrganizationMembership.create_invitation!(
        organization: org, email: customer.email, inviter: org.owner, role: 'member',
      )
    end

    it 'lets an invited account sign in to accept, and does not accept for it', :aggregate_failures do
      invitation = invite(invitee)

      expect(sign_in_on(domain.display_domain, invitee).status).to eq(200)
      expect(organization.member?(invitee)).to be(false)
    ensure
      invitation&.destroy_with_index_cleanup!
    end

    it 'refuses an account whose invitation has expired' do
      invitation            = invite(invitee)
      invitation.invited_at = Familia.now.to_f - Onetime::OrganizationMembership::INVITATION_TTL_SECONDS - 60
      invitation.save

      expect(sign_in_on(domain.display_domain, invitee).status).to eq(403)
    ensure
      invitation&.destroy_with_index_cleanup!
    end

    it 'refuses an account whose invitation is from another organization' do
      other_org  = new_organization('Other Org', new_customer('other-owner'))
      invitation = invite(invitee, other_org)

      expect(sign_in_on(domain.display_domain, invitee).status).to eq(403)
    ensure
      invitation&.destroy_with_index_cleanup!
    end
  end

  describe 'an account that signed up on the domain' do
    let(:signup) do
      new_customer('signup').tap do |cust|
        cust.provisioning_origin = 'domain_signup'
        cust.signup_domain_id    = domain.identifier
        cust.save
      end
    end
    let(:signup_open) { true }

    before do
      fixtures << Onetime::CustomDomain::SignupConfig.create!(
        domain_id: domain.identifier, enabled: true, signup_enabled: signup_open,
      )
    end

    context 'when the owner turned sign-up off after the sign-up' do
      let(:signup_open) { false }

      it 'is refused and not joined', :aggregate_failures do
        expect(sign_in_on(domain.display_domain, signup).status).to eq(403)
        expect(organization.member?(signup)).to be(false)
        expect(Onetime::Customer.load(signup.objid).domain_signup_joined_at.to_s).to be_empty
      end
    end

    it 'keeps an open invitation instead of the join', :aggregate_failures do
      invitation = Onetime::OrganizationMembership.create_invitation!(
        organization: organization, email: signup.email, inviter: organization.owner, role: 'admin',
      )

      expect(sign_in_on(domain.display_domain, signup).status).to eq(200)
      expect(organization.member?(signup)).to be(false)
      expect(Onetime::Customer.load(signup.objid).domain_signup_joined_at.to_s).to be_empty
    ensure
      invitation&.destroy_with_index_cleanup!
    end

    it 'becomes a member with access to that domain alone at its first sign-in', :aggregate_failures do
      expect(sign_in_on(domain.display_domain, signup).status).to eq(200)

      membership = membership_of(signup)
      expect(membership).not_to be_nil
      expect(membership.active?).to be(true)
      expect(membership.role).to eq('member')
      expect(membership.domain_scope_id).to eq(domain.objid)
      expect(membership.provisioning_source).to eq('domain_signup')
      expect(membership.can_access_domain?(sibling)).to be(false)
      expect(Onetime::Customer.load(signup.objid).domain_signup_joined_at.to_i).to be > 0
    end

    it 'is not signed in on a sibling domain of the same organization' do
      expect(sign_in_on(sibling.display_domain, signup).status).to eq(403)
    end

    it 'is not joined again after the owner removed the member', :aggregate_failures do
      expect(sign_in_on(domain.display_domain, signup).status).to eq(200)
      organization.remove_members_instance(signup)
      expect(organization.member?(signup)).to be(false)

      clear_cookies
      expect(sign_in_on(domain.display_domain, signup).status).to eq(403)
      expect(organization.member?(signup)).to be(false)
    end

    it 'is not joined when the sign-up domain is recorded without the sign-up origin' do
      signup.provisioning_origin = 'canonical_signup'
      signup.save

      expect(sign_in_on(domain.display_domain, signup).status).to eq(403)
    end
  end

  describe 'a sign-up through the real route' do
    it 'joins the organization of the domain at the first sign-in there', :aggregate_failures do
      fixtures << Onetime::CustomDomain::SignupConfig.create!(
        domain_id: domain.identifier, enabled: true, signup_enabled: true,
      )
      email = "route-signup-#{run_id}@integration-test.example.com"

      header 'Host', domain.display_domain
      created  = csrf_json_post('/auth/create-account', { login: email, password: password })
      expect(created.status).to eq(200), created.body[0, 300]
      customer = Onetime::Customer.find_by_email(email)
      fixtures << customer
      expect(organization.member?(customer)).to be(false)

      # The lane has no verify-account step to pass through a mailbox, so
      # open the account as the emailed link would.
      auth_db[:accounts].where(email: email).update(status_id: AuthTestConstants::STATUS_VERIFIED)

      clear_cookies
      expect(sign_in_on(domain.display_domain, customer).status).to eq(200)
      expect(membership_of(customer)&.domain_scope_id).to eq(domain.objid)
    end
  end
end
