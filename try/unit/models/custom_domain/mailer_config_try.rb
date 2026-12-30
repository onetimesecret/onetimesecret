# try/unit/models/custom_domain/mailer_config_try.rb
#
# frozen_string_literal: true

# Integration tests for CustomDomain::MailerConfig model
#
# Covers:
#   - MailerConfig creation with valid attributes
#   - Validation (missing domain_id, missing provider, invalid provider, missing from_address)
#   - update_from_address clears verified_at and resets verification_status
#   - CustomDomain forward navigation (sso_config, mailer_config, sso_config?, mailer_config?)
#   - Provider type validation against PROVIDER_TYPES constant
#   - enabled? and verified? boolean methods
#   - safe_dump_fields mail_configured and mail_enabled

require_relative '../../../support/test_models'

# effective_provider falls back to the installation-level resolver in the
# mail layer, so it must be loaded for those cases.
require 'onetime/mail/mailer'

OT.boot! :test

# Configure Familia encryption with known test keys.
# OT.boot! derives keys from config secret_key via HKDF, but encrypted_field
# round-trip tests need explicit key setup (same pattern as SsoConfig RSpec).
@key_v1 = 'test_encryption_key_32bytes_ok!!'
@key_v2 = 'another_test_key_for_testing_!!'

# Tryouts share a single process, so global Familia config set here leaks
# into every file that runs after this one. Capture originals for teardown.
@original_encryption_keys = Familia.config.encryption_keys
@original_key_version = Familia.config.current_key_version
@original_personalization = Familia.config.encryption_personalization

Familia.configure do |config|
  config.encryption_keys = {
    v1: Base64.strict_encode64(@key_v1),
    v2: Base64.strict_encode64(@key_v2),
  }
  config.current_key_version = :v1
  config.encryption_personalization = 'MailerConfigTest'
end

Familia.dbclient.flushdb
OT.info "Cleaned Redis for MailerConfig test run"

@ts = Familia.now.to_i
@entropy = SecureRandom.hex(4)
@owner = Onetime::Customer.create!(email: "mc_owner_#{@ts}_#{@entropy}@test.com")
@org = Onetime::Organization.create!("MC Test Org #{@ts}", @owner, "mc_#{@ts}@test.com")
@domain = Onetime::CustomDomain.create!("mc-test-#{@ts}.example.com", @org.objid)

# --- Creation ---

## MailerConfig.create! with valid attributes returns MailerConfig
@config = Onetime::CustomDomain::MailerConfig.create!(
  domain_id: @domain.identifier,
  provider: 'ses',
  from_name: 'Test Sender',
  from_address: 'noreply@mc-test.example.com',
  reply_to: 'support@mc-test.example.com',
  api_key: 'test-api-key-abc123'
)
@config.class
#=> Onetime::CustomDomain::MailerConfig

## Created config has correct domain_id
@config.domain_id
#=> @domain.identifier

## Created config has correct provider
@config.provider
#=> 'ses'

## Created config has correct from_name
@config.from_name
#=> 'Test Sender'

## Created config has correct from_address
@config.from_address
#=> 'noreply@mc-test.example.com'

## Created config has correct reply_to
@config.reply_to
#=> 'support@mc-test.example.com'

# TODO: Encrypted api_key round-trip assertion — needs investigation into
# Familia encryption key configuration for tryouts. Separate ticket.
# Onetime::CustomDomain::MailerConfig.find_by_domain_id(@domain.identifier).api_key.reveal { it }
# #=> 'test-api-key-abc123'

## Created config defaults enabled to false
@config.enabled
#=> 'false'

## Created config defaults verification_status to pending
@config.verification_status
#=> 'pending'

## Created config has timestamps set
[@config.created.to_i > 0, @config.updated.to_i > 0]
#=> [true, true]

## Created config persists in Redis (can be reloaded)
@reloaded = Onetime::CustomDomain::MailerConfig.find_by_domain_id(@domain.identifier)
@reloaded.nil?
#=> false

## Reloaded config preserves provider
@reloaded.provider
#=> 'ses'

## Reloaded config preserves from_address
@reloaded.from_address
#=> 'noreply@mc-test.example.com'

# --- Duplicate prevention ---

## create! raises when config already exists for domain
begin
  Onetime::CustomDomain::MailerConfig.create!(
    domain_id: @domain.identifier,
    provider: 'smtp',
    from_address: 'other@example.com'
  )
  'unexpected_success'
rescue Onetime::Problem => e
  e.message
