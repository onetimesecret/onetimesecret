# lib/onetime/operations/check_provider_verification.rb
#
# frozen_string_literal: true

require_relative '../mail/mailer'
require_relative '../mail/provider_registry'
require_relative '../jobs/workers/job_lifecycle'

module Onetime
  module Operations
    # Ask the sending provider whether a custom sender domain is verified and
    # close the MailerConfig's provider check with the answer.
    #
    # Extracted from DomainValidationWorker so the jobs-disabled fallback in
    # Jobs::Publisher#enqueue_domain_validation runs the SAME check. That
    # fallback used to mark the provider check completed with
    # provider_verified left unknown, so computed_verification_status settled
    # on 'failed' while verification_status — written from DNS alone — said
    # 'verified'. One code path, one answer.
    #
    # ## provider_verified is tri-state
    #
    # Two situations look alike but must not behave alike, so they are told
    # apart by whether the check RAN, not by the verified value alone:
    #
    # - The check never ran (non-provisioning provider such as smtp, or the
    #   provider's required credentials are missing): fall back to the DNS
    #   result. Degraded mode, better than leaving nil. The DNS result is
    #   tri-state too: nil when a nameserver gave no answer.
    # - The check ran but was inconclusive (verified: nil — rotated API key,
    #   provider API error, transport failure): leave provider_verified
    #   UNTOUCHED (it is not assigned). An error must never demote;
    #   a blip would otherwise flip a verified domain to failed on the next
    #   scheduled check. Only an authoritative provider "no" may demote.
    #
    # Any raise inside the check completes the job without touching
    # provider_verified, so the caller's own flow carries on.
    class CheckProviderVerification
      # @param mailer_config [Onetime::CustomDomain::MailerConfig]
      # @param dns_outcome [Boolean, nil] ValidateSenderDomain's answer
      #   (Result#dns_outcome), the degraded-mode fallback when the provider
      #   check never runs
      # @param domain_id [String] for log lines
      # @param logger [#info, #error]
      def initialize(mailer_config:, dns_outcome:, domain_id:, logger: Onetime.get_logger('Operations'))
        @mailer_config = mailer_config
        @dns_outcome   = dns_outcome
        @domain_id     = domain_id
        @logger        = logger
      end

      # @return [Onetime::CustomDomain::MailerConfig, nil] the record as
      #   written, nil when it was deleted, now sends from another address, or
      #   (inside GuardedConfigWrites.for_domain) its domain was removed, or
      #   moved and the answer was not a definite no
      def call
        lifecycle             = Onetime::Jobs::Workers::JobLifecycle
        provider_result       = nil
        provider_api_verified = nil

        provider = @mailer_config.effective_provider
        if Onetime::Mail::ProviderRegistry.provisioning_provider?(provider)
          require_relative '../mail/sender_strategies'
          sender_strategy = Onetime::Mail::SenderStrategies.for_provider(provider)
          creds           = Onetime::Mail::Mailer.provider_credentials(provider)

          # Guard on REQUIRED keys, not hash emptiness: key-level checks stay
          # correct even when a builder bakes non-secret defaults into the
          # hash. Skipping here keeps the doomed API call from running (the
          # strategy would return verified: nil anyway under the tri-state
          # contract) and logs exactly which keys are missing.
          missing = Onetime::Mail::ProviderRegistry.missing_required_credentials(provider, creds)
          if missing.empty?
            provider_result       = sender_strategy.check_provider_verification_status(@mailer_config, credentials: creds)
            provider_api_verified = provider_result[:verified]
            @logger.info "Provider verification check: #{@domain_id}",
              provider: provider,
              verified: provider_result[:verified],
              status: provider_result[:status]
          else
            @logger.info "Skipping provider check: missing #{provider} credentials",
              provider: provider,
              missing_keys: missing
          end
        end

        provider_check_inconclusive = provider_result && provider_api_verified.nil?
        outcome                     = provider_result ? provider_api_verified : @dns_outcome

        # Written through record_job_result!: the outcome lands on the record
        # as stored now (other fields keep their values) and is dropped once
        # the record is gone or sends from another address than the one
        # checked. The same write derives verification_status, so the job
        # that completes second sees the other's outcome.
        stored, = Onetime::CustomDomain::MailerConfig.record_job_result!(
          @mailer_config.domain_id, @mailer_config.from_address, refuted: outcome == false
        ) do |config|
          config.provider_verified = outcome unless provider_check_inconclusive

          # Record provider status when verification fails (or was
          # inconclusive) so the UI can explain why; cleared on verified: true.
          config.last_error = if provider_check_inconclusive
                                "Provider check inconclusive: #{provider_result[:message]}"
                              elsif provider_api_verified == false && provider_result
                                "Provider status: #{provider_result[:status]}"
                              end

          config.provider_check_status       = lifecycle::COMPLETED
          config.provider_check_completed_at = Familia.now.to_i
          config.updated                     = Familia.now.to_i
          config.derive_verification_status
        end

        # The provider's current domain status, so the UI can surface it
        # (e.g. 'verified', 'pending_verification'). provider_dns_data is a
        # jsonkey (its own Redis key) and writes on assignment, so it follows
        # the guarded write, on the record that write returned.
        #
        # An inconclusive result is not written. It has no provider detail
        # (status 'error', no records), so it would replace the status and
        # records the provider last reported with nothing; last_error
        # already says the check was inconclusive.
        if stored && provider_result && !provider_check_inconclusive
          current_provider_data          = stored.provider_dns_data.value || {}
          provider_records               = provider_result.dig(:details, :dns_records) || []
          stored.provider_dns_data.value = current_provider_data.merge(
            'status' => provider_result[:status],
            'dns_records' => provider_records,
            'raw_provider_response' => provider_result[:details],
          )
        end

        stored
      rescue StandardError => ex
        # The check failing must not fail the caller. Complete the job (the
        # caller itself did not crash) without setting provider_verified,
        # since it could not be determined.
        @logger.error "Provider verification check failed for #{@domain_id}", ex
        stored, = Onetime::CustomDomain::MailerConfig.record_job_result!(
          @mailer_config.domain_id, @mailer_config.from_address
        ) do |config|
          config.provider_check_status       = lifecycle::COMPLETED
          config.provider_check_completed_at = Familia.now.to_i
          config.updated                     = Familia.now.to_i
          config.derive_verification_status
        end
        stored
      end
    end
  end
end
