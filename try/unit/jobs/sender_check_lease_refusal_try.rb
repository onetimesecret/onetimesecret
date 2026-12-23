# try/unit/jobs/sender_check_lease_refusal_try.rb
#
# frozen_string_literal: true

# A sender check message refused at the lease takeover limit closes the
# check it was running.
#
# The DNS record check and domain validation workers take the processing
# lease before they load the MailerConfig. A redelivery past
# BaseWorker::MAX_LEASE_TAKEOVERS is refused there, so the worker has no
# record in hand when it rejects the message. An earlier delivery of the
# same message had marked the check as processing; these cases run the real
# workers against a stored record and a real claim key to show the check
# ends as failed, and that a check which has finished since is left alone.
#
# The refused message produced no outcome. The outcome field beside the
# check is what an earlier check stored (the worker's processing mark does
# not clear it), so closing the check also clears that field: two stored
# "true" outcomes beside two terminal statuses would derive 'verified'.
#
# A message carries the mark of the check request that queued it. The last
# section covers a refused message of an earlier request: it leaves the
# newer request's check alone, and it did not put that check back to
# processing when it ran. A message without a mark, and a record without
# one, behave as in the sections before it.

require_relative '../../support/test_logic'
require 'securerandom'
require 'time'

OT.boot! :test

require 'onetime/jobs/queues/config'
require 'onetime/jobs/workers/dns_record_check_worker'
require 'onetime/jobs/workers/domain_validation_worker'
require 'onetime/models/custom_domain/mailer_config'
require 'api/domains/logic/base'
require 'api/domains/logic/sender_config/validate_sender_config'

@workers   = Onetime::Jobs::Workers
@lifecycle = @workers::JobLifecycle
@timestamp = Familia.now.to_i
@entropy   = SecureRandom.hex(4)
@owner     = Onetime::Customer.create!(email: "lease_owner_#{@timestamp}_#{@entropy}@test.com")
@org       = Onetime::Organization.create!("Lease Refusal Org #{@timestamp}", @owner, "lease_#{@timestamp}@test.com")
@domain    = Onetime::CustomDomain.create!("lease-refusal-#{@timestamp}.example.com", @org.objid)

Onetime::CustomDomain::MailerConfig.create!(
  domain_id: @domain.identifier,
  provider: 'ses',
  from_name: 'Lease Refusal Sender',
  from_address: "noreply@lease-refusal-#{@timestamp}.example.com",
)

@delivery   = Struct.new(:delivery_tag, :routing_key, :redelivered) do
  def redelivered?
    redelivered
  end
end
@properties = Struct.new(:message_id, :headers)
@payload    = { domain_id: @domain.identifier, requested_at: Time.now.utc.iso8601 }.to_json

@stored = -> { Onetime::CustomDomain::MailerConfig.find_by_domain_id(@domain.identifier) }

# Puts the stored record in the given state.
@given = lambda do |fields|
  Onetime::CustomDomain::MailerConfig.update_for_domain!(@domain.identifier) do |config|
    fields.each { |name, value| config.public_send(:"#{name}=", value) }
  end
end

# Leaves the message's claim as its last allowed takeover left it, then
# delivers the message once more as a redelivery.
@redeliver_past_the_limit = lambda do |worker_class, payload = @payload|
  message_id = SecureRandom.uuid
  takeovers  = "#{@workers::BaseWorker::CLAIM_PROCESSING}:#{@workers::BaseWorker::MAX_LEASE_TAKEOVERS}"
  Familia.dbclient.set(Onetime::Jobs::QueueConfig.processing_claim_key(message_id), takeovers, ex: 600)

  worker_class.new.work_with_params(
    payload,
    @delivery.new(1, worker_class::QUEUE_NAME, true),
    @properties.new(message_id, nil),
  )
end

# The payload of a message queued for the check request +request_id+.
@payload_of = lambda do |request_id|
  { domain_id: @domain.identifier, check_request_id: request_id, requested_at: Time.now.utc.iso8601 }.to_json
end

# A worker process that is killed while it runs the check: not a
# StandardError, so no rescue in the worker sees it.
@killed = Class.new(Exception)

# Delivers the message to a worker that is killed once it has started the
# check (with_retry wraps the lookups of both workers).
@die_during = lambda do |worker_class, payload|
  killed = @killed
  worker = worker_class.new
  worker.define_singleton_method(:with_retry) { |**| raise killed }
  worker.work_with_params(
    payload,
    @delivery.new(1, worker_class::QUEUE_NAME, true),
    @properties.new(SecureRandom.uuid, nil),
  )