end
#=> 'Mailer config already exists for this domain'

# --- Validation: missing domain_id ---

## create! raises when domain_id is empty
begin
  Onetime::CustomDomain::MailerConfig.create!(
    domain_id: '',
    provider: 'ses',
    from_address: 'test@example.com'
  )
  'unexpected_success'
rescue Onetime::Problem => e
  e.message
end
#=> 'domain_id is required'

## create! raises when domain_id is nil
begin
  Onetime::CustomDomain::MailerConfig.create!(
    domain_id: nil,
    provider: 'ses',
    from_address: 'test@example.com'
  )
  'unexpected_success'
rescue Onetime::Problem => e
  e.message
end
#=> 'domain_id is required'

# --- Validation: provider ---

## create! succeeds when provider is omitted (resolved from installation config)
@domain_noprov = Onetime::CustomDomain.create!("mc-noprov-#{@ts}.example.com", @org.objid)
@config_noprov = Onetime::CustomDomain::MailerConfig.create!(
  domain_id: @domain_noprov.identifier,
  from_address: 'test@example.com'
)
@config_noprov.provider.to_s.empty?
#=> true

## create! raises when provider is invalid
@domain_badprov = Onetime::CustomDomain.create!("mc-badprov-#{@ts}.example.com", @org.objid)
begin
  Onetime::CustomDomain::MailerConfig.create!(
    domain_id: @domain_badprov.identifier,
    provider: 'mailchimp',
    from_address: 'test@example.com'
  )
  'unexpected_success'
rescue Onetime::Problem => e
  e.message.include?('provider must be one of')
end
#=> true

# --- Resolution: effective_provider ---

## effective_provider returns the config's provider when set
@config.effective_provider
#=> 'ses'

## effective_provider falls back to the installation sender provider when unset
@config_noprov.effective_provider == Onetime::Mail::Mailer.determine_sender_provider
#=> true

## effective_provider normalizes casing and whitespace at the source
@config_noprov.provider = '  SES  '
@config_noprov.effective_provider
#=> 'ses'

# --- Validation: from_address ---

## create! raises when from_address is missing
@domain_noaddr = Onetime::CustomDomain.create!("mc-noaddr-#{@ts}.example.com", @org.objid)
begin
  Onetime::CustomDomain::MailerConfig.create!(
    domain_id: @domain_noaddr.identifier,
    provider: 'ses'
  )
  'unexpected_success'
rescue Onetime::Problem => e
  e.message.include?('from_address is required')
end
#=> true

# --- PROVIDER_TYPES constant ---

## PROVIDER_TYPES includes all expected providers
Onetime::CustomDomain::MailerConfig::PROVIDER_TYPES.sort
#=> %w[lettermint mailkube sendgrid ses smtp smtp2go].sort

## PROVIDER_TYPES is frozen
Onetime::CustomDomain::MailerConfig::PROVIDER_TYPES.frozen?
#=> true

# --- validation_errors method ---

## validation_errors returns empty array for valid config
@config.validation_errors
#=> []

## validation_errors detects missing domain_id
mc = Onetime::CustomDomain::MailerConfig.new
mc.provider = 'ses'
mc.from_address = 'x@test.com'
mc.validation_errors.include?('domain_id is required')
#=> true

## validation_errors detects invalid provider
mc2 = Onetime::CustomDomain::MailerConfig.new
mc2.domain_id = 'some-id'
mc2.provider = 'invalid'
mc2.from_address = 'x@test.com'
mc2.validation_errors.include?('provider must be one of: smtp, ses, sendgrid, lettermint, smtp2go, mailkube')
#=> true

# --- enabled? and verified? boolean methods ---

## enabled? returns false by default
@config.enabled?
#=> false

## enabled? returns true when enabled is 'true'
@config.enabled = 'true'
@config.save
@config.enabled?
#=> true

## enabled? returns false for non-true string
@config.enabled = 'false'
@config.save
@config.enabled?
#=> false

## verified? returns false when status is pending
@config.verified?
#=> false

## verified? returns true when verification_status is verified
@config.verification_status = 'verified'
@config.save
@config.verified?
#=> true

## verified? returns false when status is failed
@config.verification_status = 'failed'
@config.save
@config.verified?
#=> false

# --- update_from_address clears verified_at ---

## Setup: mark as verified first, with both check outcomes stored
@config.verification_status = 'verified'
@config.verified_at = Familia.now.to_i.to_s
@config.dns_verified = 'true'
@config.provider_verified = 'true'
@config.save
[@config.verified?, @config.verified_at.to_s.empty?]
#=> [true, false]

