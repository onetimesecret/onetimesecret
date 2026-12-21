# try/integration/api/organizations/invitations_api_try.rb
#
# frozen_string_literal: true

#
# Integration tests for Organization Admin Invitation API endpoints:
# - POST /api/organizations/:extid/invitations (create invitation)
# - GET /api/organizations/:extid/invitations (list pending invitations)
# - POST /api/organizations/:extid/invitations/:id/resend (resend invitation)
# - DELETE /api/organizations/:extid/invitations/:id (revoke invitation)

require 'rack/test'
require_relative '../../../support/test_helpers'


OT.boot! :test

require 'onetime/application/registry'
Onetime::Application::Registry.prepare_application_registry

# Create test instance with Rack::Test::Methods
@test = Object.new
@test.extend Rack::Test::Methods

def @test.app
  Onetime::Application::Registry.generate_rack_url_map
end

# Delegate Rack::Test methods to @test
def post(*args); @test.post(*with_csrf(args)); end
def get(*args); @test.get(*args); end
def put(*args); @test.put(*with_csrf(args)); end
def delete(*args); @test.delete(*with_csrf(args)); end
def last_response; @test.last_response; end

# Setup test data
@owner = Onetime::Customer.create!(email: generate_unique_test_email("invitations_owner"))
@admin = Onetime::Customer.create!(email: generate_unique_test_email("invitations_admin"))
@member = Onetime::Customer.create!(email: generate_unique_test_email("invitations_member"))
@outsider = Onetime::Customer.create!(email: generate_unique_test_email("invitations_outsider"))

@owner_session = {
  'authenticated' => true,
  'external_id' => @owner.extid,
  'email' => @owner.email
}

@admin_session = {
  'authenticated' => true,
  'external_id' => @admin.extid,
  'email' => @admin.email
}

@member_session = {
  'authenticated' => true,
  'external_id' => @member.extid,
  'email' => @member.email
}

@outsider_session = {
  'authenticated' => true,
  'external_id' => @outsider.extid,
  'email' => @outsider.email
}

# Create an organization with admin and member
@org = Onetime::Organization.create!(
  'Test Org for Invitations',
  @owner,
  generate_unique_test_email("org_contact")
)

# Add admin via invitation (then accept it)
@admin_invitation = Onetime::OrganizationMembership.create_invitation!(
  organization: @org,
  email: @admin.email,
  role: 'admin',
  inviter: @owner
)
@admin_invitation.accept!(@admin)

# Add member via invitation (then accept it)
@member_invitation = Onetime::OrganizationMembership.create_invitation!(
  organization: @org,
  email: @member.email,
  role: 'member',
  inviter: @owner
)
@member_invitation.accept!(@member)

