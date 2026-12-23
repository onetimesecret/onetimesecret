# lib/onetime/jobs/workers/dns_record_check_worker.rb
#
# frozen_string_literal: true

require_relative 'base_worker'
require_relative 'job_lifecycle'
require_relative 'sender_check_request'
require_relative '../queues/config'
require_relative '../queues/declarator'
require_relative '../../mail/sender_strategies'
require_relative '../../models/custom_domain/mailer_config'

#
# Performs DNS record checks for custom domain sender configurations.
#
# This worker is a pure fact-finder: it looks up what DNS records actually
# exist for a domain and persists the results. No pass/fail judgement is
# made here — that's the caller's responsibility.
#
# Message payload schema:
# {
#   domain_id: 'abc123',                      # CustomDomain identifier (MailerConfig key)
#   requested_at: '2024-01-01T00:00:00Z',     # When the check was requested
#   check_request_id: '5f0c...',              # Mark of the check request (optional, see SenderCheckRequest)
# }
#
# ## Why background?
#
# DNS lookups can block for up to 5 seconds per record under degraded
# conditions. Moving this to a worker keeps the user-facing response instant.
#
# ## Data Flow
#
# This worker calls Mail::SenderStrategies::BaseSenderStrategy#check_dns_records
# -- NOT the DomainValidation::SenderStrategies used by DomainValidationWorker.
#
# Input (from mailer_config.dns_records.value, provisioned from Lettermint API):
#   [
#     { 'type' => 'TXT', 'name' => 'lettermint._domainkey.example.com',
#       'value' => 'v=DKIM1;k=rsa;p=...' },
#     { 'type' => 'CNAME', 'name' => 'lm-bounces.example.com',
#       'value' => 'bounces.lmta.net' },
#     { 'type' => 'TXT', 'name' => '_dmarc.example.com',
#       'value' => 'v=DMARC1;p=none' },
#   ]
#
# Output (check_dns_records result, stored to mailer_config.dns_check_results):
#   {
#     records: [
#       {
#         'type' => 'TXT',
#         'name' => 'lettermint._domainkey.example.com',
#         'value' => 'v=DKIM1;k=rsa;p=...',   # expected value
#         'dns_exists' => true,                # record exists in DNS
#         'value_matches' => true,             # expected == actual
#         'error' => nil,                      # DNS lookup error (if any)
#         'expected_digest' => 'sha256...',
#         'actual_digest' => 'sha256...',
#       },
#       # ...
#     ],
#     checked_at: Time.now,
#   }
#
# Persists: mailer_config.dns_check_results.value (Array of record check results)
#           mailer_config.dns_check_completed_at (timestamp)
#
# NOTE: This worker does NOT set verification_status -- that's DomainValidationWorker.
# The 'dns_exists' and 'value_matches' booleans are fact-finding, not verification.
#

