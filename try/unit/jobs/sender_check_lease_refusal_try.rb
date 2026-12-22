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

require_relative '../../support/test_helpers'
require 'securerandom'
require 'time'

OT.boot! :test

require 'onetime/jobs/queues/config'
require 'onetime/jobs/workers/dns_record_check_worker'
require 'onetime/jobs/workers/domain_validation_worker'
require 'onetime/models/custom_domain/mailer_config'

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
@redeliver_past_the_limit = lambda do |worker_class|
  message_id = SecureRandom.uuid
  takeovers  = "#{@workers::BaseWorker::CLAIM_PROCESSING}:#{@workers::BaseWorker::MAX_LEASE_TAKEOVERS}"
  Familia.dbclient.set(Onetime::Jobs::QueueConfig.processing_claim_key(message_id), takeovers, ex: 600)

  worker_class.new.work_with_params(
    @payload,
    @delivery.new(1, worker_class::QUEUE_NAME, true),
    @properties.new(message_id, nil),
  )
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

# Teardown
Familia.dbclient.flushdb