## update_from_address resets verification_status to pending
@config.update_from_address('new-sender@mc-test.example.com')
@config.verification_status
#=> 'pending'

## update_from_address clears verified_at
@config.verified_at.to_s.empty? || @config.verified_at.nil?
#=> true

## update_from_address sets the new from_address
@config.from_address
#=> 'new-sender@mc-test.example.com'

## update_from_address updates the updated timestamp
@config.updated.to_i > 0
#=> true

## update_from_address persists changes (reload from Redis)
@reloaded_after_update = Onetime::CustomDomain::MailerConfig.find_by_domain_id(@domain.identifier)
@reloaded_after_update.from_address
#=> 'new-sender@mc-test.example.com'

## Reloaded config has pending verification_status after address change
@reloaded_after_update.verification_status
#=> 'pending'

## update_from_address clears both check outcomes (they were the old address's)
[@reloaded_after_update.dns_verified, @reloaded_after_update.provider_verified].map { |value| @reloaded_after_update.parse_boolean_field(value) }
#=> [nil, nil]

# --- computed_verification_status: verified needs two completed checks ---
#
# An outcome field keeps what the last finished check stored. Beside a
# check that failed (the worker crashed, or its message was rejected) or
# that has no status, it is not that check's result, so it does not count
# toward 'verified'.

## Setup: a builder for a config in a given check state (never saved)
@status_for = lambda do |dns_status, dns_ok, provider_status, provider_ok|
  Onetime::CustomDomain::MailerConfig.new(
    domain_id: 'status-only',
    dns_check_status: dns_status,
    dns_verified: dns_ok,
    provider_check_status: provider_status,
    provider_verified: provider_ok,
  ).computed_verification_status
end
@status_for.call('completed', 'true', 'completed', 'true')
#=> 'verified'

## A true DNS outcome beside a failed DNS check is not verified
@status_for.call('failed', 'true', 'completed', 'true')
#=> 'failed'

## A true provider outcome beside a failed provider check is not verified
@status_for.call('completed', 'true', 'failed', 'true')
#=> 'failed'

## Two true outcomes beside two failed checks are not verified
@status_for.call('failed', 'true', 'failed', 'true')
#=> 'failed'

## Two true outcomes with a check that has no status are not verified
[@status_for.call(nil, 'true', 'completed', 'true'), @status_for.call('completed', 'true', nil, 'true'), @status_for.call(nil, 'true', nil, 'true')]
#=> ['pending', 'pending', 'pending']

## A check that is queued or processing still reads as pending
[@status_for.call('processing', 'true', 'completed', 'true'), @status_for.call('completed', 'true', 'queued', 'true')]
#=> ['pending', 'pending']

## A false outcome reads as failed, whatever the statuses
[@status_for.call('completed', 'false', 'completed', 'true'), @status_for.call(nil, 'true', nil, 'false')]
#=> ['failed', 'failed']

## Two finished checks with an unknown outcome read as failed
[@status_for.call('completed', nil, 'completed', 'true'), @status_for.call('completed', 'true', 'failed', nil)]
#=> ['failed', 'failed']

## derive_verification_status follows: a failed check beside two true outcomes derives failed
@derived = Onetime::CustomDomain::MailerConfig.new(
  domain_id: 'status-only',
  dns_check_status: 'failed',
  dns_verified: 'true',
  provider_check_status: 'completed',
  provider_verified: 'true',
  verification_status: 'pending',
)
[@derived.derive_verification_status, @derived.verified?]
#=> ['failed', false]

# --- derive_verification_status: a verified sender keeps its last known good state ---
#
# A recheck that is still running, or that ended without an answer, does not
# say that the sender stopped being valid. A definite no does.

## Setup: a builder for a config with a stored status and two checks (never saved)
# Returns what derive_verification_status returns, the status after it, and
# whether the last check is reported as inconclusive.
@derive_from = lambda do |stored_status, dns_status, dns_ok, provider_status, provider_ok|
  config = Onetime::CustomDomain::MailerConfig.new(
    domain_id: 'status-only',
    verification_status: stored_status,
    dns_check_status: dns_status,
    dns_verified: dns_ok,
    provider_check_status: provider_status,
    provider_verified: provider_ok,
  )
  [config.derive_verification_status, config.verification_status, config.last_check_inconclusive?]
end
@derive_from.call('verified', 'completed', 'true', 'completed', 'true')
#=> ['verified', 'verified', false]