rescue @killed
  :killed
end

# Delivers the message to a worker whose check ends with an unexpected
# error. +meanwhile+ runs first: what another worker writes while this one
# is still busy.
@fail_during = lambda do |worker_class, payload, meanwhile = nil|
  worker = worker_class.new
  worker.define_singleton_method(:with_retry) do |**|
    meanwhile&.call
    raise 'check broke'
  end
  worker.work_with_params(
    payload,
    @delivery.new(1, worker_class::QUEUE_NAME, true),
    @properties.new(SecureRandom.uuid, nil),
  )
end

# What a check request writes before its messages are queued
# (ValidateSenderConfig#process).
@request_check = lambda do |request_id|
  @given.call(
    verification_status: 'pending',
    dns_check_request_id: request_id,
    dns_check_status: @lifecycle::QUEUED,
    dns_verified: nil,
    dns_check_completed_at: '',
    provider_check_request_id: request_id,
    provider_check_status: @lifecycle::QUEUED,
    provider_verified: nil,
    provider_check_completed_at: '',
    last_error: nil,
  )
end

# What a check request keeps of the record it resets, for its rollback.
@replaced_by_request = lambda do |config|
  fields = DomainsAPI::Logic::SenderConfig::ValidateSenderConfig::VERIFICATION_RESET_FIELDS
  [:from_address, *fields].to_h { |name| [name, config.public_send(name)] }
end

# The rollback of a check request whose second message could not be queued
# (ValidateSenderConfig#rollback_reset), to the values in +previous+.
@roll_back_to = lambda do |previous|
  logic = DomainsAPI::Logic::SenderConfig::ValidateSenderConfig.allocate
  logic.instance_variable_set(:@custom_domain, @domain)
  logic.instance_variable_set(:@mailer_config, @stored.call)
  logic.send(:rollback_reset, Onetime::CustomDomain::MailerConfig, previous, nil)
end

# Each check's message finishing with a pass, in the workers' own write.
@finish_dns = lambda do
  Onetime::CustomDomain::MailerConfig.record_job_result!(@domain.identifier, @stored.call.from_address) do |config|
    config.dns_verified           = true
    config.dns_check_status       = @lifecycle::COMPLETED
    config.dns_check_completed_at = Familia.now.to_i
    config.derive_verification_status
  end
end
@finish_provider = lambda do
  Onetime::CustomDomain::MailerConfig.record_job_result!(@domain.identifier, @stored.call.from_address) do |config|
    config.provider_verified           = true
    config.provider_check_status       = @lifecycle::COMPLETED
    config.provider_check_completed_at = Familia.now.to_i
    config.derive_verification_status
  end
end

@dns_state = lambda do
  config = @stored.call
  [config.dns_check_status, config.parse_boolean_field(config.dns_verified), config.verification_status, config.last_error.to_s]
end
@provider_state = lambda do
  config = @stored.call
  [config.provider_check_status, config.parse_boolean_field(config.provider_verified), config.verification_status, config.last_error.to_s]
end

# --- DNS record check ---

## A refused DNS check message is rejected to the DLQ
@given.call(
  dns_check_status: @lifecycle::PROCESSING,
  dns_verified: nil,
  provider_check_status: @lifecycle::COMPLETED,
  provider_verified: true,
  verification_status: 'pending',
  last_error: nil,
)
@redeliver_past_the_limit.call(@workers::DnsRecordCheckWorker)
#=> :reject

## The DNS check it left as processing is closed as failed
@after_dns = @stored.call
[@after_dns.dns_check_status, @after_dns.dns_check_completed_at.to_i.positive?]
#=> ['failed', true]

## The reason is stored for the user
@after_dns.last_error
#=> 'The DNS record check did not finish after several attempts. Run the check again.'

## With the provider check finished too, the sender config no longer reads as pending
@after_dns.verification_status
#=> 'failed'

## A DNS check that has completed since is left as it is
@given.call(
  dns_check_status: @lifecycle::COMPLETED,
  dns_verified: true,
  provider_check_status: @lifecycle::COMPLETED,
  provider_verified: true,
  verification_status: 'verified',
  last_error: nil,
)
@late_dns_result = @redeliver_past_the_limit.call(@workers::DnsRecordCheckWorker)
@kept_dns = @stored.call
[@late_dns_result, @kept_dns.dns_check_status, @kept_dns.verification_status, @kept_dns.last_error.to_s]
#=> [:reject, 'completed', 'verified', '']

