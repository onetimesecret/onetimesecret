# try/integration/api/invite/show_invite_enriched_try.rb
#
# frozen_string_literal: true

#
# Integration tests for enriched ShowInvite API responses.
# Verifies structured responses for ALL invitation states (not just pending).
#
# Key behaviors tested:
# - All statuses return structured response (pending, accepted, declined, expired)
# - Only invalid/not-found tokens return 404
# - Response never exposes the inviter's raw email (masked invited_by) [AZ7]
# - Response is indistinguishable whether or not the invited email has an
#   account (no account_exists oracle) [AZ7]
# - auth_methods includes magic_link when email_auth feature is enabled
# - auth_methods is filtered by the host's restrict_to resolution
#   (ADR-034#restrict-to-is-an-access-control-not-a-display-preference)
# - effective_restrict_to is present on EVERY host, custom or not
#   (ADR-034#invite-signup-is-gated, #4139)
# - signin_allowed is present on EVERY host and is false on a custom domain
#   that did not turn sign-in on (ADR-024); auth_methods then has no password
#   and no magic_link
# - actionable field indicates if invitation can still be acted upon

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
def post(*args); @test.post(*args); end
def get(*args); @test.get(*args); end
def put(*args); @test.put(*args); end
def delete(*args); @test.delete(*args); end
def last_response; @test.last_response; end

# Setup test data
@owner = Onetime::Customer.create!(email: generate_unique_test_email("enriched_owner"))
@org = Onetime::Organization.create!(
  'Enriched Test Org',
  @owner,
  generate_unique_test_email("enriched_org_contact")
)

# ============================================================================
# PENDING INVITATION TESTS
# ============================================================================

## Setup pending invitation for user WITHOUT existing account
@pending_email_no_account = generate_unique_test_email("pending_no_acct")
@pending_invitation_no_acct = Onetime::OrganizationMembership.create_invitation!(
  organization: @org,
  email: @pending_email_no_account,
  role: 'member',
  inviter: @owner
)
@token_pending_no_acct = @pending_invitation_no_acct.token
[@pending_invitation_no_acct.nil?, @token_pending_no_acct.nil?]
#=> [false, false]

## GET pending invitation - returns 200 with structured response
get "/api/invite/#{@token_pending_no_acct}", {}, { 'HTTP_ACCEPT' => 'application/json' }
last_response.status
#=> 200

## GET pending invitation - status field is 'pending'
resp = JSON.parse(last_response.body)
resp['record']['status']
#=> 'pending'

## GET pending invitation - actionable is true for pending non-expired
resp = JSON.parse(last_response.body)
resp['record']['actionable']
#=> true

## GET pending invitation - raw inviter email never appears in response body [AZ7]
last_response.body.include?(@owner.email)
#=> false

## GET pending invitation - invited_by is a masked, non-identifying value [AZ7]
resp = JSON.parse(last_response.body)
masked = resp['record']['invited_by']
[masked.nil?, masked == @owner.email, masked.include?('***')]
#=> [false, false, true]

## GET pending invitation - no account_exists oracle field [AZ7]
resp = JSON.parse(last_response.body)
[resp['record'].key?('account_exists'), resp['record'].key?('invited_by_email')]
#=> [false, false]

## Setup pending invitation for user WITH existing account
@existing_user_email = generate_unique_test_email("pending_with_acct")
@existing_user = Onetime::Customer.create!(email: @existing_user_email)
@pending_invitation_with_acct = Onetime::OrganizationMembership.create_invitation!(
  organization: @org,
  email: @existing_user_email,
  role: 'member',
  inviter: @owner
)
@token_pending_with_acct = @pending_invitation_with_acct.token
[@pending_invitation_with_acct.nil?, @existing_user.nil?]
#=> [false, false]