## Verified: a check that got no answer keeps it
[@derive_from.call('verified', 'completed', nil, 'completed', 'true'), @derive_from.call('verified', 'completed', 'true', 'completed', nil)]
#=> [['verified', 'verified', true]] * 2

## Verified: a check that failed to finish keeps it
[@derive_from.call('verified', 'failed', nil, 'completed', 'true'), @derive_from.call('verified', 'failed', 'true', 'failed', nil)]
#=> [['verified', 'verified', true]] * 2

## Verified: a running recheck keeps it, and there is no final status yet
[@derive_from.call('verified', 'completed', nil, 'queued', nil), @derive_from.call('verified', 'processing', nil, 'completed', 'true')]
#=> [[nil, 'verified', false]] * 2

## Verified: a definite no from either check demotes it
[@derive_from.call('verified', 'completed', 'false', 'completed', 'true'), @derive_from.call('verified', 'completed', nil, 'completed', 'false')]
#=> [['failed', 'failed', false]] * 2

## Verified: a definite no demotes it at once, while the other check still runs
[@derive_from.call('verified', 'completed', 'false', 'queued', nil), @derive_from.call('verified', 'processing', nil, 'completed', 'false')]
#=> [[nil, 'pending', false]] * 2

## Never verified, or no longer: a check that got no answer does not verify it
%w[pending failed].map { |stored| @derive_from.call(stored, 'completed', nil, 'completed', 'true') }
#=> [['failed', 'failed', false]] * 2

## Never verified, or no longer: the status waits for both checks, as before
%w[pending failed].map { |stored| @derive_from.call(stored, 'completed', 'false', 'queued', nil) }
#=> [[nil, 'pending', false], [nil, 'failed', false]]

## A verified config from before the checks had a status is not reported as inconclusive
@derive_from.call('verified', nil, nil, nil, nil)
#=> [nil, 'verified', false]

# --- dns_outcome: the DNS check's answer from its per-record facts ---

## Every checked record matched
Onetime::CustomDomain::MailerConfig.dns_outcome([{ 'value_matches' => true }, { value_matches: true }])
#=> true

## A record that is missing, has another value or occurs twice is a definite no
[nil, 'ambiguous_record_set'].map do |error|
  Onetime::CustomDomain::MailerConfig.dns_outcome([{ 'value_matches' => true }, { 'value_matches' => false, 'error' => error }])
end
#=> [false, false]

## A record nobody answered for leaves the outcome unknown
['timeout', 'stream closed'].map do |error|
  Onetime::CustomDomain::MailerConfig.dns_outcome([{ 'value_matches' => true }, { 'value_matches' => false, 'error' => error }])
end
#=> [nil, nil]

## A definite no for one record counts, whatever the others got
Onetime::CustomDomain::MailerConfig.dns_outcome([{ 'value_matches' => false, 'error' => 'timeout' }, { 'value_matches' => false, 'error' => nil }])
#=> false

## No checked record is not a pass
[Onetime::CustomDomain::MailerConfig.dns_outcome([]), Onetime::CustomDomain::MailerConfig.dns_outcome(nil)]
#=> [false, false]

# --- Class methods: find_by_domain_id, exists_for_domain? ---

## find_by_domain_id returns config for existing domain
Onetime::CustomDomain::MailerConfig.find_by_domain_id(@domain.identifier).nil?
#=> false

## find_by_domain_id returns nil for non-existent domain
Onetime::CustomDomain::MailerConfig.find_by_domain_id('nonexistent-domain-id').nil?
#=> true

## find_by_domain_id returns nil for empty string
Onetime::CustomDomain::MailerConfig.find_by_domain_id('').nil?
#=> true

## find_by_domain_id returns nil for nil
Onetime::CustomDomain::MailerConfig.find_by_domain_id(nil).nil?
#=> true

## exists_for_domain? returns true for domain with config
Onetime::CustomDomain::MailerConfig.exists_for_domain?(@domain.identifier)
#=> true

## exists_for_domain? returns false for domain without config
@domain_no_config = Onetime::CustomDomain.create!("mc-noconfig-#{@ts}.example.com", @org.objid)
Onetime::CustomDomain::MailerConfig.exists_for_domain?(@domain_no_config.identifier)
#=> false

## exists_for_domain? returns false for empty string
Onetime::CustomDomain::MailerConfig.exists_for_domain?('')
#=> false

## exists_for_domain? returns false for nil
Onetime::CustomDomain::MailerConfig.exists_for_domain?(nil)
#=> false

