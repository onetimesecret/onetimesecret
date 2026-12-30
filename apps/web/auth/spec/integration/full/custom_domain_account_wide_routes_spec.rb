# apps/web/auth/spec/integration/full/custom_domain_account_wide_routes_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration (full mode)
# =============================================================================
#
# The Rodauth routes that change the whole account, on a custom domain
# (Auth::AccountWideRoutes): refused to a session there, unless the account was
# created on that domain. The Account API half of the rule, and what a session
# reaches otherwise, are in
# spec/integration/simple/custom_domain_session_reach_spec.rb.
#
# Run with full-sqlite or full-pg-agnostic.
# =============================================================================

require_relative '../../spec_helper'

RSpec.describe 'Account-wide auth routes on a custom domain', type: :integration do
  include_context 'domains enabled'

  let(:run_id) { SecureRandom.hex(6) }
  let(:email) { unique_test_email('account-wide') }
  let(:password) { AuthTestConstants::TEST_PASSWORD }
  let(:new_password) { 'Another-Pass-4567!' }
  let!(:account_id) { seed_account_with_password(email) }
  let(:customer) { Onetime::Customer.find_by_email(OT::Utils.normalize_email(email)) }
  let(:custom_domain) do
    owner  = Onetime::Customer.create!(email: "account-wide-owner-#{run_id}@test.local")
    org    = Onetime::Organization.create!("Account Wide #{run_id}", owner, "account-wide-#{run_id}@test.local")
    org.add_members_instance(customer, through_attrs: { role: 'member', status: 'active' }).materialize_for_role!
    host   = "account-wide-#{run_id}.example.com"
    domain = Onetime::CustomDomain.new(display_domain: host, org_id: org.objid)
    domain.save
    Onetime::CustomDomain.display_domain_index.put(host, domain.identifier)
    Onetime::CustomDomain::SigninConfig.create!(domain_id: domain.identifier, enabled: true, signin_enabled: true)
    domain
  end

  def sign_in_on(host)
    header 'Host', host
    response = csrf_json_post('/auth/login', { login: email, password: password })
    expect(response.status).to eq(200), response.body
  end

  def password_hash
    auth_db[:account_password_hashes].where(id: account_id).get(:password_hash)
  end

  def account_status
    auth_db[:accounts].where(id: account_id).get(:status_id)
  end

  it 'refuses a password change and an account closure, and changes nothing', :aggregate_failures do
    sign_in_on(custom_domain.display_domain)
    before = password_hash

    response = csrf_json_post('/auth/change-password', { password: password, 'new-password': new_password })
    expect(response.status).to eq(403), response.body
    expect(JSON.parse(response.body)['error']).to include('main site')

    response = csrf_json_post('/auth/close-account', { password: password })
    expect(response.status).to eq(403), response.body

    expect(password_hash).to eq(before)
    expect(account_status).to eq(AuthTestConstants::STATUS_VERIFIED)
  end

  it 'changes the password of an account that was created on the domain' do
    customer.signup_domain_id!(custom_domain.identifier)
    sign_in_on(custom_domain.display_domain)

    response = csrf_json_post('/auth/change-password', { password: password, 'new-password': new_password })
    expect(response.status).to eq(200), response.body
  end

  it 'changes the password on the canonical host' do
    sign_in_on(canonical_host)

    response = csrf_json_post('/auth/change-password', { password: password, 'new-password': new_password })
    expect(response.status).to eq(200), response.body
  end

  it 'answers 401 without a login, on a custom domain as elsewhere' do
    header 'Host', custom_domain.display_domain
    expect(csrf_json_post('/auth/change-password', { password: password, 'new-password': new_password }).status).to eq(401)
  end
end
