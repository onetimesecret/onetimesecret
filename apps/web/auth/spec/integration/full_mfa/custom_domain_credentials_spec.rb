# apps/web/auth/spec/integration/full_mfa/custom_domain_credentials_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration (full Rack stack, MFA lane)
# =============================================================================
#
# Sign-in credentials and a session on a custom domain
# (Onetime::Session::OrganizationScope): a passkey registered there signs in on
# that domain only, and the second factor and linked identities of an account
# that was not created there are not changed there.
#
# RUN:
#   tests/lanes/run full-mfa --only \
#     apps/web/auth/spec/integration/full_mfa/custom_domain_credentials_spec.rb
# =============================================================================

require_relative '../../spec_helper'
require_relative '../../support/mfa_flow_helper'
require_relative '../../support/webauthn_flow_helper'

RSpec.describe 'Credentials and a session on a custom domain', :full_auth_mode, :shared_db_state, type: :integration do
  include MfaFlowHelper
  include WebauthnFlowHelper
  include_context 'domains enabled'

  let(:run_id) { SecureRandom.hex(6) }
  let(:email) { unique_test_email('tenant-credentials') }
  let(:password) { AuthTestConstants::TEST_PASSWORD }
  let!(:account_id) { seed_account_with_password(email) }
  let(:customer) { Onetime::Customer.find_by_extid(auth_db[:accounts].where(id: account_id).get(:external_id)) }
  let(:tenant) { serve_domain('one') }

  after { clear_auth_database }

  def serve_domain(label)
    owner  = Onetime::Customer.create!(email: "credentials-#{label}-#{run_id}@test.local")
    org    = Onetime::Organization.create!("Credentials #{label} #{run_id}", owner, "credentials-#{label}-#{run_id}@test.local")
    org.add_members_instance(customer, through_attrs: { role: 'member', status: 'active' }).materialize_for_role!
    host   = "credentials-#{label}-#{run_id}.example.com"
    domain = Onetime::CustomDomain.new(display_domain: host, org_id: org.objid)
    domain.save
    Onetime::CustomDomain.display_domain_index.put(host, domain.identifier)
    Onetime::CustomDomain::SigninConfig.create!(domain_id: domain.identifier, enabled: true, signin_enabled: true)
    domain
  end

  # The assertion a client that ignores the browser's RP ID rule can make: the
  # registered key, signing for the host it is sent to.
  def passkey_sign_in(host, passkey, authenticator)
    header 'Host', host
    csrf_json_post('/auth/webauthn-login', login: email)
    options = json_body
    client  = WebAuthn::FakeClient.new(passkey_origin(host), authenticator: authenticator)
    data    = authenticator.instance_variable_get(:@credentials)
    data[host] ||= data[passkey.rp_id]
    csrf_json_post(
      '/auth/webauthn-login',
      login: email,
      webauthn_auth: client.get(challenge: options.fetch('webauthn_auth_challenge'), rp_id: host, user_verified: true),
      webauthn_auth_challenge: options.fetch('webauthn_auth_challenge'),
      webauthn_auth_challenge_hmac: options.fetch('webauthn_auth_challenge_hmac'),
    )
    last_response
  end

  def register_on(host)
    authenticator = WebAuthn::FakeAuthenticator.new
    header 'Host', host
    passkey = register_passkey_as_sent(email: email, rp_id: host, origin: passkey_origin(host), authenticator: authenticator)
    [passkey, authenticator]
  end

  def sign_in_on(host)
    header 'Host', host
    csrf_json_post('/auth/login', login: email, password: password)
    expect(last_response.status).to eq(200), last_response.body
  end

  it 'signs in with a passkey only on the custom domain it was registered on', :aggregate_failures do
    passkey, authenticator = register_on(tenant.display_domain)

    [canonical_host, serve_domain('two').display_domain].each do |host|
      response = passkey_sign_in(host, passkey, authenticator)
      expect(response.status).to eq(401), "#{host}: #{response.status} #{response.body}"
      clear_cookies
    end

    expect(passkey_sign_in(tenant.display_domain, passkey, authenticator).status).to eq(200), last_response.body
  end

  it 'signs in with a passkey registered on the canonical host there' do
    passkey, authenticator = register_on(canonical_host)

    expect(passkey_sign_in(canonical_host, passkey, authenticator).status).to eq(200), last_response.body
  end

  it 'leaves the second factor and the linked identities as they are', :aggregate_failures do
    identity_id = auth_db[:account_identities].insert(account_id: account_id, provider: 'oidc', issuer: 'https://idp.test', uid: "uid-#{run_id}")
    sign_in_on(tenant.display_domain)

    %w[otp-setup otp-disable recovery-codes webauthn-remove].each do |route|
      csrf_json_post("/auth/#{route}", password: password)
      expect(last_response.status).to eq(403), "#{route}: #{last_response.status} #{last_response.body}"
    end

    token = fetch_csrf_token
    header 'X-CSRF-Token', token
    delete "/auth/identities/#{identity_id}"
    expect(last_response.status).to eq(403), last_response.body

    expect(auth_db[:account_identities].where(id: identity_id).count).to eq(1)
    expect(auth_db[:account_otp_keys].where(id: account_id).count).to eq(0)
  end

  # A first passkey becomes a second factor on every host.
  it 'adds no passkey to an account with no password to confirm it', :aggregate_failures do
    sign_in_on(tenant.display_domain)
    auth_db[:account_password_hashes].where(id: account_id).delete

    csrf_json_post('/auth/webauthn-setup', {})
    expect(last_response.status).to eq(403), last_response.body
    expect(auth_db[:account_recovery_codes].where(id: account_id).count).to eq(0)

    clear_cookies
    auth_db[:account_password_hashes].insert(id: account_id, password_hash: Argon2::Password.new(t_cost: 1, m_cost: 5, p_cost: 1).create(password))
    sign_in_on(tenant.display_domain)
    csrf_json_post('/auth/webauthn-setup', password: password)
    expect(last_response.status).to eq(422), last_response.body
    expect(json_body).to include('webauthn_setup')
  end

  it 'lets an account that was created on the domain change them' do
    customer.signup_domain_id!(tenant.identifier)
    sign_in_on(tenant.display_domain)

    csrf_json_post('/auth/otp-setup', password: password)
    expect(last_response.status).to eq(422), last_response.body
    expect(json_body).to include('otp_setup')
  end

  describe 'emails for a sign-in on the custom domain' do
    before do
      tenant.verified = true
      tenant.save
    end

    # The host of the link in the one sign-in mail for a request there.
    def magic_link_host
      signin = Onetime::CustomDomain::SigninConfig.find_by_domain_id(tenant.identifier)
      signin.email_auth_enabled = true
      signin.save
      delivered = []
      allow(Onetime::Jobs::Publisher).to receive(:enqueue_email_raw) do |mail, **_kwargs|
        delivered << mail
        true
      end
      header 'Host', tenant.display_domain
      csrf_json_post('/auth/email-login-request', login: email)
      expect(last_response.status).to eq(200), last_response.body
      expect(delivered.size).to eq(1)
      URI.parse(delivered.first[:body].to_s[%r{https?://\S+?/email-login\?key=\S+}]).host
    end

    it 'links to the main site for a member whose account was not created there' do
      expect(magic_link_host).to eq(URI.parse(Auth::PublicHost.canonical_base_url).host)
    end

    it 'links to the domain for a member whose account was created there' do
      customer.signup_domain_id!(tenant.identifier)

      expect(magic_link_host).to eq(tenant.display_domain)
    end

    it 'names the domain in the alert after a second factor, for every member', :aggregate_failures do
      header 'Host', canonical_host
      secret, = provision_totp(email)
      allow_immediate_otp_reuse!(account_id)
      alerts = []
      allow(Onetime::Jobs::Publisher).to receive(:enqueue_email) do |template, data, **_kwargs|
        alerts << data if template == :new_login_alert
        true
      end

      sign_in_on(tenant.display_domain)
      expect(alerts).to be_empty
      csrf_json_post('/auth/otp-auth', otp_code: ROTP::TOTP.new(secret).now)
      expect(last_response.status).to eq(200), last_response.body

      expect(alerts.size).to eq(1)
      expect(alerts.first[:display_domain]).to eq(tenant.display_domain)
      expect(URI.parse(alerts.first[:baseuri]).host).to eq(tenant.display_domain)
    end
  end
end