## Responses are indistinguishable whether or not the invited email has an
## account: identical key sets, and identical values apart from the invited
## email itself [AZ7]
get "/api/invite/#{@token_pending_no_acct}", {}, { 'HTTP_ACCEPT' => 'application/json' }
@record_no_acct = JSON.parse(last_response.body)['record']
get "/api/invite/#{@token_pending_with_acct}", {}, { 'HTTP_ACCEPT' => 'application/json' }
@record_with_acct = JSON.parse(last_response.body)['record']
# email and expires_at legitimately vary per-invitation; nothing else may.
varying = %w[email expires_at]
[
  last_response.status,
  @record_no_acct.keys.sort == @record_with_acct.keys.sort,
  @record_no_acct.except(*varying) == @record_with_acct.except(*varying),
]
#=> [200, true, true]

# ============================================================================
# ACCEPTED (ACTIVE) INVITATION TESTS
# ============================================================================

## Setup accepted invitation
@accepted_email = generate_unique_test_email("accepted_user")
@accepted_user = Onetime::Customer.create!(email: @accepted_email)
@accepted_invitation = Onetime::OrganizationMembership.create_invitation!(
  organization: @org,
  email: @accepted_email,
  role: 'member',
  inviter: @owner
)
@token_accepted = @accepted_invitation.token
@accepted_invitation.accept!(@accepted_user)
[@accepted_invitation.status, @accepted_invitation.active?]
#=> ['active', true]

## GET accepted invitation - token is nil on activated membership
# After accept!, the UUID-keyed staged model is destroyed. The composite-keyed
# activated model has token=nil (cleared for security). Look up via org+customer index.
@activated_membership = Onetime::OrganizationMembership.find_by_org_customer(
  @accepted_invitation.organization_objid, @accepted_user.objid
)
@activated_membership.token.nil?
#=> true

# ============================================================================
# DECLINED INVITATION TESTS
# ============================================================================

## Setup declined invitation
@declined_email = generate_unique_test_email("declined_user")
@declined_invitation = Onetime::OrganizationMembership.create_invitation!(
  organization: @org,
  email: @declined_email,
  role: 'member',
  inviter: @owner
)
@token_declined = @declined_invitation.token
@declined_invitation.decline!
@declined_invitation.status
#=> 'declined'

## GET declined invitation - token is cleared after decline (security)
@declined_invitation = Onetime::OrganizationMembership.load(@declined_invitation.objid)
@declined_invitation.token.nil?
#=> true

# ============================================================================
# EXPIRED INVITATION TESTS
# ============================================================================

## Setup expired invitation (by manipulating invited_at timestamp)
@expired_email = generate_unique_test_email("expired_user")
@expired_invitation = Onetime::OrganizationMembership.create_invitation!(
  organization: @org,
  email: @expired_email,
  role: 'member',
  inviter: @owner
)
@token_expired = @expired_invitation.token
# Set invited_at to 8 days ago to trigger expiration (default TTL is 7 days)
@expired_invitation.invited_at = Familia.now.to_f - (8 * 24 * 60 * 60)
@expired_invitation.save
@expired_invitation.expired?
#=> true

## GET expired invitation - returns 200 with structured response (not 400)
get "/api/invite/#{@token_expired}", {}, { 'HTTP_ACCEPT' => 'application/json' }
last_response.status
#=> 200

## GET expired invitation - effective status is 'expired' (computed from pending + past TTL)
resp = JSON.parse(last_response.body)
resp['record']['status']
#=> 'expired'

## GET expired invitation - actionable is false (expired)
resp = JSON.parse(last_response.body)
resp['record']['actionable']
#=> false

## GET expired invitation - still no account_exists oracle field [AZ7]
resp = JSON.parse(last_response.body)
resp['record'].key?('account_exists')
#=> false

# ============================================================================
# INVALID TOKEN TESTS (404 expected)
# ============================================================================

## GET with completely invalid token - returns 404
get "/api/invite/totally_invalid_token_xyz123", {}, { 'HTTP_ACCEPT' => 'application/json' }
last_response.status
#=> 404

## GET with empty token - returns error (400 range)
get "/api/invite/", {}, { 'HTTP_ACCEPT' => 'application/json' }
last_response.status >= 400
#=> true

# ============================================================================
# MAGIC LINK / EMAIL AUTH TESTS
# ============================================================================
# Note: These tests verify behavior when email_auth feature is toggled.
# The actual feature flag is controlled by auth config.

