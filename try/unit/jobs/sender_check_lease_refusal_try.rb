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
# A refused check got no answer. A sender that was verified for its current
# address before it stays verified (MailerConfig#derive_verification_status),
# and one that was not reads failed.
#
# A message carries the mark of the check request that queued it. The last
# two sections cover a message of an earlier request, delivered again after
# a newer one. While the config reads verified, that message leaves the
# newer request's check as it is until it has a result: it does not put the
# check to processing, and neither an error nor its refusal closes it. In
# every other state, and without a mark on the message or on the record, it
# does what the sections before it show.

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

# The sender address is on the custom domain itself. With its ownership
# proven, the sender needs no proof of its domain (SenderDomainProof).
@domain.ownership_verified   = true
@domain.verified_by_override = true
@domain.save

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
# check (with_retry wraps the lookups of both workers). +meanwhile+ runs
# first: what happens while this worker is still busy.
@die_during = lambda do |worker_class, payload, meanwhile = nil|
  killed = @killed
  worker = worker_class.new
  worker.define_singleton_method(:with_retry) do |**|
    meanwhile&.call
    raise killed
  end
  worker.work_with_params(
    payload,
    @delivery.new(1, worker_class::QUEUE_NAME, true),
    @properties.new(SecureRandom.uuid, nil),
  )
rescue @killed
  :killed
end

