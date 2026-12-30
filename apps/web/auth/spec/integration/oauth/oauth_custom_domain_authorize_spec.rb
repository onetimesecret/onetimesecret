# apps/web/auth/spec/integration/oauth/oauth_custom_domain_authorize_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration
# =============================================================================
#
# A session on a custom domain gives no relying party access to the account,
# unless the account was created on that domain (Auth::AccountWideRoutes).
#
# RUN:
#   tests/lanes/run full-sqlite --only apps/web/auth/spec/integration/oauth/oauth_custom_domain_authorize_spec.rb
# =============================================================================

require_relative 'oauth_helper'

require 'base64'
require 'nokogiri'

RSpec.describe 'OAuth authorize on a custom domain', :sqlite_database, type: :integration do
  include_context 'domains enabled'

  let(:run_id) { SecureRandom.hex(6) }
  let(:email) { unique_test_email('oauth-tenant') }
  let!(:account_id) { seed_account_with_password(email) }
  let(:customer) { Onetime::Customer.find_by_extid(auth_db[:accounts].where(id: account_id).get(:external_id)) }
  let(:tenant) do
    org    = Onetime::Organization.create!("OAuth #{run_id}", customer, "oauth-#{run_id}@test.local")
    host   = "oauth-#{run_id}.example.com"
    domain = Onetime::CustomDomain.new(display_domain: host, org_id: org.objid)
    domain.save
    Onetime::CustomDomain.display_domain_index.put(host, domain.identifier)
    Onetime::CustomDomain::SigninConfig.create!(domain_id: domain.identifier, enabled: true, signin_enabled: true)
    domain
  end
  let(:authorize_params) do
    {
      client_id: 'onetimesecret-sp-dev',
      redirect_uri: 'http://localhost:3000/auth/sso/local/callback',
      response_type: 'code',
      scope: 'openid email',
      state: 'teststate',
      code_challenge: Base64.urlsafe_encode64(Digest::SHA256.digest('verifier' * 8), padding: false),
      code_challenge_method: 'S256',
    }
  end

  before(:all) { boot_onetime_app }
  before { ensure_dev_oauth_client! }

  def authorize_on(host)
    header 'Host', host
    csrf_login(email)
    expect(last_response.status).to eq(200), last_response.body
    clear_body_headers
    header 'Accept', 'text/html'
    get '/auth/authorize', authorize_params
    last_response
  end

  it 'refuses the form', :aggregate_failures do
    expect(authorize_on(tenant.display_domain).status).to eq(403)
    expect(last_response.body).to include('main site')
  end

  # The form is opened while the account counts as created on the domain, so
  # that its token is valid and only the rule under test can refuse the post.
  it 'refuses the grant', :aggregate_failures do
    customer.signup_domain_id!(tenant.identifier)
    authorize_on(tenant.display_domain)
    form   = Nokogiri::HTML(last_response.body).at_css('#authorize-form')
    fields = form.css('input[name]').map { |input| [input['name'], input['value']] }
    customer.signup_domain_id!('')

    header 'Origin', "http://#{tenant.display_domain}"
    post form['action'], URI.encode_www_form(fields), 'CONTENT_TYPE' => 'application/x-www-form-urlencoded'
    expect(last_response.status).to eq(403), last_response.body[0, 300]
    expect(last_response.body).to include('main site')
    expect(auth_db[:oauth_grants].where(account_id: account_id).count).to eq(0)
  end

  it 'shows the form to an account that was created on the domain' do
    customer.signup_domain_id!(tenant.identifier)
    expect(authorize_on(tenant.display_domain).status).to eq(200)
  end

  it 'shows the form on the canonical host' do
    expect(authorize_on(canonical_host).status).to eq(200)
  end
end