## Check current email_auth_enabled? state
@email_auth_originally_enabled = Onetime.auth_config.email_auth_enabled?
@email_auth_originally_enabled.is_a?(TrueClass) || @email_auth_originally_enabled.is_a?(FalseClass)
#=> true

## Setup custom domain for auth_methods test
@auth_test_owner = Onetime::Customer.create!(email: generate_unique_test_email("auth_test_owner"))
@auth_test_org = Onetime::Organization.create!(
  'Auth Test Org',
  @auth_test_owner,
  generate_unique_test_email("auth_test_org_contact")
)
@auth_test_domain = Onetime::CustomDomain.create!("secrets.auth-test-#{SecureRandom.hex(4)}.example.com", @auth_test_org.objid)
@auth_test_domain.brand['name'] = 'Auth Test Corp'
@auth_test_domain.save
@auth_test_invitation = Onetime::OrganizationMembership.create_invitation!(
  organization: @auth_test_org,
  email: generate_unique_test_email("auth_test_invitee"),
  role: 'member',
  inviter: @auth_test_owner
)
@auth_test_token = @auth_test_invitation.token
[@auth_test_domain.nil?, @auth_test_invitation.nil?]
#=> [false, false]

## Enable domains feature for auth_methods tests
OT.conf['features'] ||= {}
OT.conf.get('features')['domains'] = {
  'enabled' => true,
  'default' => 'onetimesecret.com',
  'link_domains' => nil
}
# Force runtime features update
Onetime::Runtime.features = Onetime::Runtime.features.with(domains_enabled: true)
# Rebuild test app with new config
@test = Object.new
@test.extend Rack::Test::Methods
def @test.app
  Onetime::Application::Registry.generate_rack_url_map
end
def get(*args); @test.get(*args); end
def post(*args); @test.post(*args); end
def last_response; @test.last_response; end
true
#=> true

## A custom domain that did not turn sign-in on - no password, no magic_link
# Custom domains default to off (ADR-024). POST /:token/signup asks the same
# question and answers 404 here, so the page must not be told otherwise.
@custom_domain_env = {
  'HTTP_ACCEPT' => 'application/json',
  'HTTP_HOST' => @auth_test_domain.display_domain,
  'onetime.domain_strategy' => :custom,
  'onetime.display_domain' => @auth_test_domain.display_domain,
}
get "/api/invite/#{@auth_test_token}", {}, @custom_domain_env
resp = JSON.parse(last_response.body)
record = resp['record']
offered = record['auth_methods'].map { |m| m['type'] }
[last_response.status, record['signin_allowed'], offered & %w[password magic_link]]
#=> [200, false, []]

## Setup: turn sign-in on for this domain, with no restriction on the method
@signin_config = Onetime::CustomDomain::SigninConfig.new(domain_id: @auth_test_domain.identifier)
@signin_config.enabled = true
@signin_config.signin_enabled = true
@signin_config.save
Onetime::CustomDomain::SigninConfig.find_by_domain_id(@auth_test_domain.identifier)&.signin_enabled?
#=> true

## GET with custom domain and sign-in on - auth_methods includes password
get "/api/invite/#{@auth_test_token}", {}, @custom_domain_env
resp = JSON.parse(last_response.body)
record = resp['record']
[last_response.status, record['signin_allowed'], record['auth_methods'].any? { |m| m['type'] == 'password' }]
#=> [200, true, true]

