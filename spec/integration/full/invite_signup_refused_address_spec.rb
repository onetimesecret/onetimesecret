# spec/integration/full/invite_signup_refused_address_spec.rb
#
# frozen_string_literal: true

# POST /api/invite/:token/signup gives one answer for an invited address
# that the sign-up policy refuses, whether or not the address has an account.
#
# The address comes from the invitation, and an invitation can name an
# address outside site.authentication.allowed_signup_domains. Such an address
# is refused in one of two places:
#
#   - with an account: the existence pre-check in SignupAndAccept#raise_concerns
#   - without an account: before_create_account
#     (apps/web/auth/config/hooks/account.rb), inside the Rodauth internal
#     request, with the create-account flash and no field error
#
# Both answer the generic signup_unavailable body with the same status, so
# the answer does not tell a registered address from an unregistered one.
# Neither request creates an account, and both invitations stay pending.

require 'spec_helper'

RSpec.describe 'Invite signup for an address the sign-up policy refuses', type: :integration do
  include_context 'auth_rack_test'
  # AuthAccountFactory and test_db are provided by :full_auth_mode tag

  require 'invite/logic'

  let(:test_password) { 'Test1234!@' }
  let(:suffix) { SecureRandom.hex(8) }
  let(:registered_email) { "registered-#{suffix}@partner.example.net" }
  let(:unregistered_email) { "unregistered-#{suffix}@partner.example.net" }
  let(:allowed_email) { "allowed-#{suffix}@corp.example.com" }

  let(:owner) do
    Onetime::Customer.create!(email: "invite-owner-#{suffix}@corp.example.com", role: 'customer')
  end
  let(:organization) do
    Onetime::Organization.create!('Invite refusal test', owner, owner.email, is_default: true)
  end
  let(:invitations) { [] }

  before do
    config = Marshal.load(Marshal.dump(OT.conf))
    config['site']['authentication']['allowed_signup_domains'] = ['corp.example.com']
    allow(OT).to receive(:conf).and_return(OT::Config.wrap(config))
  end

  after do
    invitations.each(&:destroy_with_index_cleanup!)
    organization.destroy!
    owner.destroy!
    [registered_email, unregistered_email, allowed_email].each do |email|
      Onetime::Customer.find_by_email(email)&.destroy!
    end
  end

  def invite(email)
    Onetime::OrganizationMembership.create_invitation!(
      organization: organization,
      email: email,
      inviter: owner,
      role: 'member',
    ).tap { |invitation| invitations << invitation }
  end

  # The status and the body of a signup from a signed-out browser. request_id
  # is the per-request correlation value, not part of the answer.
  def signup(token)
    clear_cookies
    post_json "/api/invite/#{token}/signup", { password: test_password }
    [last_response.status, json_response.except('request_id')]
  end

  it 'answers an address without an account exactly as one with an account', :aggregate_failures do
    create_verified_account(db: test_db, email: registered_email)
    registered_status, registered_body     = signup(invite(registered_email).token)
    unregistered_status, unregistered_body = signup(invite(unregistered_email).token)

    expect(registered_status).to eq(422)
    expect(registered_body).to eq(
      'error' => InviteAPI::Logic::Invites::SignupAndAccept::SIGNUP_UNAVAILABLE_MESSAGE,
      'error_type' => 'signup_unavailable',
    )

    expect(unregistered_status).to eq(registered_status)
    expect(unregistered_body['error']).to eq(registered_body['error'])
    expect(unregistered_body['error_type']).to eq(registered_body['error_type'])
    expect(unregistered_body).not_to have_key('field')
    expect(unregistered_body).to eq(registered_body)
  end

  it 'creates no account and leaves the invitation pending', :aggregate_failures do
    invitation = invite(unregistered_email)

    status, = signup(invitation.token)

    expect(status).to eq(422)
    expect(test_db[:accounts].where(email: unregistered_email).count).to eq(0)
    expect(Onetime::Customer.email_exists?(unregistered_email)).to be(false)
    expect(Onetime::OrganizationMembership.find_by_token(invitation.token)&.pending?).to be(true)

    get_json '/auth/active-sessions'
    expect(last_response.status).to eq(401)
  end

  # Control: the refusal above comes from the sign-up policy. An invited
  # address inside the allowed domains signs up.
  it 'signs up an invited address inside the allowed domains', :aggregate_failures do
    status, body = signup(invite(allowed_email).token)

    expect(status).to eq(200), body.inspect
    expect(body.dig('record', 'auto_login')).to be(true)
    expect(test_db[:accounts].where(email: allowed_email).count).to eq(1)
  end
end
