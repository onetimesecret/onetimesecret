# apps/web/auth/spec/integration/full/tenant_sso_linked_identity_membership_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration (full mode)
# =============================================================================
#
# An OIDC or Entra identity is stored with its issuer and not with the domain
# it was connected on. Domains of different organizations can use one issuer,
# so a sign-in through a custom domain's own provider can match an identity
# that was connected somewhere else. It signs in only for an account that is an
# active member of the domain's organization or was created on that domain
# (ADR-055, Onetime::DomainSigninMembership).
#
# Driven through the real callback. Run with full-sqlite or full-pg-agnostic.
# =============================================================================

require_relative '../../spec_helper'
require_relative '../../support/oauth_flow_helper'

RSpec.describe 'Linked identity of an account on a custom domain', :oauth_flow, type: :integration do
  include Rack::Test::Methods
  include_context 'domains enabled'

  before(:all) { boot_onetime_app }

  let(:run_id) { SecureRandom.hex(6) }
  let(:host) { "linked-#{run_id}.tenant.example.com" }
  let(:uid) { "sub-#{run_id}" }
  let(:email) { "person-#{run_id}@example.org" }
  let!(:tenant) { setup_oauth_test_domain(host) }
  let(:org) { tenant[:org] }
  let(:issuer) { tenant[:sso_config].issuer }
  let(:account) { auth_db[:accounts].where(email: email) }

  # An account with an identity of the same provider and issuer, connected
  # outside this domain.
  let!(:customer) do
    seed_account_with_password(email)
    auth_db[:account_identities].insert(
      account_id: account.get(:id), provider: 'oidc', issuer: issuer, uid: uid,
    )
    Onetime::Customer.find_by_email(email)
  end

  before do
    configure_allowed_domains(nil)
    allow(Auth::Logging).to receive(:log_auth_event).and_call_original
  end

  after do
    teardown_mock_auth
    Onetime::OrganizationMembership.find_by_org_customer(org.objid, customer.objid)&.destroy_with_index_cleanup!
    customer.destroy!
    cleanup_oauth_test_fixtures
    clear_auth_database
  end

  def tenant_sign_in
    clear_cookies
    setup_mock_auth(email: email, uid: uid)
    clear_body_headers
    header 'Host', host
    post '/auth/sso/oidc'
    expect(last_response.status).to eq(302), last_response.body
    clear_body_headers
    header 'Host', host
    post '/auth/sso/oidc/callback'
    expect(last_response.status).to eq(302), last_response.body
  end

  def signed_in_account_id
    last_request.env['rack.session']['account_id']
  end

  def expect_refused
    expect(last_response.location.to_s).to end_with('/signin?auth_error=sso_account_not_a_member')
    expect(signed_in_account_id).to be_nil
    expect(last_request.env['rack.session'][:validated_omniauth_domain_id]).to be_nil
    expect(org.member?(customer)).to be(false)
    expect(Onetime::OrganizationMembership.find_by_org_customer(org.objid, customer.objid)).to be_nil
    expect(Onetime::Customer.load(customer.objid).default_org_id.to_s).to eq(customer.default_org_id.to_s)
  end

  def expect_signed_in
    expect(last_response.location.to_s).not_to include('auth_error=')
    expect(signed_in_account_id).to eq(account.get(:id))
    expect(org.member?(customer)).to be(true)
  end

  it 'refuses an account that is not a member and was not created on the domain', :aggregate_failures do
    tenant_sign_in

    expect_refused
    expect(Auth::Logging).to have_received(:log_auth_event).with(
      :login_blocked_not_a_domain_member, hash_including(reason: :linked_identity_of_non_member)
    ).once
    outcome = Onetime::CustomDomain::SsoSigninOutcome.find_by_domain_id(tenant[:domain].identifier)
    expect(outcome&.last_failure_code).to eq('sso_account_not_a_member')
  end

  it 'refuses an account that was created on another domain', :aggregate_failures do
    customer.signup_domain_id = 'another-domain'
    customer.save

    tenant_sign_in

    expect_refused
  end

  # The gem opens an unverified account when the provider sends its address.
  it 'refuses before the account is verified', :aggregate_failures do
    account.update(status_id: AuthTestConstants::STATUS_UNVERIFIED)

    tenant_sign_in

    expect_refused
    expect(account.get(:status_id)).to eq(AuthTestConstants::STATUS_UNVERIFIED)
  end

  it 'refuses an account with an open invitation and leaves the invitation', :aggregate_failures do
    invitation = Onetime::OrganizationMembership.create_invitation!(
      organization: org, email: email, inviter: Onetime::Customer.load(org.owner_id), role: 'admin',
    )

    tenant_sign_in

    expect_refused
    expect(Onetime::OrganizationMembership.find_by_token(invitation.token)&.pending?).to be(true)
  ensure
    invitation&.destroy_with_index_cleanup!
  end

  # `domains.enabled: false` behind a proxy that rewrites the host: tenant SSO
  # finds its domain from the public host, and DomainStrategy names no domain.
  it 'refuses where DomainStrategy does not classify the host as custom', :aggregate_failures do
    allow_any_instance_of(Onetime::Middleware::DomainStrategy).to receive(:call) do |middleware, env|
      env['onetime.display_domain']  = host
      env['onetime.domain_strategy'] = :canonical
      middleware.instance_variable_get(:@app).call(env)
    end

    tenant_sign_in

    expect_refused
  end

  # The check reads the domain id that the callback validated, not the config.
  it "refuses when the domain's SSO config is not in the request any more", :aggregate_failures do
    allow_any_instance_of(Auth::Config).to receive(:account_from_omniauth_identity).and_wrap_original do |original|
      original.receiver.request.env.delete('onetime.tenant_sso_config')
      original.call
    end

    tenant_sign_in

    expect_refused
  end

  it 'refuses a member whose access is limited to a sibling domain', :aggregate_failures do
    Onetime::OrganizationMembership.ensure_membership(
      org, customer, role: 'member', domain_scope_id: 'sibling-domain'
    )

    tenant_sign_in

    expect(last_response.location.to_s).to end_with('/signin?auth_error=not_a_domain_member')
    expect(signed_in_account_id).to be_nil
  end

  it 'signs in a member of the organization' do
    Onetime::OrganizationMembership.ensure_membership(org, customer, role: 'member')

    tenant_sign_in

    expect_signed_in
  end

  it 'signs in an account that was created on the domain, and joins it' do
    customer.signup_domain_id = tenant[:domain].identifier
    customer.save

    tenant_sign_in

    expect_signed_in
  end
end
