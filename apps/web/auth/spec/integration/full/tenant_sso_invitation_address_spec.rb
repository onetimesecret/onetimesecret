# apps/web/auth/spec/integration/full/tenant_sso_invitation_address_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration (full mode)
# =============================================================================
#
# A sign-in through a custom domain's identity provider joins the person to the
# domain's organization, and uses a pending invitation for their address with
# the role and scope it was sent with. An invitation is for whoever reads the
# mailbox it was sent to, so it is not used when the provider reported the
# address as unverified and nobody has proven it since
# (Auth::Config::Hooks::OmniAuth.invited_address_hold). The person then joins as
# any other SSO member does and the invitation stays pending.
#
# Driven through the real callback, for both hooks that join: the one for a new
# account (hooks/omniauth.rb) and the one for a returning one (hooks/login.rb).
#
# RUN:
#   tests/lanes/run full-sqlite \
#     --only apps/web/auth/spec/integration/full/tenant_sso_invitation_address_spec.rb
# =============================================================================

require_relative '../../spec_helper'
require_relative '../../support/oauth_flow_helper'

RSpec.describe 'Tenant SSO and an invitation for an unverified address', :oauth_flow, type: :integration do
  include Rack::Test::Methods

  before(:all) do
    require 'onetime'
    require 'onetime/application/registry'
    require 'onetime/auth_config'

    Onetime.auth_config.reload! if Onetime.respond_to?(:auth_config) && Onetime.auth_config.respond_to?(:reload!)
    Onetime::Application::Registry.reset! if Onetime::Application::Registry.respond_to?(:reset!)
    Onetime.boot!(:test, force: true)
    Onetime::Application::Registry.prepare_application_registry

    mounts = Onetime::Application::Registry.mount_mappings.keys
    raise "Auth app not mounted post-boot: #{mounts.inspect}" unless mounts.any? { |m| m.include?('/auth') }
  end

  # After the forced boot, which reloads what this context overrides.
  include_context 'domains enabled'

  let(:host) { "secrets-#{SecureRandom.hex(6)}.tenant.example.com" }
  let(:email) { "invited-#{SecureRandom.hex(6)}@#{host}" }
  let(:uid) { "sub-#{SecureRandom.hex(8)}" }
  let(:accounts) { auth_db[:accounts] }
  let!(:tenant) { setup_oauth_test_domain(host) }
  let(:org) { tenant[:org] }

  after do
    teardown_mock_auth
    Onetime::Customer.find_by_email(email)&.destroy!
  end

  # Read again each time: an example signs in more than once.
  def customer
    Onetime::Customer.find_by_email(email)
  end

  def membership
    Onetime::OrganizationMembership.find_by_org_customer(org.objid, customer.objid)
  end

  def invite
    Onetime::OrganizationMembership.create_invitation!(
      organization: org, email: email, inviter: Onetime::Customer.load(org.owner_id), role: 'admin',
    )
  end

  def sign_in(**claims)
    send_sign_in(**claims)
    expect(last_response.status).to eq(302)
    expect(last_response.location.to_s).not_to include('auth_error=')
  end

  # `claims` go in both info and raw_info.
  def send_sign_in(address: email, **claims)
    clear_cookies
    enable_omniauth_test_mode
    OmniAuth.config.mock_auth[:oidc] = OmniAuth::AuthHash.new(
      provider: 'oidc',
      uid: uid,
      info: { email: address, name: 'Invited Person', **claims },
      extra: { raw_info: { sub: uid, email: address, **claims } },
    )
    header 'Host', host
    post '/auth/sso/oidc'
    skip 'OmniAuth route not registered (OIDC discovery not available at boot)' if last_response.status == 404
    header 'Host', host
    post '/auth/sso/oidc/callback'
  end

  def expect_invitation_used(invitation)
    expect([membership.role, membership.org_scoped?]).to eq(['admin', true])
    expect(org.list_pending_invitations).to be_empty
    expect(Onetime::OrganizationMembership.find_by_token(invitation.token)).to be_nil
  end

  # Signed in and a member, as without an invitation.
  def expect_invitation_left(invitation)
    expect([membership.role, membership.domain_scope_id]).to eq(['member', tenant[:domain].objid])
    expect(membership.provisioning_source).to eq('sso')
    expect(membership.invited_by.to_s).to eq('')
    kept = Onetime::OrganizationMembership.find_by_token(invitation.token)
    expect([kept&.pending?, kept&.role]).to eq([true, 'admin'])
    expect(org.list_pending_invitations.map(&:objid)).to eq([invitation.objid])
  end

  describe 'the sign-in that creates the account' do
    { 'verified' => { email_verified: true }, 'neither verified nor unverified' => {} }.each do |label, claims|
      it "uses the invitation when the provider reports the address as #{label}" do
        invitation = invite
        sign_in(**claims)
        expect_invitation_used(invitation)
      end
    end

    {
      'unverified' => { email_verified: false },
      'unverified, as text' => { email_verified: 'false' },
      'at a domain whose owner is unverified' => { xms_edov: false },
    }.each do |label, claims|
      it "leaves the invitation when the provider reports the address as #{label}" do
        invitation = invite
        sign_in(**claims)
        expect_invitation_left(invitation)
      end
    end

    it 'leaves the invitation when the claim cannot be read' do
      allow(Auth::Config::Hooks::OmniAuth).to receive(:email_verification_hold).and_return('claim_unreadable')
      invitation = invite
      sign_in
      expect_invitation_left(invitation)
    end

    it 'gives organization scope and no more than the member role with grant_org_scope' do
      tenant[:sso_config].grant_org_scope = true
      tenant[:sso_config].save
      invitation = invite
      sign_in(email_verified: false)
      expect([membership.role, membership.org_scoped?]).to eq(['member', true])
      expect(org.list_pending_invitations.map(&:objid)).to eq([invitation.objid])
    end

    it 'leaves the invitation as it was when the sign-in is rolled back' do
      invitation = invite
      allow_any_instance_of(Auth::Config).to receive(:create_omniauth_identity) { auth_db[:no_such_table].insert(id: 1) }
      allow(Auth::Logging).to receive(:log_auth_event).and_call_original

      send_sign_in(email_verified: false)

      expect(last_response.status).to eq(500)
      expect(accounts.where(email: email).count).to eq(0)
      expect(Onetime::Customer.email_exists?(email)).to be(false)
      expect(org.list_pending_invitations.map(&:objid)).to eq([invitation.objid])
      expect(Auth::Logging).to have_received(:log_auth_event)
        .with(:omniauth_created_customer_removed, hash_excluding(:invitation))
    end
  end

  # Not a member any more, and invited again.
  describe 'a later sign-in' do
    def open_account_and_leave(**claims)
      sign_in(**claims)
      membership.destroy_with_index_cleanup!
      expect(org.member?(customer)).to be(false)
    end

    it 'uses the invitation when the address was never in doubt' do
      open_account_and_leave
      invitation = invite
      sign_in
      expect_invitation_used(invitation)
    end

    it 'leaves the invitation when the provider reports the address as unverified now' do
      open_account_and_leave
      invitation = invite
      sign_in(email_verified: false)
      expect_invitation_left(invitation)
    end

    it 'leaves the invitation when the address was unverified at the first sign-in' do
      open_account_and_leave(email_verified: false)
      invitation = invite
      sign_in(email_verified: true)
      expect_invitation_left(invitation)
    end

    # The account is found by its identity, so any of these can come with it.
    {
      'the address in another case' => ->(address) { address.upcase },
      'the address in a list' => ->(address) { [address] },
      'another address' => ->(address) { "other-#{address}" },
      'no address' => ->(_) {},
    }.each do |label, sent|
      it "leaves the invitation when the provider sends #{label} and reports it as unverified" do
        open_account_and_leave(email_verified: true)
        invitation = invite
        sign_in(address: sent.call(email), email_verified: false)
        expect_invitation_left(invitation)
      end
    end

    it 'leaves the invitation when another address is sent and this one was unverified at first' do
      open_account_and_leave(email_verified: false)
      invitation = invite
      sign_in(address: "other-#{email}", email_verified: true)
      expect_invitation_left(invitation)
    end

    # What the docs tell the owner and the operator to do.
    it 'uses the invitation left at the first sign-in after the member was removed and the address proven' do
      invitation = invite
      sign_in(email_verified: false)
      expect_invitation_left(invitation)
      membership.destroy_with_index_cleanup!
      Auth::Operations::SetCustomerVerification.new(
        customer: customer, verified: true, verified_by: 'colonel_admin',
      ).call
      sign_in(email_verified: false)
      expect_invitation_used(invitation)
    end

    it 'uses the invitation once the address was proven' do
      open_account_and_leave(email_verified: false)
      Auth::Operations::SetCustomerVerification.new(
        customer: customer, verified: true, verified_by: 'colonel_admin',
      ).call
      invitation = invite
      sign_in(email_verified: false)
      expect_invitation_used(invitation)
    end
  end

  # Either store can have the proof or the doubt (recorded_verification_hold).
  describe 'Auth::Config::Hooks::OmniAuth.invited_address_hold' do
    let(:person) { Onetime::Customer.new(email: email) }

    def hold(account = {}, **options)
      Auth::Config::Hooks::OmniAuth.invited_address_hold({ email: email }.merge(account), person, **options)
    end

    it 'has the doubt from the row, from the record, or from this sign-in' do
      expect(hold).to be_nil
      expect(hold({ email_verification_hold: 'idp_unverified' })).to eq('idp_unverified')
      expect(hold(current_hold: 'claim_unreadable')).to eq('claim_unreadable')
      person.verification_hold = 'domain_unverified'
      expect(hold).to eq('domain_unverified')
    end

    it 'takes a proof on the row only for the address of the record' do
      proven = { email_verified_at: Time.now }
      expect(hold(proven, current_hold: 'idp_unverified')).to be_nil
      expect(hold(proven.merge(email: "other-#{email}"), current_hold: 'idp_unverified')).to eq('idp_unverified')
    end

    it 'does not take the word of a provider for a proof' do
      person.verified    = true
      person.verified_by = 'sso'
      expect(hold(current_hold: 'idp_unverified')).to eq('idp_unverified')
      person.verified_by = 'email'
      expect(hold(current_hold: 'idp_unverified')).to be_nil
    end
  end
end