# --- delete_for_domain! ---

## Setup: create a config to delete
@domain_to_delete = Onetime::CustomDomain.create!("mc-del-#{@ts}.example.com", @org.objid)
@del_config = Onetime::CustomDomain::MailerConfig.create!(
  domain_id: @domain_to_delete.identifier,
  provider: 'smtp',
  from_address: 'del@example.com'
)
Onetime::CustomDomain::MailerConfig.exists_for_domain?(@domain_to_delete.identifier)
#=> true

## delete_for_domain! returns true when config exists
Onetime::CustomDomain::MailerConfig.delete_for_domain!(@domain_to_delete.identifier)
#=> true

## delete_for_domain! actually removes the config
Onetime::CustomDomain::MailerConfig.exists_for_domain?(@domain_to_delete.identifier)
#=> false

## delete_for_domain! returns false for non-existent domain
Onetime::CustomDomain::MailerConfig.delete_for_domain!('nonexistent-id')
#=> false

## delete_for_domain! returns false for empty string
Onetime::CustomDomain::MailerConfig.delete_for_domain!('')
#=> false

# --- CustomDomain forward navigation ---

## domain.mailer_config returns the MailerConfig instance
@nav_config = @domain.mailer_config
@nav_config.class
#=> Onetime::CustomDomain::MailerConfig

## domain.mailer_config returns config with correct domain_id
@nav_config.domain_id
#=> @domain.identifier

## domain.mailer_config? returns true when config exists
@domain.mailer_config?
#=> true

## domain without config: mailer_config returns nil
@domain_no_config.mailer_config.nil?
#=> true

## domain without config: mailer_config? returns false
@domain_no_config.mailer_config?
#=> false

## domain.sso_config returns nil when no SSO config exists
@domain.sso_config.nil?
#=> true

## domain.sso_config? returns false when no SSO config exists
@domain.sso_config?
#=> false

## After creating SSO config, sso_config returns it
@sso = Onetime::CustomDomain::SsoConfig.create!(
  domain_id: @domain.identifier,
  provider_type: 'oidc',
  client_id: 'test-client',
  client_secret: 'test-secret',
  issuer: 'https://auth.example.com',
  display_name: 'Test SSO'
)
@domain.sso_config.class
#=> Onetime::CustomDomain::SsoConfig

## domain.sso_config? returns true after SSO config exists
@domain.sso_config?
#=> true

# --- MailerConfig reverse navigation ---

## custom_domain returns the parent CustomDomain
@config.custom_domain.class
#=> Onetime::CustomDomain

## custom_domain returns the correct domain
@config.custom_domain.identifier
#=> @domain.identifier

# --- Entitlement rename: custom_mail_sender ---

## STANDALONE_ENTITLEMENTS includes custom_mail_sender (renamed from custom_mail_defaults)
Onetime::Models::Features::WithPlanEntitlements::STANDALONE_ENTITLEMENTS.include?('custom_mail_sender')
#=> true

## STANDALONE_ENTITLEMENTS does not include old name custom_mail_defaults
Onetime::Models::Features::WithPlanEntitlements::STANDALONE_ENTITLEMENTS.include?('custom_mail_defaults')
#=> false

# --- Create with each valid provider type ---

## ses provider is accepted
@domain_ses = Onetime::CustomDomain.create!("mc-ses-#{@ts}.example.com", @org.objid)
@cfg_ses = Onetime::CustomDomain::MailerConfig.create!(
  domain_id: @domain_ses.identifier, provider: 'ses', from_address: 'a@ses.com')
@cfg_ses.provider
#=> 'ses'

## smtp provider is accepted
@domain_smtp = Onetime::CustomDomain.create!("mc-smtp-#{@ts}.example.com", @org.objid)
@cfg_smtp = Onetime::CustomDomain::MailerConfig.create!(
  domain_id: @domain_smtp.identifier, provider: 'smtp', from_address: 'a@smtp.com')
@cfg_smtp.provider
#=> 'smtp'

## sendgrid provider is accepted
@domain_sg = Onetime::CustomDomain.create!("mc-sg-#{@ts}.example.com", @org.objid)
@cfg_sg = Onetime::CustomDomain::MailerConfig.create!(
  domain_id: @domain_sg.identifier, provider: 'sendgrid', from_address: 'a@sg.com')
@cfg_sg.provider
#=> 'sendgrid'

