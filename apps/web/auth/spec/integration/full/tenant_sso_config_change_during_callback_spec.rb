# apps/web/auth/spec/integration/full/tenant_sso_config_change_during_callback_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration (full mode)
# =============================================================================
#
# The callback of a tenant sign-in loads the domain's SSO configuration, talks
# to the identity provider with it, and only then signs the person in. The
# provider decides how long its answer takes. A configuration that was
# disabled, replaced or deleted in that time must not sign anybody in, or make
# anybody a member of the organization.
#
# Driven through the real callback. The change is made right after
# omniauth_setup has injected the configuration, which is where the request to
# the provider follows. Run with full-sqlite or full-pg-agnostic.
# =============================================================================

require_relative '../../spec_helper'
require_relative '../../support/oauth_flow_helper'

RSpec.describe 'Tenant SSO configuration that changes during the callback', :oauth_flow, type: :integration do
  include Rack::Test::Methods
  include_context 'domains enabled'

  before(:all) { boot_onetime_app }

  let(:run_id) { SecureRandom.hex(6) }
  let(:host) { "change-#{run_id}.tenant.example.com" }
  let(:email) { "person-#{run_id}@#{host}" }
  let(:accounts) { auth_db[:accounts] }
  let(:identities) { auth_db[:account_identities] }
  let!(:tenant) { setup_oauth_test_domain(host) }
  let(:domain_id) { tenant[:domain].identifier }
  let(:sso_configs) { Onetime::CustomDomain::SsoConfig }

  before do
    configure_allowed_domains(nil)
    allow(Auth::Logging).to receive(:log_auth_event).and_call_original
  end

  after do
    teardown_mock_auth
    Onetime::CustomDomain::SigninConfig.delete_for_domain!(domain_id)
    cleanup_oauth_test_fixtures
    clear_auth_database
  end

  # A copy of its own, as another process has it.
  def stored_config
    sso_configs.find_by_domain_id(domain_id)
  end

  def sso_sign_in
    setup_mock_auth(email: email, uid: "sub-#{run_id}")
    clear_body_headers
    header 'Host', host
    post '/auth/sso/oidc'
    expect(last_response.status).to eq(302), last_response.body
    clear_body_headers
    header 'Host', host
    post '/auth/sso/oidc/callback'
    expect(last_response.status).to eq(302), last_response.body
  end

  def while_the_provider_answers
    helpers = Auth::Config::Hooks::OmniAuthTenant
    allow(helpers).to receive(:inject_tenant_credentials).and_wrap_original do |original, config, request, rodauth|
      original.call(config, request, rodauth)
      yield if request.env['omniauth.strategy'].on_callback_path?
    end
  end

  def member?
    customer = Onetime::Customer.find_by_email(email)
    !customer.nil? && Onetime::Organization.load(tenant[:org].objid).member?(customer)
  end

  def last_failure_code
    Onetime::CustomDomain::SsoSigninOutcome.find_by_domain_id(domain_id)&.last_failure_code
  end

  def expect_refused(code, reason)
    expect(last_response.location.to_s).to end_with("/signin?auth_error=#{code}")
    expect(last_request.env['rack.session']['account_id']).to be_nil
    expect(accounts.where(email: email).count).to eq(0)
    expect(identities.where(uid: "sub-#{run_id}").count).to eq(0)
    expect(member?).to be(false)
    return unless reason

    expect(Auth::Logging).to have_received(:log_auth_event).with(
      :omniauth_tenant_config_not_current, hash_including(domain_id: domain_id, reason: reason)
    )
  end

  it 'signs a person in when nothing changed', :aggregate_failures do
    sso_sign_in

    expect(last_response.location.to_s).not_to include('auth_error=')
    expect(member?).to be(true)
  end

  it 'refuses the sign-in when the configuration was deleted', :aggregate_failures do
    while_the_provider_answers { sso_configs.delete_for_domain!(domain_id) }
    sso_sign_in

    expect_refused('sso_not_configured', :no_sso_config)
  end

  it 'refuses the sign-in when the configuration was disabled', :aggregate_failures do
    while_the_provider_answers { stored_config.disable! }
    sso_sign_in

    expect_refused('sso_not_configured', :sso_config_disabled)
    expect(last_failure_code).to eq('sso_not_configured')
  end

  it 'refuses the sign-in when the domain no longer permits SSO', :aggregate_failures do
    while_the_provider_answers do
      Onetime::CustomDomain::SigninConfig.create!(domain_id: domain_id, enabled: true, sso_enabled: false)
    end
    sso_sign_in

    expect_refused('sso_not_configured', :sso_not_permitted)
  end

  # Password sign-in is on as well, so SSO is not the only method of the domain.
  # When it is, the restrict_to gate ends the same callback earlier, with a 404.
  it 'refuses the sign-in when the domain is no longer verified', :aggregate_failures do
    Onetime::CustomDomain::SigninConfig.create!(domain_id: domain_id, enabled: true, signin_enabled: true, sso_enabled: true)
    while_the_provider_answers do
      domain          = Onetime::CustomDomain.find_by_identifier(domain_id)
      domain.verified = false
      domain.save
    end
    sso_sign_in

    expect_refused('sso_domain_unverified', nil)
  end

  it 'refuses the sign-in when another provider was configured', :aggregate_failures do
    while_the_provider_answers do
      config        = stored_config
      config.issuer = 'https://other-idp.example.com'
      config.save
    end
    sso_sign_in

    expect_refused('sso_failed', :sso_config_changed)
  end

  it 'refuses the sign-in when the configuration was deleted and created again', :aggregate_failures do
    while_the_provider_answers do
      sso_configs.delete_for_domain!(domain_id)
      sso_configs.create!(
        domain_id: domain_id, provider_type: 'oidc', issuer: OmniAuthTestHelper::MOCK_ISSUER,
        client_id: 'replacement', client_secret: 'replacement', enabled: true,
      )
    end
    sso_sign_in

    expect_refused('sso_failed', :sso_config_changed)
    expect(last_failure_code).to be_nil
  end

  it 'applies the allowed domains as they are now', :aggregate_failures do
    while_the_provider_answers do
      config                 = stored_config
      config.allowed_domains = ['elsewhere.example.com']
      config.save
    end
    sso_sign_in

    expect_refused('domain_not_allowed', nil)
  end

  it 'goes on when a setting changed that is no credential', :aggregate_failures do
    while_the_provider_answers do
      config              = stored_config
      config.display_name = 'Renamed'
      config.save
    end
    sso_sign_in

    expect(last_response.location.to_s).not_to include('auth_error=')
    expect(member?).to be(true)
  end

  it 'does not sign in a person who already has an account', :aggregate_failures do
    sso_sign_in
    expect(member?).to be(true)
    clear_cookies

    while_the_provider_answers { sso_configs.delete_for_domain!(domain_id) }
    sso_sign_in

    expect(last_response.location.to_s).to end_with('/signin?auth_error=sso_not_configured')
    expect(last_request.env['rack.session']['account_id']).to be_nil
  end

  # The account is created after the configuration was read again. The join
  # looks once more, and a new account without a membership is not kept.
  it 'keeps no account when the configuration is deleted just before the join', :aggregate_failures do
    helpers = Auth::Config::Hooks::OmniAuthTenant
    allow(helpers).to receive(:enforce_tenant_verified_email_domain!).and_wrap_original do |original, *args, **options|
      original.call(*args, **options)
      sso_configs.delete_for_domain!(domain_id)
    end
    sso_sign_in

    expect_refused('org_join_failed', nil)
  end

  # The account was created on the domain, so it still signs in there after it
  # was removed from the organization, and the sign-in makes it a member again.
  it 'gives a returning person no membership when the configuration is disabled just before the join', :aggregate_failures do
    sso_sign_in
    customer = Onetime::Customer.find_by_email(email)
    Onetime::OrganizationMembership.find_by_org_customer(tenant[:org].objid, customer.objid).destroy_with_index_cleanup!
    expect(member?).to be(false)
    clear_cookies

    joins = Auth::Operations::JoinDomainOrganization
    allow(joins).to receive(:new).and_wrap_original do |original, **options|
      stored_config.disable!
      original.call(**options)
    end
    sso_sign_in

    expect(joins).to have_received(:new)
    expect(member?).to be(false)
  end
end
