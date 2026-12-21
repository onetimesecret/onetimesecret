# try/features/incoming/put_incoming_config_recipients_try.rb
#
# frozen_string_literal: true

# Tests for PutIncomingConfig logic class: recipients preservation behavior.
#
# Bug fix coverage (#2865):
# 1. PUT with only `enabled` preserves existing recipients (the bug fix)
# 2. PUT with `recipients` explicitly provided updates them
# 3. PUT with empty `recipients: []` clears recipients
# 4. PUT with `recipients` null/undefined preserves existing
#
# These tests verify the API logic layer, not just the model layer.
# The key fix is checking `params.key?('recipients')` to distinguish:
# - "recipients was not sent" (preserve existing)
# - "recipients was sent as []" (explicitly clear)

require_relative '../../support/test_helpers'

OT.boot! :test, false

# Store original config and enable incoming feature
@original_conf = YAML.load(YAML.dump(OT.conf))

def enable_incoming_feature
  new_conf = YAML.load(YAML.dump(OT.conf))
  new_conf['features'] ||= {}
  new_conf['features']['incoming'] ||= {}
  new_conf['features']['incoming']['enabled'] = true
  OT.send(:conf=, new_conf)
end

def restore_original_config(original_conf)
  OT.send(:conf=, original_conf)
end

# Enable incoming feature for all tests
enable_incoming_feature

require 'api/domains/logic/base'
require 'api/domains/logic/incoming_config/base'
require 'api/domains/logic/incoming_config/put_incoming_config'

IncomingConfig = Onetime::CustomDomain::IncomingConfig
PutIncomingConfig = DomainsAPI::Logic::IncomingConfig::PutIncomingConfig

@ts = Familia.now.to_i
@entropy = SecureRandom.hex(4)

# --- SETUP: Create test fixtures ---

@test_email = "put_recip_#{@ts}_#{@entropy}@test.com"
@test_cust = Onetime::Customer.create!(email: @test_email)
@test_org = Onetime::Organization.create!("Put Recipients Test #{@ts}", @test_cust, "org_put_#{@ts}@test.com")

# Note: Billing is disabled in tests, so organizations get STANDALONE_ENTITLEMENTS
# which includes 'incoming_secrets' automatically.

@test_domain_display = "put-recip-#{@ts}-#{@entropy}.example.com"
@test_domain = Onetime::CustomDomain.create!(@test_domain_display, @test_org.objid)

# Helper to create a strategy result with domain metadata for API integration tests
def create_strategy_with_domain(customer, domain_fqdn, domain_strategy: :custom)
  session = MockSession.new
  org = customer.organization_instances.to_a.first
  org_context = {
    organization: org,
    organization_id: org.objid,
    expires_at: Familia.now.to_i + 300,
  }
  MockStrategyResult.new(
    session: session,
    user: customer,
    auth_method: 'session',
    metadata: {
      organization_context: org_context,
      domain_strategy: domain_strategy,
      display_domain: domain_fqdn,
    }
  )
end

# Create initial IncomingConfig with recipients for testing
@initial_recipients = [
  { email: 'alice@example.com', name: 'Alice' },
  { email: 'bob@example.com', name: 'Bob' }
]

@incoming_config = IncomingConfig.create!(
  domain_id: @test_domain.identifier,
  enabled: true,
  recipients: @initial_recipients
)

# --- PREREQUISITE TESTS ---

## Fixture: Test domain exists
@test_domain.exists?
#=> true

## Fixture: Initial config has 2 recipients
@incoming_config.recipients.size
#=> 2

## Fixture: Initial config is enabled
@incoming_config.enabled?
#=> true

## Fixture: Organization has incoming_secrets entitlement
@test_org.can?('incoming_secrets')
#=> true

# --- BUG FIX TEST: PUT with only `enabled` preserves existing recipients ---
# This is the primary bug fix test. Previously, toggling enabled would wipe recipients.

## PUT with only enabled=false preserves existing recipients
strategy = create_strategy_with_domain(@test_cust, @test_domain_display)
params = {
  'extid' => @test_domain.extid,
  'enabled' => false
  # Note: 'recipients' key is NOT present in params
}
logic = PutIncomingConfig.new(strategy, params)
logic.process_params
logic.raise_concerns
result = logic.process