## lettermint provider is accepted
@domain_lm = Onetime::CustomDomain.create!("mc-lm-#{@ts}.example.com", @org.objid)
@cfg_lm = Onetime::CustomDomain::MailerConfig.create!(
  domain_id: @domain_lm.identifier, provider: 'lettermint', from_address: 'a@lm.com')
@cfg_lm.provider
#=> 'lettermint'

## smtp2go provider is accepted
@domain_s2g = Onetime::CustomDomain.create!("mc-s2g-#{@ts}.example.com", @org.objid)
@cfg_s2g = Onetime::CustomDomain::MailerConfig.create!(
  domain_id: @domain_s2g.identifier, provider: 'smtp2go', from_address: 'a@s2g.com')
@cfg_s2g.provider
#=> 'smtp2go'

# --- enabled flag via create! ---

## create! with enabled: true stores 'true'
@domain_en = Onetime::CustomDomain.create!("mc-en-#{@ts}.example.com", @org.objid)
@cfg_en = Onetime::CustomDomain::MailerConfig.create!(
  domain_id: @domain_en.identifier, provider: 'ses', from_address: 'a@en.com', enabled: true)
@cfg_en.enabled?
#=> true

## create! with enabled: false stores 'false'
@domain_dis = Onetime::CustomDomain.create!("mc-dis-#{@ts}.example.com", @org.objid)
@cfg_dis = Onetime::CustomDomain::MailerConfig.create!(
  domain_id: @domain_dis.identifier, provider: 'ses', from_address: 'a@dis.com', enabled: false)
@cfg_dis.enabled?
#=> false

# --- provisioned? and required_dns_records ---

## provisioned? returns false when dns_records is nil
@domain_prov = Onetime::CustomDomain.create!("mc-prov-#{@ts}.example.com", @org.objid)
@domain_prov.ownership_verified   = true
@domain_prov.verified_by_override = true # no proof of the sender domain needed
@domain_prov.save
@cfg_prov = Onetime::CustomDomain::MailerConfig.create!(
  domain_id: @domain_prov.identifier, provider: 'ses', from_address: "a@mc-prov-#{@ts}.example.com")
@cfg_prov.provisioned?
#=> false

## required_dns_records returns empty array when not provisioned
@cfg_prov.required_dns_records
#=> []

## provisioned? returns true when dns_records has records
@dns_records_data = [
  { type: 'CNAME', name: 'abc123._domainkey', value: 'abc123.dkim.amazonses.com' },
  { type: 'CNAME', name: 'def456._domainkey', value: 'def456.dkim.amazonses.com' },
]
@cfg_prov.dns_records = @dns_records_data
@cfg_prov.save
@cfg_prov.provisioned?
#=> true

## required_dns_records returns records with status when provisioned
@result = @cfg_prov.required_dns_records
@result.size
#=> 2

## required_dns_records includes type field (string keys)
@result.first['type']
#=> 'CNAME'

## required_dns_records includes name field (string keys)
@result.first['name']
#=> 'abc123._domainkey'

## required_dns_records includes value field (string keys)
@result.first['value']
#=> 'abc123.dkim.amazonses.com'

## required_dns_records includes status from verification_status
@result.first['status']
#=> 'pending'

## required_dns_records reflects updated verification_status
@cfg_prov.verification_status = 'verified'
@cfg_prov.save
@cfg_prov.required_dns_records.first['status']
#=> 'verified'

## required_dns_records handles string keys in stored data
@cfg_prov.dns_records = [
  { 'type' => 'TXT', 'name' => 'spf.example.com', 'value' => 'v=spf1 include:amazonses.com ~all' },
]
@cfg_prov.save
@cfg_prov.required_dns_records.first['type']
#=> 'TXT'

## required_dns_records uses string keys consistently
@cfg_prov.dns_records = [
  { 'type' => 'CNAME', 'name' => 'mixed._domainkey', 'value' => 'mixed.dkim.amazonses.com' },
]
@cfg_prov.save
@cfg_prov.required_dns_records.first['name']
#=> 'mixed._domainkey'

## provisioned? returns false for empty array
@cfg_prov.dns_records = []
@cfg_prov.save
@cfg_prov.provisioned?
#=> false

## required_dns_records returns empty array for empty dns_records
@cfg_prov.required_dns_records
#=> []

# Teardown
Familia.dbclient.flushdb

# Restore original Familia encryption config to avoid polluting other test files
Familia.configure do |config|
  config.encryption_keys = @original_encryption_keys if @original_encryption_keys
  config.current_key_version = @original_key_version if @original_key_version
  config.encryption_personalization = @original_personalization if @original_personalization
end