## POST /api/organizations/:extid/invitations - Owner can create invitation
@invite_email1 = generate_unique_test_email("invite1")
post "/api/organizations/#{@org.extid}/invitations",
  { email: @invite_email1, role: 'member' }.to_json,
  { 'rack.session' => @owner_session, 'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'application/json' }
resp = JSON.parse(last_response.body)
[last_response.status, resp['record']['email'], resp['record']['role']]
#=> [200, @invite_email1, 'member']

## POST /api/organizations/:extid/invitations - Created invitation has correct fields
resp = JSON.parse(last_response.body)
record = resp['record']
[
  record.key?('id'),
  record.key?('organization_id'),
  record.key?('email'),
  record.key?('role'),
  record.key?('status'),
  record.key?('invited_by'),
  record.key?('invited_at'),
  record.key?('expires_at'),
  record.key?('token')
]
#=> [true, true, true, true, true, true, true, true, false]

## POST /api/organizations/:extid/invitations - Created invitation has pending status
resp = JSON.parse(last_response.body)
resp['record']['status']
#=> 'pending'

## POST /api/organizations/:extid/invitations - Admin can create invitation
@invite_email2 = generate_unique_test_email("invite2")
post "/api/organizations/#{@org.extid}/invitations",
  { email: @invite_email2, role: 'admin' }.to_json,
  { 'rack.session' => @admin_session, 'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'application/json' }
resp = JSON.parse(last_response.body)
[last_response.status, resp['record']['email'], resp['record']['role']]
#=> [200, @invite_email2, 'admin']

## POST /api/organizations/:extid/invitations - Member cannot create invitation
@invite_email3 = generate_unique_test_email("invite3")
post "/api/organizations/#{@org.extid}/invitations",
  { email: @invite_email3, role: 'member' }.to_json,
  { 'rack.session' => @member_session, 'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'application/json' }
body = JSON.parse(last_response.body)
[last_response.status, body['error_type'], body['capability'], body.key?('upgrade_to')]
#=> [403, 'CapabilityRequired', 'manage_members', false]

## POST /api/organizations/:extid/invitations - Outsider cannot create invitation
@invite_email4 = generate_unique_test_email("invite4")
post "/api/organizations/#{@org.extid}/invitations",
  { email: @invite_email4, role: 'member' }.to_json,
  { 'rack.session' => @outsider_session, 'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'application/json' }
last_response.status >= 400
#=> true

## POST /api/organizations/:extid/invitations - Cannot create without authentication
@test.clear_cookies
@invite_email5 = generate_unique_test_email("invite5")
post "/api/organizations/#{@org.extid}/invitations",
  { email: @invite_email5, role: 'member' }.to_json,
  { 'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'application/json' }
last_response.status >= 400
#=> true

## POST /api/organizations/:extid/invitations - Returns 400 without email
post "/api/organizations/#{@org.extid}/invitations",
  { role: 'member' }.to_json,
  { 'rack.session' => @owner_session, 'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'application/json' }
last_response.status >= 400
#=> true

## POST /api/organizations/:extid/invitations - Returns 400 with invalid email
post "/api/organizations/#{@org.extid}/invitations",
  { email: 'invalid-email', role: 'member' }.to_json,
  { 'rack.session' => @owner_session, 'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'application/json' }
last_response.status >= 400
#=> true

## POST /api/organizations/:extid/invitations - Returns 400 with invalid role
@invite_email6 = generate_unique_test_email("invite6")
post "/api/organizations/#{@org.extid}/invitations",
  { email: @invite_email6, role: 'invalid_role' }.to_json,
  { 'rack.session' => @owner_session, 'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'application/json' }
last_response.status >= 400
#=> true

## POST /api/organizations/:extid/invitations - Returns 400 when inviting existing member
post "/api/organizations/#{@org.extid}/invitations",
  { email: @admin.email, role: 'member' }.to_json,
  { 'rack.session' => @owner_session, 'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'application/json' }
last_response.status >= 400
#=> true

## POST /api/organizations/:extid/invitations - Returns 400 when duplicate pending invitation exists
post "/api/organizations/#{@org.extid}/invitations",
  { email: @invite_email1, role: 'member' }.to_json,
  { 'rack.session' => @owner_session, 'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'application/json' }
last_response.status >= 400
#=> true

## GET /api/organizations/:extid/invitations - Owner can list pending invitations
get "/api/organizations/#{@org.extid}/invitations",
  {},
  { 'rack.session' => @owner_session, 'HTTP_ACCEPT' => 'application/json' }
resp = JSON.parse(last_response.body)
[last_response.status, resp.key?('records'), resp['records'].size >= 2]
#=> [200, true, true]

## GET /api/organizations/:extid/invitations - Listed invitations have correct structure
resp = JSON.parse(last_response.body)
first_invite = resp['records'].first
[
  first_invite.key?('email'),
  first_invite.key?('role'),
  first_invite.key?('status'),
  resp['records'].all? { |invite| invite['id'] && !invite.key?('token') }
]
#=> [true, true, true, true]

## GET /api/organizations/:extid/invitations - Only returns pending invitations
resp = JSON.parse(last_response.body)
resp['records'].all? { |inv| inv['status'] == 'pending' }
#=> true

## GET /api/organizations/:extid/invitations - Admin can list invitations
get "/api/organizations/#{@org.extid}/invitations",
  {},
  { 'rack.session' => @admin_session, 'HTTP_ACCEPT' => 'application/json' }
records = JSON.parse(last_response.body).fetch('records')
[last_response.status, records.any? { |invite| invite['email'] == @invite_email1 }]
#=> [200, true]

## GET /api/organizations/:extid/invitations - Member cannot list invitations
get "/api/organizations/#{@org.extid}/invitations",
  {},
  { 'rack.session' => @member_session, 'HTTP_ACCEPT' => 'application/json' }
body = JSON.parse(last_response.body)
[last_response.status, body['error_type'], body['capability'], body.key?('upgrade_to')]
#=> [403, 'CapabilityRequired', 'manage_members', false]

## Setup for resend tests - find invitation by org+email and verify token lookup works
@invitation_to_resend = Onetime::OrganizationMembership.find_pending_by_email(@org, @invite_email1)
@token_to_resend = @invitation_to_resend.token
@original_invited_at = @invitation_to_resend.invited_at
# Verify the invitation was found and has a token
[@invitation_to_resend.nil?, @token_to_resend.nil?, @original_invited_at.nil?]
#=> [false, false, false]

## POST /api/organizations/:extid/invitations/:id/resend - Owner can resend invitation
sleep 0.01 # Ensure timestamp difference
post "/api/organizations/#{@org.extid}/invitations/#{@invitation_to_resend.objid}/resend",
  {}.to_json,
  { 'rack.session' => @owner_session, 'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'application/json' }
resp = JSON.parse(last_response.body)
[last_response.status, resp['record']['resend_count']]
#=> [200, 1]

## Resend rotates the emailed token and keeps the management ID
record = JSON.parse(last_response.body).fetch('record')
@invitation_to_resend = Onetime::OrganizationMembership.load(@invitation_to_resend.objid)
[record.fetch('id') == @invitation_to_resend.objid, record.key?('token'), @invitation_to_resend.token != @token_to_resend]
#=> [true, false, true]

## POST /api/organizations/:extid/invitations/:id/resend - Resend updates timestamp
@invitation_to_resend.invited_at > @original_invited_at
#=> true

## A current email token cannot be used as a management ID
post "/api/organizations/#{@org.extid}/invitations/#{@invitation_to_resend.token}/resend",
  {}.to_json,
  { 'rack.session' => @owner_session, 'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'application/json' }
last_response.status
#=> 404

## POST /api/organizations/:extid/invitations/:id/resend - Admin can resend invitation
post "/api/organizations/#{@org.extid}/invitations/#{@invitation_to_resend.objid}/resend",
  {}.to_json,
  { 'rack.session' => @admin_session, 'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'application/json' }
resp = JSON.parse(last_response.body)
[last_response.status, resp['record']['resend_count']]
#=> [200, 2]

## POST /api/organizations/:extid/invitations/:id/resend - Member cannot resend invitation
post "/api/organizations/#{@org.extid}/invitations/#{@invitation_to_resend.objid}/resend",
  {}.to_json,
  { 'rack.session' => @member_session, 'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'application/json' }
body = JSON.parse(last_response.body)
[last_response.status, body['error_type'], body['capability'], body.key?('upgrade_to')]
#=> [403, 'CapabilityRequired', 'manage_members', false]

## POST /api/organizations/:extid/invitations/:id/resend - Returns 404 for unknown ID
post "/api/organizations/#{@org.extid}/invitations/invalid_id/resend",
  {}.to_json,
  { 'rack.session' => @owner_session, 'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'application/json' }
last_response.status
#=> 404

## Setup for resend limit test - create invitation with max resends
@invite_email_limit = generate_unique_test_email("invite_limit")
@invitation_limit = Onetime::OrganizationMembership.create_invitation!(
  organization: @org,
  email: @invite_email_limit,
  role: 'member',
  inviter: @owner
)
@invitation_limit.resend_count = 3 # MAX_RESENDS
@invitation_limit.save
@invitation_limit.resend_count
#=> 3

## POST /api/organizations/:extid/invitations/:id/resend - Rejects when resend limit reached
post "/api/organizations/#{@org.extid}/invitations/#{@invitation_limit.objid}/resend",
  {}.to_json,
  { 'rack.session' => @owner_session, 'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'application/json' }
last_response.status >= 400
#=> true

## Setup for revoke test - find second invitation
@invitation_to_revoke = Onetime::OrganizationMembership.find_pending_by_email(@org, @invite_email2)
@token_to_revoke = @invitation_to_revoke.token
[@invitation_to_revoke.nil?, @token_to_revoke.nil?]
#=> [false, false]

## DELETE /api/organizations/:extid/invitations/:id - Owner can revoke invitation
delete "/api/organizations/#{@org.extid}/invitations/#{@invitation_to_revoke.objid}",
  {},
  { 'rack.session' => @owner_session, 'HTTP_ACCEPT' => 'application/json' }
resp = JSON.parse(last_response.body)
[last_response.status, resp['revoked']]
#=> [200, true]

## DELETE /api/organizations/:extid/invitations/:id - Revoked invitation no longer findable by token
Onetime::OrganizationMembership.find_by_token(@token_to_revoke).nil?
#=> true

## DELETE /api/organizations/:extid/invitations/:id - Cannot revoke already revoked invitation
delete "/api/organizations/#{@org.extid}/invitations/#{@invitation_to_revoke.objid}",
  {},
  { 'rack.session' => @owner_session, 'HTTP_ACCEPT' => 'application/json' }
last_response.status >= 400
#=> true

## Setup for admin revoke test - create new invitation
@invite_email_admin_revoke = generate_unique_test_email("invite_admin_revoke")
@invitation_admin_revoke = Onetime::OrganizationMembership.create_invitation!(
  organization: @org,
  email: @invite_email_admin_revoke,
  role: 'member',
  inviter: @owner
)
@invitation_admin_revoke.pending?
#=> true

## DELETE /api/organizations/:extid/invitations/:id - Admin can revoke invitation
delete "/api/organizations/#{@org.extid}/invitations/#{@invitation_admin_revoke.objid}",
  {},
  { 'rack.session' => @admin_session, 'HTTP_ACCEPT' => 'application/json' }
last_response.status
#=> 200

## Setup for member revoke test - create new invitation
@invite_email_member_revoke = generate_unique_test_email("invite_member_revoke")
@invitation_member_revoke = Onetime::OrganizationMembership.create_invitation!(
  organization: @org,
  email: @invite_email_member_revoke,
  role: 'member',
  inviter: @owner
)
@invitation_member_revoke.pending?
#=> true

## DELETE /api/organizations/:extid/invitations/:id - Member cannot revoke invitation
delete "/api/organizations/#{@org.extid}/invitations/#{@invitation_member_revoke.objid}",
  {},
  { 'rack.session' => @member_session, 'HTTP_ACCEPT' => 'application/json' }
body = JSON.parse(last_response.body)
[last_response.status, body['error_type'], body['capability'], body.key?('upgrade_to')]
#=> [403, 'CapabilityRequired', 'manage_members', false]

## DELETE /api/organizations/:extid/invitations/:id - Returns 404 for unknown ID
delete "/api/organizations/#{@org.extid}/invitations/invalid_id",
  {},
  { 'rack.session' => @owner_session, 'HTTP_ACCEPT' => 'application/json' }
last_response.status
#=> 404

## A member granted manage_members can list the organization's invitations
@member_membership = Onetime::OrganizationMembership.find_by_org_customer(@org.objid, @member.objid)
@member_membership.grant_entitlement('manage_members')
get "/api/organizations/#{@org.extid}/invitations", {}, { 'rack.session' => @member_session }
last_response.status
#=> 200

## Revoking manage_members denies the same member on the next request
@member_membership.revoke_entitlement('manage_members')
get "/api/organizations/#{@org.extid}/invitations", {}, { 'rack.session' => @member_session }
[last_response.status, JSON.parse(last_response.body)['capability']]
#=> [403, 'manage_members']

## A domain-scoped admin cannot list the organization's pending invitations
@scope_domain = Onetime::CustomDomain.new
@scope_domain.display_domain = "invitation-scope-#{SecureRandom.hex(6)}.example.com"
@scope_domain.org_id = @org.objid
@scope_domain.save
@org.domains.add(@scope_domain.objid)
@admin_membership = Onetime::OrganizationMembership.find_by_org_customer(@org.objid, @admin.objid)
@admin_membership.domain_scope_id = @scope_domain.objid
@admin_membership.save
get "/api/organizations/#{@org.extid}/invitations", {}, { 'rack.session' => @admin_session }
body = JSON.parse(last_response.body)
[last_response.status, body['error_key'], body.key?('records'), body.key?('count')]
#=> [403, 'api.organizations.errors.domain_scoped_forbidden', false, false]

## A regular member's explicit manage_members grant still respects domain scope
@member_membership.domain_scope_id = @scope_domain.objid
@member_membership.save
@member_membership.grant_entitlement('manage_members')
get "/api/organizations/#{@org.extid}/invitations", {}, { 'rack.session' => @member_session }
body = JSON.parse(last_response.body)
[@member_membership.has_capability?('manage_members'), last_response.status, body['error_key'], body.key?('records'), body.key?('count')]
#=> [true, 403, 'api.organizations.errors.domain_scoped_forbidden', false, false]

# Cleanup
@org.domains.remove(@scope_domain.objid)
@scope_domain.destroy!
@org.destroy!
@owner.destroy!
@admin.destroy!
@member.destroy!
@outsider.destroy!