## A refused DNS check clears the DNS outcome another check stored
# Both checks passed for an earlier sender address. The address changed,
# which put verification_status back to pending and left the outcomes.
# A redelivered message then marked the DNS check as processing and died.
@given.call(
  dns_check_status: @lifecycle::PROCESSING,
  dns_verified: true,
  provider_check_status: @lifecycle::COMPLETED,
  provider_verified: true,
  verification_status: 'pending',
  last_error: nil,
)
@redeliver_past_the_limit.call(@workers::DnsRecordCheckWorker)
@unvouched_dns = @stored.call
[@unvouched_dns.dns_check_status, @unvouched_dns.parse_boolean_field(@unvouched_dns.dns_verified)]
#=> ['failed', nil]

## So the refused DNS check cannot make the sender config verified
@unvouched_dns.verification_status
#=> 'failed'

## A config verified by a newer check reads as failed once a refused DNS check closes
# The newer check finished first; the older message's redelivery marked
# the DNS check as processing again before it was refused.
@given.call(
  dns_check_status: @lifecycle::PROCESSING,
  dns_verified: true,
  provider_check_status: @lifecycle::COMPLETED,
  provider_verified: true,
  verification_status: 'verified',
  last_error: nil,
)
@redeliver_past_the_limit.call(@workers::DnsRecordCheckWorker)
@demoted_dns = @stored.call
[@demoted_dns.dns_check_status, @demoted_dns.parse_boolean_field(@demoted_dns.dns_verified), @demoted_dns.verification_status]
#=> ['failed', nil, 'failed']

# --- Domain validation (provider check) ---

## A refused validation message is rejected and its provider check closed as failed
@given.call(
  dns_check_status: @lifecycle::QUEUED,
  dns_verified: nil,
  provider_check_status: @lifecycle::PROCESSING,
  provider_verified: nil,
  verification_status: 'pending',
  last_error: nil,
)
@validation_result = @redeliver_past_the_limit.call(@workers::DomainValidationWorker)
@after_validation = @stored.call
[@validation_result, @after_validation.provider_check_status, @after_validation.provider_check_completed_at.to_i.positive?]
#=> [:reject, 'failed', true]

## The reason is stored for the user
@after_validation.last_error
#=> 'The provider check did not finish after several attempts. Run the check again.'

## The DNS check is still queued, so the status waits for it
[@after_validation.dns_check_status, @after_validation.verification_status]
#=> ['queued', 'pending']

## A provider check that has completed since is left as it is
@given.call(
  dns_check_status: @lifecycle::COMPLETED,
  dns_verified: true,
  provider_check_status: @lifecycle::COMPLETED,
  provider_verified: true,
  verification_status: 'verified',
  last_error: nil,
)
@late_validation_result = @redeliver_past_the_limit.call(@workers::DomainValidationWorker)
@kept_validation = @stored.call
[@late_validation_result, @kept_validation.provider_check_status, @kept_validation.verification_status]
#=> [:reject, 'completed', 'verified']

## A refused provider check clears the provider outcome another check stored
@given.call(
  dns_check_status: @lifecycle::COMPLETED,
  dns_verified: true,
  provider_check_status: @lifecycle::PROCESSING,
  provider_verified: true,
  verification_status: 'pending',
  last_error: nil,
)
@redeliver_past_the_limit.call(@workers::DomainValidationWorker)
@unvouched_provider = @stored.call
[@unvouched_provider.provider_check_status, @unvouched_provider.parse_boolean_field(@unvouched_provider.provider_verified)]
#=> ['failed', nil]

## So the refused provider check cannot make the sender config verified
@unvouched_provider.verification_status
#=> 'failed'

## The DNS outcome is not the refused provider check's to clear
@unvouched_provider.parse_boolean_field(@unvouched_provider.dns_verified)
#=> true

# --- A message of an earlier check request ---

## DNS: a refused older message leaves the newer request's queued check alone
@request_check.call('newer')
@older_result = @redeliver_past_the_limit.call(@workers::DnsRecordCheckWorker, @payload_of.call('older'))
[@older_result, @dns_state.call]
#=> [:reject, ['queued', nil, 'pending', '']]

## DNS: and leaves it alone while the newer message is being worked
@given.call(dns_check_status: @lifecycle::PROCESSING)
@redeliver_past_the_limit.call(@workers::DnsRecordCheckWorker, @payload_of.call('older'))
@dns_state.call
#=> ['processing', nil, 'pending', '']

## DNS: an older message that dies does not put the newer request's finished check back to processing
@request_check.call('newer')
@finish_dns.call
@finish_provider.call
@older_run = @die_during.call(@workers::DnsRecordCheckWorker, @payload_of.call('older'))
[@older_run, @dns_state.call]
#=> [:killed, ['completed', true, 'verified', '']]

