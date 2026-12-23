# lib/onetime/jobs/workers/domain_validation_worker.rb
#
# frozen_string_literal: true

require_relative 'base_worker'
require_relative 'job_lifecycle'
require_relative 'sender_check_request'
require_relative '../queues/config'
require_relative '../queues/declarator'
require_relative '../../operations/validate_sender_domain'
require_relative '../../operations/check_provider_verification'
require_relative '../../models/custom_domain/mailer_config'
require 'onetime/mail/mailer'
require 'onetime/mail/provider_registry'

#
# Processes DNS validation requests from the domain.validation.check queue.
#
# This worker enables asynchronous DNS validation for custom domain sender
# configurations. The web process clears the results of the last check,
# enqueues a message, and returns immediately. This worker then performs
# the (potentially slow) DNS lookups at its own pace.
#
# Message payload schema:
# {
#   domain_id: 'abc123',            # CustomDomain identifier (MailerConfig key)
#   requested_at: '2024-01-01T00:00:00Z',  # When validation was requested
#   check_request_id: '5f0c...',    # Mark of the check request (optional, see SenderCheckRequest)
# }
#
# ## Why background?
#
# ValidateSenderDomain looks up every record in parallel. Under degraded
# DNS conditions a lookup is tried three times and waits up to 5 seconds
# for each nameserver each time (BaseStrategy::DNS_LOOKUP_TIMEOUT). Moving
# this to a worker makes the user-facing response instant.
#
# The operation's existing design (immutable Result, persist: true,
# pending/verified/failed status) already supports async execution --
# the web request just needs to enqueue and return.
#
# ## Data Flow
#
# This worker calls ValidateSenderDomain which uses the DomainValidation::
# SenderStrategies (e.g., LettermintValidation) -- NOT Mail::SenderStrategies.
#
# Input (from mailer_config.dns_records.value, normalized by required_dns_records):
#   [
#     { type: 'TXT', host: 'lettermint._domainkey.example.com',
#       value: 'v=DKIM1;k=rsa;p=...', purpose: 'DKIM' },
#     { type: 'CNAME', host: 'lm-bounces.example.com',
#       value: 'bounces.lmta.net', purpose: 'SPF/Return-Path' },
#     { type: 'TXT', host: '_dmarc.example.com',
#       value: 'v=DMARC1;p=none', purpose: 'DMARC' },
#   ]
#
# Output (ValidateSenderDomain::Result):
#   Result.new(
#     domain: 'example.com',
#     provider: 'lettermint',
#     dns_records: [
#       { type: 'TXT', host: '...', expected: '...', actual: ['...'],
#         verified: true, purpose: 'DKIM', error_type: nil },
#     ],
#     all_verified: true,           # All records passed verification
#     verification_status: 'verified',  # Persisted to mailer_config
#     verified_at: Time.now,
#     persisted: true,
#     error: nil,
#     rate_limit: { remaining: 99, ... },
#   )
#
# Persists: mailer_config.verification_status ('verified' | 'failed' | 'pending'),
# derived from both checks (MailerConfig#derive_verification_status). A
# verified sender keeps its status when this check gets no answer.
#