# Verify enabled changed
reloaded = IncomingConfig.load(@test_domain.identifier)
reloaded.enabled?
#=> false

## Recipients preserved after enabled-only toggle
reloaded = IncomingConfig.load(@test_domain.identifier)
reloaded.recipients.size
#=> 2

## Recipients content preserved after enabled-only toggle
reloaded = IncomingConfig.load(@test_domain.identifier)
emails = reloaded.recipients.map { |r| r[:email] }.sort
emails
#=> ["alice@example.com", "bob@example.com"]

## PUT with only enabled=true preserves recipients (round-trip)
strategy = create_strategy_with_domain(@test_cust, @test_domain_display)
params = {
  'extid' => @test_domain.extid,
  'enabled' => true
  # Note: 'recipients' key is NOT present in params
}
logic = PutIncomingConfig.new(strategy, params)
logic.process_params
logic.raise_concerns
logic.process

reloaded = IncomingConfig.load(@test_domain.identifier)
[reloaded.enabled?, reloaded.recipients.size]
#=> [true, 2]

# --- EXPLICIT RECIPIENTS UPDATE TESTS ---

## PUT with recipients explicitly provided updates them
strategy = create_strategy_with_domain(@test_cust, @test_domain_display)
params = {
  'extid' => @test_domain.extid,
  'enabled' => true,
  'recipients' => [
    { 'email' => 'charlie@example.com', 'name' => 'Charlie' }
  ]
}
logic = PutIncomingConfig.new(strategy, params)
logic.process_params
logic.raise_concerns
logic.process

reloaded = IncomingConfig.load(@test_domain.identifier)
reloaded.recipients.size
#=> 1

## Recipients content updated when explicitly provided
reloaded = IncomingConfig.load(@test_domain.identifier)
reloaded.recipients.first[:email]
#=> "charlie@example.com"

# --- EMPTY RECIPIENTS ARRAY TEST ---

## PUT with empty recipients array clears recipients
strategy = create_strategy_with_domain(@test_cust, @test_domain_display)
params = {
  'extid' => @test_domain.extid,
  'enabled' => true,
  'recipients' => []  # Explicitly empty array
}
logic = PutIncomingConfig.new(strategy, params)
logic.process_params
logic.raise_concerns
logic.process

reloaded = IncomingConfig.load(@test_domain.identifier)
reloaded.recipients.size
#=> 0

## Enabled state preserved when recipients cleared
reloaded = IncomingConfig.load(@test_domain.identifier)
reloaded.enabled?
#=> true

# --- RESTORE RECIPIENTS FOR FURTHER TESTS ---

## Restore recipients for additional tests
@incoming_config = IncomingConfig.load(@test_domain.identifier)
@incoming_config.recipients = @initial_recipients
@incoming_config.save
@incoming_config.recipients.size
#=> 2

# --- MULTIPLE SEQUENTIAL TOGGLES ---

## Multiple enabled toggles without recipients in params preserve recipients
strategy = create_strategy_with_domain(@test_cust, @test_domain_display)

# First toggle: enabled -> disabled
logic = PutIncomingConfig.new(strategy, { 'extid' => @test_domain.extid, 'enabled' => false })
logic.process_params
logic.raise_concerns
logic.process

# Second toggle: disabled -> enabled
logic = PutIncomingConfig.new(strategy, { 'extid' => @test_domain.extid, 'enabled' => true })
logic.process_params
logic.raise_concerns
logic.process

# Third toggle: enabled -> disabled
logic = PutIncomingConfig.new(strategy, { 'extid' => @test_domain.extid, 'enabled' => false })
logic.process_params
logic.raise_concerns
logic.process

reloaded = IncomingConfig.load(@test_domain.identifier)
[reloaded.enabled?, reloaded.recipients.size]
#=> [false, 2]

# --- TIMESTAMP VERIFICATION ---

## Timestamp updated when only enabled changes (no recipients in params)
@incoming_config = IncomingConfig.load(@test_domain.identifier)
initial_updated = @incoming_config.updated.to_i
sleep 1.01 # Cross second boundary for integer timestamps

strategy = create_strategy_with_domain(@test_cust, @test_domain_display)
logic = PutIncomingConfig.new(strategy, { 'extid' => @test_domain.extid, 'enabled' => true })
logic.process_params
logic.raise_concerns
logic.process

