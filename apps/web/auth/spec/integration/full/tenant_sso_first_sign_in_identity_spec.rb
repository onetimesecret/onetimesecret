# apps/web/auth/spec/integration/full/tenant_sso_first_sign_in_identity_spec.rb
#
# frozen_string_literal: true

# The identity row that a first SSO sign-in through a custom domain writes.
#
# rodauth-omniauth 0.6.2 does not remember a lookup that found nothing, so a
# callback that creates an account looks the identity up a second time, after
# after_omniauth_create_account. By then the hook has consumed the validated
# domain id. The second lookup must still know that this is a tenant callback:
# rows stored without an issuer (before migration 008) belong to the platform
# surface and are never matched or changed from a custom domain.
#
# omniauth_issuer_scoped_identity_spec.rb covers the lookup function by itself.
# These examples go through the real callback.
#
# Run with full-sqlite or full-pg-agnostic (org SSO enabled, OIDC route
# registered).
require_relative '../../spec_helper'
require_relative '../../support/oauth_flow_helper'

RSpec.describe 'Identity row of a first tenant SSO sign-in', type: :integration do
  include Rack::Test::Methods
  include_context 'domains enabled'

  before(:all) { boot_onetime_app }

  let(:run_id) { SecureRandom.hex(6) }
  let(:host) { "first-#{run_id}.tenant.example.com" }
  let(:uid) { "sub-#{run_id}" }
  let(:email) { "member-#{run_id}@#{host}" }
  let!(:tenant) { setup_oauth_test_domain(host) }
  let(:identities) { auth_db[:account_identities].where(provider: 'oidc', uid: uid) }

  # An account of the platform surface, with an identity row from before the
  # issuer was recorded.
  let!(:platform_account_id) do
    auth_db[:accounts].insert(
      email: "platform-#{run_id}@example.org", status_id: AuthTestConstants::STATUS_VERIFIED,
    )
  end
  let!(:issuerless_row_id) do
    auth_db[:account_identities].insert(
      account_id: platform_account_id, provider: 'oidc', issuer: '', uid: uid,
    )
  end

  before { configure_allowed_domains(nil) }

  after do
    teardown_mock_auth
    customer = Onetime::Customer.find_by_email(email)
    if customer
      Onetime::OrganizationMembership.find_by_org_customer(tenant[:org].objid, customer.objid)&.destroy!
      customer.destroy!
    end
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
    expect(last_response.location.to_s).not_to include('auth_error=')
  end

  def signed_in_account_id
    last_request.env['rack.session']['account_id']
  end

  it 'writes a row of its own and leaves the row without an issuer unchanged' do
    tenant_sign_in

    created = auth_db[:accounts].where(email: email).first
    expect(created).not_to be_nil
    expect(signed_in_account_id).to eq(created[:id])

    expect(identities.where(id: issuerless_row_id).first)
      .to include(issuer: '', account_id: platform_account_id)
    expect(identities.exclude(id: issuerless_row_id).all)
      .to contain_exactly(include(issuer: tenant[:sso_config].issuer, account_id: created[:id]))
  end

  it 'opens the account of the first sign-in at the next one' do
    tenant_sign_in
    first = signed_in_account_id

    tenant_sign_in

    expect(first).not_to be_nil
    expect(signed_in_account_id).to eq(first)
    expect(signed_in_account_id).not_to eq(platform_account_id)
  end

  # The other side of the same check: on the platform surface the row is still
  # taken up and gets the issuer.
  it 'leaves the platform sign-in to the row without an issuer as it was' do
    enable_platform_fallback

    response = sso_callback(email: "platform-#{run_id}@example.org", uid: uid)

    expect(response.status).to eq(302), response.body
    expect(signed_in_account_id).to eq(platform_account_id)
    expect(identities.all).to contain_exactly(include(id: issuerless_row_id, account_id: platform_account_id))
    expect(identities.get(:issuer)).not_to eq('')
  end
end