# Delivers the message to a worker whose check ends with an unexpected
# error. +meanwhile+ as above.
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
# (ValidateSenderConfig#process): a verified sender keeps its status.
@request_check = lambda do |request_id|
  @given.call(
    verification_status: @stored.call.verified? ? 'verified' : 'pending',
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

# The same for a sender that is not verified when the request comes.
@first_request_check = lambda do |request_id|
  @given.call(verification_status: 'pending')
  @request_check.call(request_id)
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

# A check request that is rolled back, with what happens between its reset
# and its rollback.
@request_rolled_back_after = lambda do |meanwhile|
  previous = @replaced_by_request.call(@stored.call)
  @request_check.call('rolled back')
  meanwhile.call
  @roll_back_to.call(previous)
end

# Each check's message finishing, in the workers' own write.
@finish_dns = lambda do |passed = true|
  Onetime::CustomDomain::MailerConfig.record_job_result!(@domain.identifier, @stored.call.from_address) do |config|
    config.dns_verified           = passed
    config.dns_check_status       = @lifecycle::COMPLETED
    config.dns_check_completed_at = Familia.now.to_i
    config.derive_verification_status
  end
end
@finish_provider = lambda do |passed = true|
  Onetime::CustomDomain::MailerConfig.record_job_result!(@domain.identifier, @stored.call.from_address) do |config|
    config.provider_verified           = passed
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

# Runs a case once with an older DNS message and once with an older provider
# message: the worker, its check finishing, the other check finishing, and
# the state of the worker's check.
@for_each_check = lambda do |&scenario|
  [
    scenario.call(@workers::DnsRecordCheckWorker, @finish_dns, @finish_provider, @dns_state),
    scenario.call(@workers::DomainValidationWorker, @finish_provider, @finish_dns, @provider_state),
  ]
end

# The worker of the other check.
@other_worker = lambda do |worker|
  [@workers::DnsRecordCheckWorker, @workers::DomainValidationWorker].find { |other| other != worker }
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

## A config verified by a newer check stays verified once a refused DNS check closes
# The newer check finished first; the older message's redelivery marked
# the DNS check as processing again before it was refused. The refused check
# got no answer, so the last known good state is kept.
@given.call(
  dns_check_status: @lifecycle::PROCESSING,
  dns_verified: true,
  provider_check_status: @lifecycle::COMPLETED,
  provider_verified: true,
  verification_status: 'verified',
  last_error: nil,
)
@redeliver_past_the_limit.call(@workers::DnsRecordCheckWorker)
@kept_verified = @stored.call
[@kept_verified.dns_check_status, @kept_verified.parse_boolean_field(@kept_verified.dns_verified), @kept_verified.verification_status]
#=> ['failed', nil, 'verified']

## And the page can say that the last check could not be completed
@kept_verified.last_check_inconclusive?
#=> true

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

## DNS: a refused older message closes the newer request's queued check, as before
@first_request_check.call('newer')
@older_result = @redeliver_past_the_limit.call(@workers::DnsRecordCheckWorker, @payload_of.call('older'))
[@older_result, @dns_state.call]
#=> [:reject, ['failed', nil, 'pending', 'The DNS record check did not finish after several attempts. Run the check again.']]

## DNS: and closes a running one, which its own message then settles
@first_request_check.call('newer')
@finish_provider.call
@given.call(dns_check_status: @lifecycle::PROCESSING)
@redeliver_past_the_limit.call(@workers::DnsRecordCheckWorker, @payload_of.call('older'))
@closed_while_running = @dns_state.call.first(3)
@finish_dns.call
[@closed_while_running, @dns_state.call.first(3)]
#=> [['failed', nil, 'failed'], ['completed', true, 'verified']]

## DNS: with the error before the newer provider check finishes, the config reads failed, as before
@first_request_check.call('newer')
@finish_dns.call
@fail_during.call(@workers::DnsRecordCheckWorker, @payload_of.call('older'))
@finish_provider.call
@dns_state.call
#=> ['failed', true, 'failed', 'check broke']

## DNS: an older message that finishes records its result, as before
# This config has no provisioned records, so the real check does not pass.
@first_request_check.call('newer')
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
@first_request_check.call('newer')
@finish_provider.call
@die_during.call(@workers::DnsRecordCheckWorker, @payload_of.call('newer'))
@own_started = @stored.call.dns_check_status
@redeliver_past_the_limit.call(@workers::DnsRecordCheckWorker, @payload_of.call('newer'))
[@own_started, @dns_state.call]
#=> ['processing', ['failed', nil, 'failed', 'The DNS record check did not finish after several attempts. Run the check again.']]

## DNS: a message without a mark closes the check of a request that has one
# Queued by an older release: handled as before the mark existed.
@first_request_check.call('newer')
@finish_dns.call
@finish_provider.call
@die_during.call(@workers::DnsRecordCheckWorker, @payload)
@unmarked_started = @stored.call.dns_check_status
@redeliver_past_the_limit.call(@workers::DnsRecordCheckWorker, @payload)
[@unmarked_started, @dns_state.call.first(3)]
#=> ['processing', ['failed', nil, 'verified']]

## DNS: a marked message closes the check of a record that has no mark
@first_request_check.call(nil)
@finish_provider.call
@redeliver_past_the_limit.call(@workers::DnsRecordCheckWorker, @payload_of.call('older'))
@dns_state.call.first(3)
#=> ['failed', nil, 'failed']

## DNS: the queued message of a rolled back request closes the restored check
# The provider message of the request could not be queued, so the config was
# put back to the earlier, verified run while its DNS message stayed queued.
@first_request_check.call('older')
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
#=> [['completed', true, 'verified'], 'processing', ['failed', nil, 'verified']]

## Provider: a refused older message closes the newer request's queued check, as before
@first_request_check.call('newer')
@older_result = @redeliver_past_the_limit.call(@workers::DomainValidationWorker, @payload_of.call('older'))
[@older_result, @provider_state.call]
#=> [:reject, ['failed', nil, 'pending', 'The provider check did not finish after several attempts. Run the check again.']]

## Provider: with the error before the newer DNS check finishes, the config reads failed, as before
@first_request_check.call('newer')
@finish_provider.call
@fail_during.call(@workers::DomainValidationWorker, @payload_of.call('older'))
@finish_dns.call
@provider_state.call
#=> ['failed', true, 'failed', 'check broke']

## Provider: a refused message still closes the check of its own request
@first_request_check.call('newer')
@finish_dns.call
@die_during.call(@workers::DomainValidationWorker, @payload_of.call('newer'))
@own_started = @stored.call.provider_check_status
@redeliver_past_the_limit.call(@workers::DomainValidationWorker, @payload_of.call('newer'))
[@own_started, @provider_state.call]
#=> ['processing', ['failed', nil, 'failed', 'The provider check did not finish after several attempts. Run the check again.']]

## Provider: a message without a mark closes the check of a request that has one
@first_request_check.call('newer')
@finish_dns.call
@finish_provider.call
@die_during.call(@workers::DomainValidationWorker, @payload)
@redeliver_past_the_limit.call(@workers::DomainValidationWorker, @payload)
@provider_state.call.first(3)
#=> ['failed', nil, 'verified']

## A sender address changed after the request: its refused message cannot make the config verified
@first_request_check.call('older')
@finish_dns.call
@finish_provider.call
@die_during.call(@workers::DnsRecordCheckWorker, @payload_of.call('older'))
@stored.call.update_from_address("second@lease-refusal-#{@timestamp}.example.com")
@redeliver_past_the_limit.call(@workers::DnsRecordCheckWorker, @payload_of.call('older'))
@dns_state.call.first(3)
#=> ['failed', nil, 'failed']

## A sender address changed and checked again: the older messages close the new request's checks, as before
@first_request_check.call('older')
@stored.call.update_from_address("third@lease-refusal-#{@timestamp}.example.com")
@request_check.call('newer')
@redeliver_past_the_limit.call(@workers::DnsRecordCheckWorker, @payload_of.call('older'))
@redeliver_past_the_limit.call(@workers::DomainValidationWorker, @payload_of.call('older'))
[@dns_state.call.first(3), @provider_state.call.first(3)]
#=> [['failed', nil, 'failed'], ['failed', nil, 'failed']]

## And the new address reads verified only once both of its own checks passed
@finish_dns.call
@after_dns_only = @stored.call.verification_status
@finish_provider.call
[@after_dns_only, @stored.call.verification_status]
#=> ['failed', 'verified']

## A sender address changed while a request is queued: its rollback does not verify the new address
# The request resets a verified config, the address changes, and the
# request's messages cannot be queued. The replaced outcomes are the old
# address's.
@first_request_check.call('older')
@finish_dns.call
@finish_provider.call
@verified_before = @stored.call
@request_check.call('newer')
@stored.call.update_from_address("fourth@lease-refusal-#{@timestamp}.example.com")
@roll_back_to.call(@replaced_by_request.call(@verified_before))
[@verified_before.verification_status, @dns_state.call.first(3), @provider_state.call.first(3)]
#=> ['verified', ['completed', nil, 'pending'], ['completed', nil, 'pending']]

# --- A message of an earlier check request: what the config reads ---
#
# Each case runs for an older DNS message and an older provider message.
# "Before" is what the config read when messages had no mark and a check
# without an answer demoted a verified sender. "Now" is what this code
# reads. A row may read verified now, and not before, for one reason only:
# the sender was verified for its current address, and what came after it
# was a check still running or one that got no answer. A row that starts to
# read verified for another reason lets mail go out from an address nobody
# verified.

## Row a: the newer request verified the config; the older message dies and is refused
# Before: failed. Now: verified.
@for_each_check.call do |worker, finish, finish_other, state|
  @first_request_check.call('newer')
  finish.call
  finish_other.call
  died    = @die_during.call(worker, @payload_of.call('older'))
  started = state.call
  refused = @redeliver_past_the_limit.call(worker, @payload_of.call('older'))
  [died, started, refused, state.call]
end
#=> [[:killed, ['completed', true, 'verified', ''], :reject, ['completed', true, 'verified', '']]] * 2

## Row a, with the sender address changed between the two requests
# Before: failed. Now: verified, by the new address's own two checks.
@for_each_check.call do |worker, finish, finish_other, state|
  @first_request_check.call('older')
  @stored.call.update_from_address("#{SecureRandom.hex(4)}@lease-refusal-#{@timestamp}.example.com")
  @request_check.call('newer')
  finish.call
  finish_other.call
  @die_during.call(worker, @payload_of.call('older'))
  @redeliver_past_the_limit.call(worker, @payload_of.call('older'))
  state.call.first(3)
end
#=> [['completed', true, 'verified']] * 2

## Row a, with a later request rolled back before the refusal
# Before: verified with the check in processing, then failed. Now: verified.
@for_each_check.call do |worker, finish, finish_other, state|
  @first_request_check.call('newer')
  finish.call
  finish_other.call
  @die_during.call(worker, @payload_of.call('older'))
  @request_rolled_back_after.call(-> {})
  restored = state.call.first(3)
  @redeliver_past_the_limit.call(worker, @payload_of.call('older'))
  [restored, state.call.first(3)]
end
#=> [[['completed', true, 'verified'], ['completed', true, 'verified']]] * 2

## Row a, with the DNS check of that later request passed before its rollback
# Only for an older provider message: the DNS message is queued first.
# Before: pending, then failed. Now: verified, as without the older message.
@first_request_check.call('newer')
@finish_dns.call
@finish_provider.call
@die_during.call(@workers::DomainValidationWorker, @payload_of.call('older'))
@request_rolled_back_after.call(@finish_dns)
@restored = @provider_state.call.first(3)
@redeliver_past_the_limit.call(@workers::DomainValidationWorker, @payload_of.call('older'))
[@restored, @provider_state.call.first(3)]
#=> [['completed', true, 'verified'], ['completed', true, 'verified']]

## Not row a: the older message starts after a later request was rolled back
# The rollback cleared the marks, so the restored checks are treated as the
# message's own, and the refusal closes one. Before: failed. Now: verified,
# with the check failed.
@for_each_check.call do |worker, finish, finish_other, state|
  @first_request_check.call('newer')
  finish.call
  finish_other.call
  @request_rolled_back_after.call(-> {})
  @die_during.call(worker, @payload_of.call('older'))
  started = state.call.first(3)
  @redeliver_past_the_limit.call(worker, @payload_of.call('older'))
  [started, state.call.first(3)]
end
#=> [[['processing', true, 'verified'], ['failed', nil, 'verified']]] * 2

## Row a, with an error in place of the refusal: the newer request's check stays too
# Before: verified, with the check failed. Now: verified, with the check completed.
@for_each_check.call do |worker, finish, finish_other, state|
  @first_request_check.call('newer')
  finish.call
  finish_other.call
  [@fail_during.call(worker, @payload_of.call('older')), state.call]
end
#=> [[:reject, ['completed', true, 'verified', '']]] * 2

## Row a, with the newer checks still queued: the older message leaves them queued
# Before: the request put the config to pending, and the older message's
# error or refusal closed a check as failed. Now: verified, and both checks
# wait for the newer request's own messages.
@for_each_check.call do |worker, finish, finish_other, state|
  @first_request_check.call('older')
  finish.call
  finish_other.call
  @request_check.call('newer')
  [
    @die_during.call(worker, @payload_of.call('older')),
    @redeliver_past_the_limit.call(worker, @payload_of.call('older')),
    @fail_during.call(worker, @payload_of.call('older')),
    state.call,
  ]
end
#=> [[:killed, :reject, :reject, ['queued', nil, 'verified', '']]] * 2

## Row a, with the newer checks queued: a result of the older message is still recorded
# A definite no demotes, also while the newer request's checks are queued.
@for_each_check.call do |_worker, finish, finish_other, state|
  @first_request_check.call('older')
  finish.call
  finish_other.call
  @request_check.call('newer')
  finish.call(false)
  state.call.first(3)
end
#=> [['completed', false, 'pending']] * 2

## Row b: one newer check passed; the older message for it dies; the other one passes; the older is refused
# Before and now: pending, then failed.
@for_each_check.call do |worker, finish, finish_other, state|
  @first_request_check.call('newer')
  finish.call
  @die_during.call(worker, @payload_of.call('older'))
  finish_other.call
  waiting = state.call.first(3)
  @redeliver_past_the_limit.call(worker, @payload_of.call('older'))
  [waiting, state.call.first(3)]
end
#=> [[['processing', true, 'pending'], ['failed', nil, 'failed']]] * 2

## Row c: one newer check passed; the other passes while the older message runs, which then ends with an error
# Before: pending, until the next request. Now: failed. The sender was not
# verified before, and the error closes one of the two checks.
@for_each_check.call do |worker, finish, finish_other, state|
  @first_request_check.call('newer')
  finish.call
  [@fail_during.call(worker, @payload_of.call('older'), finish_other), state.call]
end
#=> [[:reject, ['failed', true, 'failed', 'check broke']]] * 2

## Row d: as row b, while the older message still runs; its own result then does not pass
# Before and now: pending, then failed.
@for_each_check.call do |worker, finish, finish_other, state|
  @first_request_check.call('newer')
  finish.call
  running = nil
  meanwhile = lambda do
    finish_other.call
    running = state.call.first(3)
  end
  @die_during.call(worker, @payload_of.call('older'), meanwhile)
  finish.call(false)
  [running, state.call.first(3)]
end
#=> [[['processing', true, 'pending'], ['completed', false, 'failed']]] * 2

## Row e: verified; the older message starts and dies while a later request is rolled back, and is refused
# Before: pending, then failed. Now: verified, with the restored check.
@for_each_check.call do |worker, finish, finish_other, state|
  @first_request_check.call('newer')
  finish.call
  finish_other.call
  @request_rolled_back_after.call(-> { @die_during.call(worker, @payload_of.call('older')) })
  restored = state.call.first(3)
  @redeliver_past_the_limit.call(worker, @payload_of.call('older'))
  [restored, state.call.first(3)]
end
#=> [[['completed', true, 'verified'], ['completed', true, 'verified']]] * 2

## Row f: as row e, and the DNS check of the rolled back request has passed
# Only for an older provider message. The config read failed before that
# request. Before and now: pending, then failed.
@first_request_check.call('newer')
@finish_dns.call(false)
@finish_provider.call
@read_before = @stored.call.verification_status
@request_rolled_back_after.call(
  -> {
    @finish_dns.call
    @die_during.call(@workers::DomainValidationWorker, @payload_of.call('older'))
  },
)
@restored = @provider_state.call.first(3)
@redeliver_past_the_limit.call(@workers::DomainValidationWorker, @payload_of.call('older'))
[@read_before, @restored, @provider_state.call.first(3)]
#=> ['failed', ['processing', nil, 'pending'], ['failed', nil, 'failed']]

## Row g: verified; the older message is refused while a later request is rolled back
# Before: failed. Now: verified, with the restored check.
@for_each_check.call do |worker, finish, finish_other, state|
  @first_request_check.call('newer')
  finish.call
  finish_other.call
  @request_rolled_back_after.call(-> { @redeliver_past_the_limit.call(worker, @payload_of.call('older')) })
  state.call.first(3)
end
#=> [['completed', true, 'verified']] * 2

## Row g, for a message of the request that verified the config, delivered again and dead before the later request
# Before: failed. Now: verified. The check is failed, not left in processing.
@for_each_check.call do |worker, finish, finish_other, state|
  @first_request_check.call('newer')
  finish.call
  finish_other.call
  @die_during.call(worker, @payload_of.call('newer'))
  @request_rolled_back_after.call(-> { @redeliver_past_the_limit.call(worker, @payload_of.call('newer')) })
  state.call.first(3)
end
#=> [['failed', nil, 'verified']] * 2

## Row g, for a check that was still running when the later request came
# Before and now: closed as failed, so the other check settles the status.
@for_each_check.call do |worker, _finish, finish_other, state|
  @first_request_check.call('newer')
  @die_during.call(worker, @payload_of.call('newer'))
  @request_rolled_back_after.call(-> { @redeliver_past_the_limit.call(worker, @payload_of.call('newer')) })
  closed = state.call.first(3)
  finish_other.call
  [closed, state.call.first(3)]
end
#=> [[['failed', nil, 'pending'], ['failed', nil, 'failed']]] * 2

## Row h: verified; a worker of a release without marks starts the older message and dies; it is refused here
# That release puts the check back to processing whatever the message
# carries, as this one does for a message without a mark.
# Before: failed. Now: verified, with the check in processing until the next
# request: from here it looks like the newer request's own message running.
@for_each_check.call do |worker, finish, finish_other, state|
  @first_request_check.call('newer')
  finish.call
  finish_other.call
  @die_during.call(worker, @payload)
  started = state.call.first(3)
  @redeliver_past_the_limit.call(worker, @payload_of.call('older'))
  [started, state.call.first(3)]
end
#=> [[['processing', true, 'verified'], ['processing', true, 'verified']]] * 2

## Row p: the DNS check of a later request passed, and its provider message could not be queued; then an older DNS message dies and is refused
# Only for an older DNS message: the rollback clears the mark beside the
# provider check. Before: verified, verified, then failed. Now: verified.
@first_request_check.call('newer')
@finish_dns.call
@finish_provider.call
@request_rolled_back_after.call(@finish_dns)
@rolled_back = @dns_state.call.first(3)
@die_during.call(@workers::DnsRecordCheckWorker, @payload_of.call('older'))
@older_died = @dns_state.call.first(3)
@redeliver_past_the_limit.call(@workers::DnsRecordCheckWorker, @payload_of.call('older'))
[@rolled_back, @older_died, @dns_state.call.first(3)]
#=> [['completed', true, 'verified']] * 3

## Row q: verified; the older message dies; the older message for the other check ends with an error; the first is refused
# Before: verified, then failed. Now: verified, with both checks completed.
@for_each_check.call do |worker, finish, finish_other, state|
  @first_request_check.call('newer')
  finish.call
  finish_other.call
  @die_during.call(worker, @payload_of.call('older'))
  @fail_during.call(@other_worker.call(worker), @payload_of.call('older'))
  errored = [@dns_state.call.first(3), @provider_state.call.first(3)]
  @redeliver_past_the_limit.call(worker, @payload_of.call('older'))
  [errored, state.call.first(3)]
end
#=> [[[['completed', true, 'verified']] * 2, ['completed', true, 'verified']]] * 2

## Row q, with the error in the newer request's own message, delivered again
# Before: verified, then failed. Now: verified, with that check failed.
@for_each_check.call do |worker, finish, finish_other, state|
  @first_request_check.call('newer')
  finish.call
  finish_other.call
  @die_during.call(worker, @payload_of.call('older'))
  @fail_during.call(@other_worker.call(worker), @payload_of.call('newer'))
  @redeliver_past_the_limit.call(worker, @payload_of.call('older'))
  [state.call.first(3), @stored.call.last_check_inconclusive?]
end
#=> [[['completed', true, 'verified'], true]] * 2

## Row s: verified; the older message dies; the other check is delivered again and does not pass, then passes; the older message is refused
# Before: verified, verified, then failed. Now: failed at the definite no,
# then verified by two checks that passed, and the refusal changes nothing.
@for_each_check.call do |worker, finish, finish_other, _state|
  @first_request_check.call('newer')
  finish.call
  finish_other.call
  @die_during.call(worker, @payload_of.call('older'))
  finish_other.call(false)
  refuted = @stored.call.verification_status
  finish_other.call
  passed  = @stored.call.verification_status
  @redeliver_past_the_limit.call(worker, @payload_of.call('older'))
  [refuted, passed, @stored.call.verification_status]
end
#=> [%w[failed verified verified]] * 2

## Row u: verified; the older message dies; the sender address changes; the older message is refused
# Before: pending, then failed. Now: pending. The change resets the
# status, and the refused message does not touch the finished check.
@for_each_check.call do |worker, finish, finish_other, state|
  @first_request_check.call('newer')
  finish.call
  finish_other.call
  @die_during.call(worker, @payload_of.call('older'))
  @stored.call.update_from_address("#{SecureRandom.hex(4)}@lease-refusal-#{@timestamp}.example.com")
  changed = state.call.first(3)
  @redeliver_past_the_limit.call(worker, @payload_of.call('older'))
  [changed, state.call.first(3)]
end
#=> [[['completed', nil, 'pending'], ['completed', nil, 'pending']]] * 2

# Teardown
Familia.dbclient.flushdb