module Onetime
  module Jobs
    module Workers
      class DomainValidationWorker
        include Sneakers::Worker
        include BaseWorker
        include SenderCheckRequest

        # Validate that provider credentials are configured at boot time.
        # This prevents the worker from starting if it can't perform
        # provider-level verification checks.
        #
        # Checks the provider's REQUIRED keys via ProviderRegistry, not hash
        # emptiness: a builder may bake non-secret defaults into an otherwise
        # credentialed hash, so key-level checks are the robust contract
        # (smtp2go now signals a missing api_key with an empty hash, but the
        # required-key check stays the guard either way).
        def self.check_essentials!
          provider = begin
                       Onetime::Mail::Mailer.determine_provider
          rescue StandardError
                       nil
          end
          # Only provisioning providers have a provider verification API to
          # guard (skips smtp and non-provider transports like logger).
          return unless Onetime::Mail::ProviderRegistry.provisioning_provider?(provider)

          creds   = begin
                    Onetime::Mail::Mailer.provider_credentials(provider)
          rescue StandardError
                    nil
          end
          missing = Onetime::Mail::ProviderRegistry.missing_required_credentials(provider, creds)
          return if missing.empty?

          raise Onetime::Problem,
            "#{worker_name}: Missing #{provider} provider credentials " \
            "(#{missing.join(', ')}). " \
            'Set the required environment variables or use --skip-checks to continue.'
        end

        QUEUE_NAME = 'domain.validation.check'

        # last_error of a check whose message was refused at the lease
        # takeover limit. Shown to the user with the failed status.
        REFUSED_CHECK_ERROR = 'The provider check did not finish after several attempts. Run the check again.'

        # Conservative defaults for initial rollout. DNS-bound workers spend
        # most time in I/O wait, so 8-16 threads would be safe here. Tune
        # via env vars once production telemetry shows DNS response distributions.
        from_queue QUEUE_NAME,
          **QueueDeclarator.sneakers_options_for(QUEUE_NAME),
          threads: ENV.fetch('DOMAIN_VALIDATION_WORKER_THREADS', 2).to_i,
          prefetch: ENV.fetch('DOMAIN_VALIDATION_WORKER_PREFETCH', 5).to_i

        # Process domain validation message
        # @param msg [String] JSON-encoded message
        # @param delivery_info [Bunny::DeliveryInfo] AMQP delivery info
        # @param metadata [Bunny::MessageProperties] AMQP message properties
        # rubocop:disable Metrics/PerceivedComplexity -- Worker handles validation, provider check, error states
        def work_with_params(msg, delivery_info, metadata)
          envelope = Envelope.new(delivery_info, metadata)

          data          = nil
          domain        = nil
          mailer_config = nil
          domain_id     = nil
          check         = nil
          claim_held    = false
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
            claim_held = true

            domain_id    = data[:domain_id]
            bypass_cache = data[:bypass_cache] || false  # Backward compat for in-flight messages
            log_debug "Validating sender domain DNS: #{domain_id} (bypass_cache: #{bypass_cache}, metadata: #{envelope.summary})"

            # Load the domain and its mailer config
            domain        = Onetime::CustomDomain.find_by_identifier(domain_id)
            mailer_config = Onetime::CustomDomain::MailerConfig.find_by_domain_id(domain_id) if domain
            unless mailer_config
              log_error "Domain or its MailerConfig not found for domain_id: #{domain_id}", message_id: envelope.message_id, metadata: envelope.summary
              complete_processing_claim(envelope.message_id)
              return ack! # Don't retry -- config won't appear on its own
            end

            # Every write goes through record_check!: it is made to the
            # record as stored now, and is skipped once the record is gone,
            # sends from another address than the one this job checks, or
            # belongs to a domain that moved to another organization (except
            # a definite no).

            # Mark job as processing, unless the check is a newer request's
            # and the config is verified (SenderCheckRequest).
            marked = record_check!(domain, mailer_config) do |stored|
              next if newer_request_has_check?(data, stored, :provider_check_request_id)

              stored.provider_check_status = JobLifecycle::PROCESSING
            end
            unless marked
              log_info "Sender domain validation skipped: #{domain_id} was deleted, moved to another organization, or its sender address changed"
              complete_processing_claim(envelope.message_id)
              return ack!
            end

            # Delegate to operation with retry logic (DNS can be transiently flaky)
            # Don't retry rate limits - they won't clear for ~60 minutes
            result = nil
            with_retry(
              max_retries: 2,
              base_delay: 2.0,
              retriable: ->(ex) { !ex.is_a?(Onetime::LimitExceeded) },
            ) do
              # persist: false because this worker controls verification_status
              # (MailerConfig#derive_verification_status) after BOTH workers complete.
              # The operation would otherwise set verification_status='verified'
              # based on DNS alone, before the provider API check runs.
              result = Onetime::Operations::ValidateSenderDomain.new(
                mailer_config: mailer_config,
                persist: false,
                bypass_cache: bypass_cache,
              ).call
              # Re-raise so with_retry can retry transient DNS failures.
              # ValidateSenderDomain#call rescues internally and returns a
              # Result — without this, with_retry never sees an exception.
              # The exception itself, not its message: a rate limit is not
              # retried, and has its own rescue below.
              raise result.exception if result.error
            end

            log_info "Sender domain validation complete: #{domain_id}",
              status: result.verification_status,
              all_verified: result.all_verified,
              persisted: result.persisted,
              bypass_cache: bypass_cache,
              error: result.error

            # Provider-level verification: ask the provider API if the domain
            # is verified, complementing the DNS validation above. Shared with
            # the jobs-disabled fallback in Publisher#enqueue_domain_validation
            # so both paths close the provider check the same way (tri-state
            # provider_verified; a raise inside completes without demoting).
            # Closes the provider check and, when the DNS worker has already
            # finished, derives verification_status in the same write.
            check  = Onetime::Operations::CheckProviderVerification.new(
              mailer_config: mailer_config,
              dns_outcome: result.dns_outcome,
              domain_id: domain_id,
              logger: logger,
            )
            stored = Onetime::Models::Features::GuardedConfigWrites.for_domain(domain) { check.call }

            if stored.nil?
              log_info "Domain validation result dropped: #{domain_id} was deleted, moved to another organization, or its sender address changed"
            elsif stored.jobs_completed?
              log_info "Domain validation final determination: #{domain_id}",
                verification_status: stored.verification_status,
                dns_verified: stored.dns_verified,
                provider_verified: stored.provider_verified
            else
              log_info "Domain validation awaiting DNS check: #{domain_id}",
                provider_verified: stored.provider_verified,
                dns_check_status: stored.dns_check_status
            end

            complete_processing_claim(envelope.message_id)
            ack!
          end
        rescue Onetime::LimitExceeded => ex
          # Rate limited - ack the message (don't retry or DLQ)
          # User can manually re-trigger after the rate limit window
          #
          # Mark as completed (not failed), with no outcome: the check got no
          # answer. A value found in provider_verified is another check's,
          # and beside a completed check it would count as this one's pass.
          if mailer_config
            record_check!(domain, mailer_config) do |stored|
              next if newer_request_has_check?(data, stored, :provider_check_request_id)

              stored.provider_verified           = nil
              stored.provider_check_status       = JobLifecycle::COMPLETED
              stored.provider_check_completed_at = Familia.now.to_i
              stored.last_error                  = "Rate limited: retry after #{ex.retry_after}s"
              stored.updated                     = Familia.now.to_i
              stored.derive_verification_status
            end
          end

          log_info 'Sender domain validation rate limited',
            domain_id: domain_id,
            retry_after: ex.retry_after,
            attempts: ex.attempts,
            max_attempts: ex.max_attempts
          complete_processing_claim(envelope.message_id) if claim_held
          ack!
        rescue LeaseTakeoverLimitReached
          # Raised by the lease claim, before the config is loaded, so the
          # rescue below has no record to mark (the refusal is already
          # logged with the message id).
          fail_refused_check(data)
          reject! # Send to DLQ
        rescue StandardError => ex
          # Mark job as failed before sending to DLQ, and derive
          # verification_status in the same write: when the DNS check has
          # finished, nothing else would settle it.
          #
          # A definite no the check could not write demotes a verified sender
          # here. Like any result, it is also written to the check of a newer
          # request.
          if mailer_config
            unrecorded_no = check ? check.unrecorded_no? : false
            record_check!(domain, mailer_config, refuted: unrecorded_no) do |stored|
              next if !unrecorded_no && newer_request_has_check?(data, stored, :provider_check_request_id)

              stored.provider_check_status       = JobLifecycle::FAILED
              stored.provider_check_completed_at = Familia.now.to_i
              stored.last_error                  = ex.message
              stored.updated                     = Familia.now.to_i
              stored.derive_verification_status(refuted: unrecorded_no)
            end
          end

          log_error 'Unexpected error validating sender domain', ex
          reject! # Send to DLQ
        end
        # rubocop:enable Metrics/PerceivedComplexity

        private

        # Closes the provider check of a message refused at the lease
        # takeover limit. An earlier delivery of the message marked the check
        # as processing and was never settled; this one is rejected without
        # running, and nothing else would move the check on, so the sender
        # config would read as pending until the next manual check.
        #
        # Written only while the stored check is still queued or processing:
        # a check requested since then may have finished, and its result
        # stays. Closing the check derives verification_status when the DNS
        # check has finished too.
        #
        # The refused message produced no outcome, so provider_verified is
        # cleared (nil = unknown) in the same write, for the reason given
        # on DnsRecordCheckWorker#fail_refused_check: the field keeps what
        # the last finished check stored, and a value found here is not
        # this check's result.
        #
        # Not written while the config is verified and the check is a newer
        # request's (SenderCheckRequest).
        #
        # @param data [Hash] the message payload
        def fail_refused_check(data)
          domain_id = data[:domain_id]
          return if domain_id.to_s.empty?

          domain = Onetime::CustomDomain.find_by_identifier(domain_id)
          return unless domain

          still_active = ->(stored) {
            JobLifecycle.active?(stored.provider_check_status) && !newer_request_has_check?(data, stored, :provider_check_request_id)
          }
          Onetime::Models::Features::GuardedConfigWrites.for_domain(domain) do
            Onetime::CustomDomain::MailerConfig.update_for_domain_if(domain_id, still_active) do |stored|
              now                                = Familia.now.to_i
              stored.provider_verified           = nil
              stored.provider_check_status       = JobLifecycle::FAILED
              stored.provider_check_completed_at = now
              stored.last_error                  = REFUSED_CHECK_ERROR
              stored.updated                     = now
              stored.derive_verification_status
            end
          end
        rescue StandardError => ex
          # The message is rejected either way.
          log_error 'Could not close the provider check of a refused message', ex, domain_id: domain_id
        end
      end
    end
  end
end