## Verify auth_methods is filtered by the host's restrict_to resolution
## (ADR-034#restrict-to-is-an-access-control-not-a-display-preference /
## #invite-signup-is-gated, #4139) — password appears BECAUSE this host permits it
# This assertion used to read "password is always enabled" and hardcoded that
# as contract. It is no longer true, and asserting it would pin the exact
# display/runtime disagreement
# ADR-034#restrict-to-is-an-access-control-not-a-display-preference exists to
# kill: POST /:token/signup 404s on
# a host that restricts password away, so a page that always advertises a
# password method advertises a submit that cannot succeed. What holds now is
# the conditional: password is offered iff the resolution permits it and the
# host has sign-in on. This host has sign-in on, no domain restriction and (in test config) no global one, so the
# resolution is unrestricted and password IS offered.
resp = JSON.parse(last_response.body)
auth_methods = resp['record']['auth_methods']
resolution = resp['record']['effective_restrict_to']
password_method = auth_methods.find { |m| m['type'] == 'password' }
password_permitted = resolution['state'] == 'unrestricted' ||
                     (resolution['state'] == 'restricted' && resolution['restrict_to'] == 'password')
[resolution['state'], password_permitted, !password_method.nil?, password_method && password_method['enabled']]
#=> ['unrestricted', true, true, true]

## auth_methods never advertises a method the resolution disallows
resp = JSON.parse(last_response.body)
resolution = resp['record']['effective_restrict_to']
# Wire type 'magic_link' is restrict_to value 'email_auth'.
offered = resp['record']['auth_methods'].map { |m| m['type'] == 'magic_link' ? 'email_auth' : m['type'] }
allowed = case resolution['state']
          when 'unrestricted' then offered
          when 'restricted'   then offered.select { |t| t == resolution['restrict_to'] }
          else []
          end
offered.sort == allowed.sort
#=> true

## Setup: pin this domain to password-only (enabled SigninConfig, ADR-034#resolution-is-model-owned)
@signin_config.restrict_to = 'password'
@signin_config.save
Onetime::CustomDomain::SigninConfig.find_by_domain_id(@auth_test_domain.identifier)&.restrict_to
#=> 'password'

## A domain restriction is reported as restricted/domain and filters auth_methods
get "/api/invite/#{@auth_test_token}", {}, @custom_domain_env
resp = JSON.parse(last_response.body)
record = resp['record']
[record['effective_restrict_to'], record['auth_methods'].map { |m| m['type'] }]
#=> [{'state' => 'restricted', 'restrict_to' => 'password', 'source' => 'domain'}, ['password']]

## Setup: a restriction whose method cannot be honored on a custom domain
# webauthn credentials are rp_id-bound to the canonical host
# (ADR-034#custom-domain-webauthn-fails-closed-pending-rp-id-scoping), so
# this restriction stands but nothing can satisfy it.
@signin_config.restrict_to = 'webauthn'
@signin_config.save
true
#=> true

## An unhonorable domain restriction fails closed: no method is offered
# The load-bearing negative. Widening back to password here would re-expose
# exactly the method the restriction hid, AND would advertise a signup form
# that POST /:token/signup 404s on.
get "/api/invite/#{@auth_test_token}", {}, @custom_domain_env
resp = JSON.parse(last_response.body)
record = resp['record']
[record['effective_restrict_to'], record['auth_methods']]
#=> [{'state' => 'unavailable', 'restrict_to' => 'webauthn', 'source' => 'domain'}, []]

## Setup: replace the config with one that has sign-in on and no restriction
@signin_config.destroy!
@signin_config = Onetime::CustomDomain::SigninConfig.new(domain_id: @auth_test_domain.identifier)
@signin_config.enabled = true
@signin_config.signin_enabled = true
@signin_config.save
Onetime::CustomDomain::SigninConfig.find_by_domain_id(@auth_test_domain.identifier)&.restrict_to.to_s
#=> ''

## Verify magic_link presence depends on email_auth_enabled? config
# This test documents the expected behavior based on current config state.
# Re-issues the request: the restriction tests above left last_response
# holding a filtered (empty) auth_methods list, and this assertion is about
# the UNRESTRICTED host the domain is again. An enabled SigninConfig speaks for
# magic links too (email_auth_enabled), but auth_methods reads the install
# setting.
get "/api/invite/#{@auth_test_token}", {}, @custom_domain_env
resp = JSON.parse(last_response.body)
auth_methods = resp['record']['auth_methods']
has_magic_link = auth_methods.any? { |m| m['type'] == 'magic_link' }
# Result should match whether email_auth is enabled in config
has_magic_link == Onetime.auth_config.email_auth_enabled?
#=> true