reloaded = IncomingConfig.load(@test_domain.identifier)
reloaded.updated.to_i > initial_updated
#=> true

# --- NEW CONFIG CREATION TESTS ---
# Test that creating a new config still works correctly

## Setup: Create new domain without IncomingConfig
@new_domain_display = "new-config-#{@ts}-#{@entropy}.example.com"
@new_domain = Onetime::CustomDomain.create!(@new_domain_display, @test_org.objid)
@new_domain.exists?
#=> true

## PUT to create new config with enabled only (no recipients key)
strategy = create_strategy_with_domain(@test_cust, @new_domain_display)
params = {
  'extid' => @new_domain.extid,
  'enabled' => true
  # Note: 'recipients' key is NOT present
}
logic = PutIncomingConfig.new(strategy, params)
logic.process_params
logic.raise_concerns
logic.process

new_config = IncomingConfig.load(@new_domain.identifier)
[new_config.enabled?, new_config.recipients.size]
#=> [true, 0]

## PUT to create new config with both enabled and recipients
@another_domain_display = "another-config-#{@ts}-#{@entropy}.example.com"
@another_domain = Onetime::CustomDomain.create!(@another_domain_display, @test_org.objid)

strategy = create_strategy_with_domain(@test_cust, @another_domain_display)
params = {
  'extid' => @another_domain.extid,
  'enabled' => true,
  'recipients' => [
    { 'email' => 'new@example.com', 'name' => 'New' }
  ]
}
logic = PutIncomingConfig.new(strategy, params)
logic.process_params
logic.raise_concerns
logic.process

another_config = IncomingConfig.load(@another_domain.identifier)
[another_config.enabled?, another_config.recipients.size]
#=> [true, 1]

# --- #3095 REGRESSION: full-list PUT preserves originals when extended ---
# Before #3095, the admin form sent only newly added recipients and the PUT
# replaced the saved list, wiping the originals. The frontend now always
# sends the complete intended state (original + additions). This pair of
# assertions verifies that flow end-to-end at the Logic layer: start with
# two recipients, PUT a body containing those two PLUS one new entry, and
# all three must be present after save.

## Restore to known two-recipient state for the #3095 regression
@bug3095_config = IncomingConfig.load(@test_domain.identifier)
@bug3095_config.recipients = @initial_recipients
@bug3095_config.save
@bug3095_config.recipients.size
#=> 2

## PUT with the merged list (originals + one new) preserves all three
strategy = create_strategy_with_domain(@test_cust, @test_domain_display)
params = {
  'extid' => @test_domain.extid,
  'enabled' => true,
  'recipients' => @initial_recipients.map { |r| { 'email' => r[:email], 'name' => r[:name] } } +
                  [{ 'email' => 'newcomer@example.com', 'name' => 'Newcomer' }],
}
logic = PutIncomingConfig.new(strategy, params)
logic.process_params
logic.raise_concerns
logic.process

reloaded = IncomingConfig.load(@test_domain.identifier)
reloaded.recipients.map { |r| r[:email] }.sort
#=> ["alice@example.com", "bob@example.com", "newcomer@example.com"]

# --- RESPONSE FORMAT TESTS ---

## Response includes serialized config with recipients
strategy = create_strategy_with_domain(@test_cust, @test_domain_display)
params = {
  'extid' => @test_domain.extid,
  'enabled' => true
}
logic = PutIncomingConfig.new(strategy, params)
logic.process_params
logic.raise_concerns
@response_result = logic.process

@response_result[:record].key?(:recipients)
#=> true

## Response record includes enabled field
@response_result[:record].key?(:enabled)
#=> true

## PUT saves creation and reserved delivery settings and ignores a post_url parameter
strategy = create_strategy_with_domain(@test_cust, @test_domain_display)
params = {
  'extid' => @test_domain.extid, 'enabled' => true, 'max_ttl' => 60, 'passphrase_required' => true,
  'email_disabled' => true, 'post_url' => 'http://169.254.169.254/latest',
}
logic = PutIncomingConfig.new(strategy, params)
logic.raise_concerns
record = logic.process[:record]
[record.values_at(:max_ttl, :passphrase_required, :email_disabled), record.key?(:post_url),
 IncomingConfig.load(@test_domain.identifier).settings_json.include?('post_url')]