module Onetime
  module Jobs
    module Workers
      class DnsRecordCheckWorker
        include Sneakers::Worker
        include BaseWorker
        include SenderCheckRequest

        QUEUE_NAME = 'domain.dns.check'

        # last_error of a check whose message was refused at the lease
        # takeover limit. Shown to the user with the failed status.
        REFUSED_CHECK_ERROR = 'The DNS record check did not finish after several attempts. Run the check again.'

        from_queue QUEUE_NAME,
          **QueueDeclarator.sneakers_options_for(QUEUE_NAME),
          threads: ENV.fetch('DNS_CHECK_WORKER_THREADS', 2).to_i,
          prefetch: ENV.fetch('DNS_CHECK_WORKER_PREFETCH', 5).to_i

        # Process DNS record check message
        # @param msg [String] JSON-encoded message
        # @param delivery_info [Bunny::DeliveryInfo] AMQP delivery info
        # @param metadata [Bunny::MessageProperties] AMQP message properties
        def work_with_params(msg, delivery_info, metadata)
          envelope = Envelope.new(delivery_info, metadata)

          data          = nil
          mailer_config = nil
          with_trace_context(envelope) do
            data = decode_message(msg, envelope)
            return reject! unless data # not a JSON object or unknown schema (logged): send to DLQ

            # Handle ping test messages (from: bin/ots queue ping)
            if data[:domain_id] == 'ping.test'
              log_info 'Received ping test', domain_id: data[:domain_id]
              return ack!
            end

            # A redelivery takes over the lease left by an unsettled delivery.
            unless claim_processing_lease(envelope.message_id, redelivered: envelope.redelivered?)
              log_info "Skipping duplicate message: #{envelope.message_id}"
              return ack!
            end

            domain_id = data[:domain_id]
            log_debug "Checking DNS records: #{domain_id} (metadata: #{envelope.summary})"

            # Load the mailer config for this domain
            mailer_config = Onetime::CustomDomain::MailerConfig.find_by_domain_id(domain_id)
            unless mailer_config
              log_error "MailerConfig not found for domain_id: #{domain_id}", message_id: envelope.message_id, metadata: envelope.summary
              complete_processing_claim(envelope.message_id)
              return ack! # Don't retry -- config won't appear on its own
            end

            # Every write goes through record_job_result!: it lands on the
            # record as stored now, and is skipped once the record is gone
            # or sends from another address than the one this job checks.
            from_address = mailer_config.from_address

            # Mark job as processing, unless a newer request started the
            # stored check: its own message moves that one on.
            marked = Onetime::CustomDomain::MailerConfig.record_job_result!(domain_id, from_address) do |stored|
              next if check_of_another_request?(data, stored, :dns_check_request_id)

              stored.dns_check_status = JobLifecycle::PROCESSING
            end
            unless marked
              log_info "DNS record check skipped: #{domain_id} was deleted or its sender address changed"
              complete_processing_claim(envelope.message_id)
              return ack!
            end

            # Load the sender strategy for DNS lookups (no credentials needed)
            provider = mailer_config.effective_provider
            strategy = Onetime::Mail::SenderStrategies.for_provider(provider)

            # Perform DNS lookups with retry (DNS can be transiently flaky)
            result = nil
            with_retry(max_retries: 1, base_delay: 2.0) do
              result = strategy.check_dns_records(mailer_config, credentials: {})
            end

            # Compute dns_verified outcome: true only when there is at least one
            # checked record AND every one matched. An empty record set (domain
            # not provisioned, or every record optional) is absence of evidence,
            # not verification — [].all? would report true.
            records      = result[:records] || []
            all_matched  = records.all? { |r| r['value_matches'] == true || r[:value_matches] == true }
            dns_verified = records.any? && all_matched

            # Mark job as completed, and derive verification_status in the
            # same write when the validation worker has already finished: the
            # job that completes second sees the other's outcome.
            stored, final_status = Onetime::CustomDomain::MailerConfig.record_job_result!(domain_id, from_address) do |config|
              config.dns_verified           = dns_verified
              config.dns_check_status       = JobLifecycle::COMPLETED
              config.dns_check_completed_at = Familia.now.to_i
              config.updated                = Familia.now.to_i
              config.derive_verification_status
            end
            unless stored
              log_info "DNS record check result dropped: #{domain_id} was deleted or its sender address changed"
              complete_processing_claim(envelope.message_id)
              return ack!
            end

            # The raw fact-finding results. dns_check_results is a jsonkey
            # (its own Redis key) and writes on assignment, so it follows the
            # guarded write rather than joining it.
            stored.dns_check_results.value = result[:records]

            if final_status
              log_info "DNS record check complete (final): #{domain_id}",
                record_count: records.size,
                dns_verified: dns_verified,
                verification_status: final_status
            else
              log_info "DNS record check complete: #{domain_id}",
                record_count: records.size,
                dns_verified: dns_verified,
                provider_check_status: stored.provider_check_status
            end

            complete_processing_claim(envelope.message_id)
            ack!
          end
        rescue LeaseTakeoverLimitReached
          # Raised by the lease claim, before the config is loaded, so the
          # rescue below has no record to mark (the refusal is already
          # logged with the message id).
          fail_refused_check(data)
          reject! # Send to DLQ
        rescue StandardError => ex
          # Mark job as failed before sending to DLQ
          if mailer_config
            Onetime::CustomDomain::MailerConfig.record_job_result!(mailer_config.domain_id, mailer_config.from_address) do |stored|
              stored.dns_check_status       = JobLifecycle::FAILED
              stored.dns_check_completed_at = Familia.now.to_i
              stored.last_error             = ex.message
              stored.updated                = Familia.now.to_i
            end
          end

          log_error 'Unexpected error checking DNS records', ex
          reject! # Send to DLQ
        end

        private

        # Closes the DNS check of a message refused at the lease takeover
        # limit. An earlier delivery of the message marked the check as
        # processing and was never settled; this one is rejected without
        # running, and nothing else would move the check on, so the sender
        # config would read as pending until the next manual check.
        #
        # Written only while the stored check is still queued or processing,
        # and is not known to be a newer request's (SenderCheckRequest): a
        # check requested since then has its own message, and may have
        # finished. Closing the check derives verification_status when the
        # provider check has finished too.
        #
        # The refused message produced no outcome, so dns_verified is
        # cleared (nil = unknown) in the same write. The field keeps what
        # the last finished check stored, and the processing mark does not
        # clear it, so a value found here is another check's. The record
        # is not loaded here, so the write cannot be limited to the address
        # the message was for (MailerConfig.record_job_result!). With the
        # outcome cleared, the record carries no pass for a check that
        # never ran, whatever address it has now: the write can only derive
        # 'failed', or leave the status as it is while the provider check
        # is active.
        #
        # @param data [Hash] the message payload
        def fail_refused_check(data)
          domain_id = data[:domain_id]
          return if domain_id.to_s.empty?

          own_active_check = ->(stored) {
            JobLifecycle.active?(stored.dns_check_status) &&
              !check_of_another_request?(data, stored, :dns_check_request_id)
          }
          Onetime::CustomDomain::MailerConfig.update_for_domain_if(domain_id, own_active_check) do |stored|
            now                           = Familia.now.to_i
            stored.dns_verified           = nil
            stored.dns_check_status       = JobLifecycle::FAILED
            stored.dns_check_completed_at = now
            stored.last_error             = REFUSED_CHECK_ERROR
            stored.updated                = now
            stored.derive_verification_status
          end
        rescue StandardError => ex
          # The message is rejected either way.
          log_error 'Could not close the DNS check of a refused message', ex, domain_id: domain_id
        end
      end
    end
  end
end