## DNS: so the config the newer request verified stays verified when the older message is refused
@redeliver_past_the_limit.call(@workers::DnsRecordCheckWorker, @payload_of.call('older'))
@dns_state.call
#=> ['completed', true, 'verified', '']

## DNS: the newer request's provider check still settles the status after an older message died
# With the DNS check back in processing, the provider check could not
# derive the status and nothing would do so later.
@request_check.call('newer')
@finish_dns.call
@die_during.call(@workers::DnsRecordCheckWorker, @payload_of.call('older'))
@finish_provider.call
@redeliver_past_the_limit.call(@workers::DnsRecordCheckWorker, @payload_of.call('older'))
@dns_state.call
#=> ['completed', true, 'verified', '']

## DNS: an older message that ends with an error after the newer request settled leaves the status
# The error marks the check failed and does not derive the status. The
# newer request's two checks had passed by then.
@request_check.call('newer')
@finish_dns.call
@older_error = @fail_during.call(@workers::DnsRecordCheckWorker, @payload_of.call('older'), @finish_provider)
[@older_error, @dns_state.call]
#=> [:reject, ['failed', true, 'verified', 'check broke']]

## DNS: with the error before the newer provider check finishes, the config reads failed, as before
@request_check.call('newer')
@finish_dns.call
@fail_during.call(@workers::DnsRecordCheckWorker, @payload_of.call('older'))
@finish_provider.call
@dns_state.call
#=> ['failed', true, 'failed', 'check broke']

## DNS: an older message that finishes records its result, as before
# This config has no provisioned records, so the real check does not pass.
@request_check.call('newer')
@finish_dns.call
@finish_provider.call
@older_finished = @workers::DnsRecordCheckWorker.new.work_with_params(
  @payload_of.call('older'),
  @delivery.new(1, @workers::DnsRecordCheckWorker::QUEUE_NAME, true),
  @properties.new(SecureRandom.uuid, nil),
)
[@older_finished, @dns_state.call]
#=> [:ack, ['completed', false, 'failed', '']]

## DNS: a refused message still closes the check of its own request
@request_check.call('newer')
@finish_provider.call
@die_during.call(@workers::DnsRecordCheckWorker, @payload_of.call('newer'))
@own_started = @stored.call.dns_check_status
@redeliver_past_the_limit.call(@workers::DnsRecordCheckWorker, @payload_of.call('newer'))
[@own_started, @dns_state.call]
#=> ['processing', ['failed', nil, 'failed', 'The DNS record check did not finish after several attempts. Run the check again.']]

## DNS: a message without a mark closes the check of a request that has one
# Queued by an older release: handled as before the mark existed.
@request_check.call('newer')
@finish_dns.call
@finish_provider.call
@die_during.call(@workers::DnsRecordCheckWorker, @payload)
@unmarked_started = @stored.call.dns_check_status
@redeliver_past_the_limit.call(@workers::DnsRecordCheckWorker, @payload)
[@unmarked_started, @dns_state.call.first(3)]
#=> ['processing', ['failed', nil, 'failed']]

## DNS: a marked message closes the check of a record that has no mark
@request_check.call(nil)
@finish_provider.call
@redeliver_past_the_limit.call(@workers::DnsRecordCheckWorker, @payload_of.call('older'))
@dns_state.call.first(3)
#=> ['failed', nil, 'failed']

## DNS: the queued message of a rolled back request closes the restored check, as before
# The provider message of the request could not be queued, so the config was
# put back to the earlier, verified run while its DNS message stayed queued.
@request_check.call('older')
@finish_dns.call
@finish_provider.call
@before_request = @stored.call
@previous = @replaced_by_request.call(@before_request)
@request_check.call('newer')
@roll_back_to.call(@previous)
@restored = @dns_state.call.first(3)
@die_during.call(@workers::DnsRecordCheckWorker, @payload_of.call('newer'))
@rolled_back_started = @stored.call.dns_check_status
@redeliver_past_the_limit.call(@workers::DnsRecordCheckWorker, @payload_of.call('newer'))
[@restored, @rolled_back_started, @dns_state.call.first(3)]
#=> [['completed', true, 'verified'], 'processing', ['failed', nil, 'failed']]

## Provider: a refused older message leaves the newer request's queued check alone
@request_check.call('newer')
@older_result = @redeliver_past_the_limit.call(@workers::DomainValidationWorker, @payload_of.call('older'))
[@older_result, @provider_state.call]
#=> [:reject, ['queued', nil, 'pending', '']]