#=> [[60, true, true], false, false]

## Invalid settings do not replace the stored maximum
strategy = create_strategy_with_domain(@test_cust, @test_domain_display)
invalid = [{ 'max_ttl' => 59 }, { 'max_ttl' => 60.5 }, { 'max_ttl' => 2**53 }, { 'passphrase_required' => 'off' },
           { 'email_disabled' => 'yes' }]
invalid.all? do |change|
  logic = PutIncomingConfig.new(strategy, { 'extid' => @test_domain.extid, 'enabled' => true }.merge(change))
  begin
    logic.raise_concerns
    false
  rescue OT::FormError => ex
    ex.error_key == 'api.domains.errors.invalid_incoming_setting'
  end
end && IncomingConfig.load(@test_domain.identifier).settings[:max_ttl] == 60
#=> true

## The largest exact JSON integer round trips through a settings-only update
strategy = create_strategy_with_domain(@test_cust, @test_domain_display)
logic = PutIncomingConfig.new(strategy, { 'extid' => @test_domain.extid, 'max_ttl' => (2**53) - 1 })
logic.raise_concerns
logic.process[:record][:max_ttl]
#=> 9_007_199_254_740_991

## Explicit null clears a ceiling while omitted settings and recipients survive
strategy = create_strategy_with_domain(@test_cust, @test_domain_display)
logic = PutIncomingConfig.new(strategy, { 'extid' => @test_domain.extid, 'max_ttl' => nil })
logic.raise_concerns
record = logic.process[:record]
[record[:enabled], record[:max_ttl], record[:passphrase_required], record[:email_disabled], record[:recipients].size]
#=> [true, nil, true, true, 3]

## PUT validates normalized memo copy by code points and returns it alongside existing settings
strategy = create_strategy_with_domain(@test_cust, @test_domain_display)
params = {
  'extid' => @test_domain.extid, 'memo_label' => "<b>#{'📌' * 40}</b>",
  'memo_prompt' => " \u00a0#{'A' * 80}  ", 'memo_required' => true,
}
logic = PutIncomingConfig.new(strategy, params)
logic.raise_concerns
logic.process[:record].values_at(:enabled, :passphrase_required, :memo_label, :memo_prompt, :memo_required)
#=> [true, true, '📌' * 40, 'A' * 80, true]

## A rejected update leaves the stored settings intact
strategy = create_strategy_with_domain(@test_cust, @test_domain_display)
invalid = [{ 'memo_label' => '📌' * 41 }, { 'memo_prompt' => 'A' * 81 }, { 'memo_required' => 'false' },
           { 'memo_required' => nil }, { 'memo_label' => 123 }, { 'memo_prompt' => ['ticket'] }]
stored = IncomingConfig.load(@test_domain.identifier).settings
invalid.all? do |change|
  logic = PutIncomingConfig.new(strategy, { 'extid' => @test_domain.extid }.merge(change))
  begin
    logic.raise_concerns
    false
  rescue OT::FormError => ex
    ex.error_key == 'api.domains.errors.invalid_incoming_setting' && ex.field == change.keys.first.to_sym
  end
end && IncomingConfig.load(@test_domain.identifier).settings == stored
#=> true

## Blank and null copy clear overrides while the omitted requirement stays set
strategy = create_strategy_with_domain(@test_cust, @test_domain_display)
params = { 'extid' => @test_domain.extid, 'memo_label' => "\u00a0 <b></b>", 'memo_prompt' => nil }
logic = PutIncomingConfig.new(strategy, params)
logic.raise_concerns
logic.process[:record].values_at(:memo_label, :memo_prompt, :memo_required)
#=> [nil, nil, true]

# --- TEARDOWN ---

## Cleanup test fixtures
begin
  restore_original_config(@original_conf)
  IncomingConfig.find_by_domain_id(@test_domain.identifier)&.destroy!
  IncomingConfig.find_by_domain_id(@new_domain.identifier)&.destroy!
  IncomingConfig.find_by_domain_id(@another_domain.identifier)&.destroy!
  @test_domain.destroy!
  @new_domain.destroy!
  @another_domain.destroy!
  @test_org.destroy!
  @test_cust.destroy!
  true
rescue => e
  "cleanup_error: #{e.class}: #{e.message}"
end
#=> true
