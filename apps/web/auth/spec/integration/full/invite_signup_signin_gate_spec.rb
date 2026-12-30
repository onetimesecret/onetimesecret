# apps/web/auth/spec/integration/full/invite_signup_signin_gate_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration — the sign-in opt-in (ADR-024) on the invitation
# signup endpoint, over HTTP in full mode (ADR-034#invite-signup-is-gated)
# =============================================================================
#
# POST /api/invite/:token/signup creates a password account and a session. It
# creates the account through a Rodauth internal request, which
# Auth::SigninGate skips, so the endpoint asks the gate itself. Before it did,
# a custom domain whose sign-in is off answered 404 to POST /auth/login and
# still created an account and a session here.
#
# GET /api/invite/:token reports the same answer as `signin_allowed`.
#
# signin_gate_enforcement_spec.rb in this directory covers the Rodauth routes.
#
# REQUIREMENTS: Valkey, AUTH_DATABASE_URL and AUTHENTICATION_MODE=full, as the
# full lanes set them.
#
# RUN:
#   tests/lanes/run full-sqlite --only \
#     apps/web/auth/spec/integration/full/invite_signup_signin_gate_spec.rb
#
# =============================================================================

require_relative '../../spec_helper'

RSpec.describe 'Invitation signup on a host with sign-in off (ADR-024)', type: :integration do
  # With the domains feature off, every request classifies as canonical and the
  # per-domain setting is never read.
  include_context 'domains enabled'

  before(:all) { boot_onetime_app }

  let(:run_id) { SecureRandom.hex(6) }
  let(:password) { 'TestPassword123!' }
  let(:invited_email) { "invitee-#{run_id}@corp.example.com" }
  let(:fixtures) { [] }

  # An organization with its owner.
  def build_organization(label)
    owner = Onetime::Customer.create!(email: "owner-#{label}-#{run_id}@corp.example.com", role: 'customer')
    org   = Onetime::Organization.create!("Invite gate #{label} #{run_id}", owner, owner.email, is_default: true)
    fixtures << [:org, org, owner]
    [org, owner]
  end

  # signin: nil leaves the domain without a SigninConfig, the default state.
  # restrict_to is never set, so on a domain with a config the restrict_to gate
  # lets the request through and a 404 can only come from the sign-in opt-in.
  def build_host(org, signin: nil, signup: nil)
    host   = "invite-gate-#{SecureRandom.hex(4)}-#{run_id}.example.com"
    domain = Onetime::CustomDomain.new(display_domain: host, org_id: org.org_id)
    domain.save
    Onetime::CustomDomain.display_domain_index.put(host, domain.domainid)
    fixtures << [:domain, domain, host]

    unless signin.nil?
      Onetime::CustomDomain::SigninConfig.create!(
        domain_id: domain.identifier,
        enabled: true,
        signin_enabled: signin,
        sso_enabled: false,
      )
    end

    unless signup.nil?
      Onetime::CustomDomain::SignupConfig.create!(
        domain_id: domain.identifier,
        enabled: true,
        signup_enabled: signup,
      )
    end

    host
  end

  def invite(org, owner, email: invited_email)
    Onetime::OrganizationMembership.create_invitation!(
      organization: org,
      email: email,
      inviter: owner,
      role: 'member',
    ).tap { |invitation| fixtures << [:invitation, invitation] }
  end

  after do
    Onetime::Customer.find_by_email(invited_email)&.destroy!

    # Newest first: an invitation before its organization, a domain before its
    # owner.
    fixtures.reverse_each do |kind, record, other|
      case kind
      when :invitation
        record.destroy_with_index_cleanup!
      when :domain
        Onetime::CustomDomain::SigninConfig.delete_for_domain!(record.identifier)
        Onetime::CustomDomain::SignupConfig.delete_for_domain!(record.identifier)
        Onetime::CustomDomain.display_domain_index.remove(other)
        record.destroy!
      when :org
        record.destroy!
        other.destroy!
      end
    rescue StandardError => ex
      warn "[invite signin gate spec] cleanup failed for #{kind}: #{ex.message}"
    end
  end

  def show_on(host, token)
    header 'Host', host
    json_get("/api/invite/#{token}")
    expect(last_response.status).to eq(200), last_response.body
    json_body['record']
  end

  def signup_on(host, token)
    header 'Host', host
    csrf_json_post("/api/invite/#{token}/signup", password: password)
  end

  # The status and body without request_id, the per-request correlation value.
  def answer(response)
    [response.status, JSON.parse(response.body).except('request_id')]
  end

  def expect_nothing_created(token)
    expect(auth_db[:accounts].where(email: invited_email).count).to eq(0)
    expect(Onetime::Customer.email_exists?(invited_email)).to be(false)
    expect(Onetime::OrganizationMembership.find_by_token(token)&.pending?).to be(true)
  end

  def expect_signed_up(response, token)
    expect(response.status).to eq(200), response.body
    expect(JSON.parse(response.body).dig('record', 'auto_login')).to be(true)
    expect(auth_db[:accounts].where(email: invited_email).count).to eq(1)
    # Signup leaves the invitation for the explicit accept.
    expect(Onetime::OrganizationMembership.find_by_token(token)&.pending?).to be(true)
  end

  shared_examples 'a host that refuses invitation signup' do
    it 'answers 404 and creates nothing', :aggregate_failures do
      token    = invitation.token
      response = signup_on(host, token)

      expect(response.status).to eq(404), response.body
      expect(last_request.env['onetime.display_domain']).to eq(host)
      expect_nothing_created(token)
    end

    it 'leaves the visitor signed out', :aggregate_failures do
      signup_on(host, invitation.token)

      expect(last_request.env['rack.session'].to_h).not_to include('authenticated', 'account_id')
    end

    it 'reports sign-in as off to the invitation page', :aggregate_failures do
      record = show_on(host, invitation.token)

      expect(record['signin_allowed']).to be(false)
      expect(Array(record['auth_methods']).map { |entry| entry['type'] })
        .not_to include('password', 'magic_link')
    end

    it 'answers a real token as it answers one that does not exist' do
      real    = answer(signup_on(host, invitation.token))
      unknown = answer(signup_on(host, SecureRandom.hex(24)))

      expect(real).to eq(unknown)
    end
  end

  describe 'a custom domain' do
    let(:org_and_owner) { build_organization('host') }
    let(:invitation) { invite(*org_and_owner) }

    context 'with no sign-in config' do
      let(:host) { build_host(org_and_owner.first) }

      it_behaves_like 'a host that refuses invitation signup'
    end

    context 'with sign-in off' do
      let(:host) { build_host(org_and_owner.first, signin: false) }

      it_behaves_like 'a host that refuses invitation signup'

      # The two gates answer with the same status, so state which one fired.
      it 'is refused by the sign-in opt-in, not by restrict_to', :aggregate_failures do
        allow(Auth::Logging).to receive(:log_auth_event).and_call_original
        token = invitation.token

        expect(show_on(host, token).dig('effective_restrict_to', 'state')).to eq('unrestricted')
        signup_on(host, token)

        expect(Auth::Logging).to have_received(:log_auth_event)
          .with(:signin_gate_route_rejected, hash_including(route: :invite_signup, axis: :signin, host: host))
          .once
      end

      it 'gives the answer that password sign-in gives there' do
        header 'Host', host
        csrf_json_post('/auth/login', login: invited_email, password: password)

        expect(last_response.status).to eq(404)
        expect(signup_on(host, invitation.token).status).to eq(404)
      end

      # The gate is on signup alone.
      it 'still lets the invitee decline', :aggregate_failures do
        token = invitation.token
        header 'Host', host
        csrf_json_post("/api/invite/#{token}/decline")

        expect(last_response.status).to eq(200), last_response.body
        expect(json_body['declined']).to be(true)
      end
    end

    # The endpoint answers for the host, whichever organization invited.
    context "with sign-in off, for another organization's invitation" do
      let(:host) { build_host(org_and_owner.first, signin: false) }
      let(:invitation) { invite(*build_organization('other')) }

      it_behaves_like 'a host that refuses invitation signup'
    end

    context 'with sign-in on' do
      let(:host) { build_host(org_and_owner.first, signin: true) }

      it 'signs the invitee up and reports sign-in as on', :aggregate_failures do
        token  = invitation.token
        record = show_on(host, token)

        expect(record['signin_allowed']).to be(true)
        expect(record['auth_methods'].map { |entry| entry['type'] }).to include('password')
        expect_signed_up(signup_on(host, token), token)
      end
    end

    # ADR-055: a session on a custom domain is for a member of the domain's
    # organization. An invitation from another organization does not make
    # the account one.
    context "with sign-in on, for another organization's invitation" do
      let(:host) { build_host(org_and_owner.first, signin: true) }
      let(:invitation) { invite(*build_organization('other')) }

      it 'answers 404, creates nothing and leaves the visitor signed out', :aggregate_failures do
        token    = invitation.token
        response = signup_on(host, token)

        expect(response.status).to eq(404), response.body
        expect_nothing_created(token)
        expect(last_request.env['rack.session'].to_h).not_to include('authenticated', 'account_id')
      end

      it 'answers the token as it answers one that does not exist' do
        real    = answer(signup_on(host, invitation.token))
        unknown = answer(signup_on(host, SecureRandom.hex(24)))

        expect(real).to eq(unknown)
      end

      it 'still signs the invitee up on the main site' do
        token = invitation.token

        expect_signed_up(signup_on(canonical_host, token), token)
      end
    end

    # An invitation works where self-registration is closed.
    context 'with sign-in on and self-registration off' do
      let(:host) { build_host(org_and_owner.first, signin: true, signup: false) }

      it 'signs the invitee up' do
        token = invitation.token

        expect_signed_up(signup_on(host, token), token)
      end
    end
  end

  describe 'the canonical host' do
    let(:host) { canonical_host }
    let(:invitation) { invite(*build_organization('canonical')) }

    it 'signs the invitee up when sign-in is on', :aggregate_failures do
      token = invitation.token

      expect(Onetime::CustomDomain::SigninConfig.global_signin_enabled).to be(true)
      expect(show_on(host, token)['signin_allowed']).to be(true)
      expect_signed_up(signup_on(host, token), token)
    end

    context 'with AUTH_SIGNIN=false' do
      before do
        allow(Onetime::CustomDomain::SigninConfig).to receive(:global_signin_enabled).and_return(false)
      end

      it_behaves_like 'a host that refuses invitation signup'
    end
  end
end