## Cleanup: remove the sign-in config, so the domain is back to the default
@signin_config.destroy!
Onetime::CustomDomain::SigninConfig.find_by_domain_id(@auth_test_domain.identifier).nil?
#=> true

# ============================================================================
# RESPONSE STRUCTURE VALIDATION
# ============================================================================

## GET pending invitation - response has all expected fields
get "/api/invite/#{@token_pending_no_acct}", {}, { 'HTTP_ACCEPT' => 'application/json' }
resp = JSON.parse(last_response.body)
record = resp['record']
required_fields = %w[organization_name organization_id email role status expires_at actionable invited_by]
required_fields.all? { |f| record.key?(f) }
#=> true

## effective_restrict_to is present on a NON-custom host (ADR-034#invite-signup-is-gated, #4139)
# The regression this field fixes: auth_methods lives inside the custom-domain
# branch, so an SSO-only INSTALL — the live case stated in
# ADR-034#invite-signup-is-gated, global restriction,
# invitee on the canonical host the invitation email links to — got nothing at
# all to predict the POST /:token/signup gate with, and rendered a password
# form whose submit 404s.
resp = JSON.parse(last_response.body)
record = resp['record']
resolution = record['effective_restrict_to']
[record.key?('auth_methods'), resolution.nil?, resolution.keys.sort]
#=> [false, false, ['restrict_to', 'source', 'state']]

## effective_restrict_to reports resolver states, never a bare boolean
# :unavailable must survive the wire distinct from :unrestricted — collapsing
# it to a null restrict_to would read as "no restriction" and re-offer every
# method the restriction hid.
resp = JSON.parse(last_response.body)
resolution = resp['record']['effective_restrict_to']
[%w[unrestricted restricted unavailable].include?(resolution['state']),
 %w[domain global conflict].include?(resolution['source'])]
#=> [true, true]

## effective_restrict_to does not vary with the invitee [AZ7]
# It is a property of the request HOST only — the same value every visitor to
# this host already reads off features.restrict_to on its sign-in page.
get "/api/invite/#{@token_pending_no_acct}", {}, { 'HTTP_ACCEPT' => 'application/json' }
first = JSON.parse(last_response.body)['record']['effective_restrict_to']
get "/api/invite/#{@token_pending_with_acct}", {}, { 'HTTP_ACCEPT' => 'application/json' }
second = JSON.parse(last_response.body)['record']['effective_restrict_to']
first == second
#=> true

## signin_allowed is a boolean on a NON-custom host and does not vary with the invitee [AZ7]
get "/api/invite/#{@token_pending_no_acct}", {}, { 'HTTP_ACCEPT' => 'application/json' }
first = JSON.parse(last_response.body)['record']['signin_allowed']
get "/api/invite/#{@token_pending_with_acct}", {}, { 'HTTP_ACCEPT' => 'application/json' }
second = JSON.parse(last_response.body)['record']['signin_allowed']
[[true, false].include?(first), first == second]
#=> [true, true]

## Response includes organization info
resp = JSON.parse(last_response.body)
record = resp['record']
[record['organization_name'], record['organization_id'].nil?]
#=> ['Enriched Test Org', false]

# ============================================================================
# CLEANUP
# ============================================================================

# Reset domain config to test defaults
OT.conf['features'] ||= {}
OT.conf.get('features')['domains'] = { 'enabled' => false, 'default' => nil, 'link_domains' => nil }
Onetime::Runtime.features = Onetime::Runtime.features.with(domains_enabled: false)
Onetime::Middleware::DomainStrategy.reset! if Onetime::Middleware::DomainStrategy.respond_to?(:reset!)

# Clean up auth test resources
@auth_test_domain.destroy! if @auth_test_domain
@auth_test_org.destroy! if @auth_test_org
@auth_test_owner.destroy! if @auth_test_owner

# Clean up test resources
@org.destroy! if @org
@owner.destroy! if @owner
@existing_user.destroy! if @existing_user
@accepted_user.destroy! if @accepted_user