## Provider: an older message that dies does not put the newer request's finished check back to processing
@request_check.call('newer')
@finish_dns.call
@finish_provider.call
@older_run = @die_during.call(@workers::DomainValidationWorker, @payload_of.call('older'))
[@older_run, @provider_state.call]
#=> [:killed, ['completed', true, 'verified', '']]

## Provider: so the config the newer request verified stays verified when the older message is refused
@redeliver_past_the_limit.call(@workers::DomainValidationWorker, @payload_of.call('older'))
@provider_state.call
#=> ['completed', true, 'verified', '']

## Provider: the newer request's DNS check still settles the status after an older message died
@request_check.call('newer')
@finish_provider.call
@die_during.call(@workers::DomainValidationWorker, @payload_of.call('older'))
@finish_dns.call
@redeliver_past_the_limit.call(@workers::DomainValidationWorker, @payload_of.call('older'))
@provider_state.call
#=> ['completed', true, 'verified', '']

## Provider: an older message that ends with an error after the newer request settled leaves the status
@request_check.call('newer')
@finish_provider.call
@older_error = @fail_during.call(@workers::DomainValidationWorker, @payload_of.call('older'), @finish_dns)
[@older_error, @provider_state.call]
#=> [:reject, ['failed', true, 'verified', 'check broke']]

## Provider: with the error before the newer DNS check finishes, the config reads failed, as before
@request_check.call('newer')
@finish_provider.call
@fail_during.call(@workers::DomainValidationWorker, @payload_of.call('older'))
@finish_dns.call
@provider_state.call
#=> ['failed', true, 'failed', 'check broke']

## Provider: a refused message still closes the check of its own request
@request_check.call('newer')
@finish_dns.call
@die_during.call(@workers::DomainValidationWorker, @payload_of.call('newer'))
@own_started = @stored.call.provider_check_status
@redeliver_past_the_limit.call(@workers::DomainValidationWorker, @payload_of.call('newer'))
[@own_started, @provider_state.call]
#=> ['processing', ['failed', nil, 'failed', 'The provider check did not finish after several attempts. Run the check again.']]

## Provider: a message without a mark closes the check of a request that has one
@request_check.call('newer')
@finish_dns.call
@finish_provider.call
@die_during.call(@workers::DomainValidationWorker, @payload)
@redeliver_past_the_limit.call(@workers::DomainValidationWorker, @payload)
@provider_state.call.first(3)
#=> ['failed', nil, 'failed']

## A sender address changed after the request: its refused message cannot make the config verified
@request_check.call('older')
@finish_dns.call
@finish_provider.call
@die_during.call(@workers::DnsRecordCheckWorker, @payload_of.call('older'))
@stored.call.update_from_address("second@lease-refusal-#{@timestamp}.example.com")
@redeliver_past_the_limit.call(@workers::DnsRecordCheckWorker, @payload_of.call('older'))
@dns_state.call.first(3)
#=> ['failed', nil, 'failed']

## A sender address changed and checked again: the older messages leave the new request's checks alone
@request_check.call('older')
@stored.call.update_from_address("third@lease-refusal-#{@timestamp}.example.com")
@request_check.call('newer')
@redeliver_past_the_limit.call(@workers::DnsRecordCheckWorker, @payload_of.call('older'))
@redeliver_past_the_limit.call(@workers::DomainValidationWorker, @payload_of.call('older'))
[@dns_state.call, @provider_state.call]
#=> [['queued', nil, 'pending', ''], ['queued', nil, 'pending', '']]

## And the new address reads verified only once both of its own checks passed
@finish_dns.call
@after_dns_only = @stored.call.verification_status
@finish_provider.call
[@after_dns_only, @stored.call.verification_status]
#=> ['pending', 'verified']

## A sender address changed while a request is queued: its rollback does not verify the new address
# The request resets a verified config, the address changes, and the
# request's messages cannot be queued. The replaced outcomes are the old
# address's.
@request_check.call('older')
@finish_dns.call
@finish_provider.call
@verified_before = @stored.call
@request_check.call('newer')
@stored.call.update_from_address("fourth@lease-refusal-#{@timestamp}.example.com")
@roll_back_to.call(@replaced_by_request.call(@verified_before))
[@verified_before.verification_status, @dns_state.call.first(3), @provider_state.call.first(3)]
#=> ['verified', ['completed', nil, 'pending'], ['completed', nil, 'pending']]

# Teardown
Familia.dbclient.flushdb
