# apps/api/domains/logic/sender_config/validate_sender_config.rb
#
# frozen_string_literal: true

require 'securerandom'
require 'onetime/models/custom_domain/mailer_config'
require 'onetime/jobs/publisher'
require 'onetime/jobs/workers/job_lifecycle'
require_relative 'base'
require_relative 'serializers'
require_relative 'change_logger'

module DomainsAPI
  module Logic
    module SenderConfig
      # POST Domain Sender DNS Validation (async)
      #
      # Triggers DNS record verification for a custom domain's mail sender
      # configuration. Clears the results of the last check, sets
      # verification_status to 'pending' unless the sender is verified, and
      # enqueues background jobs for actual DNS lookups.
      #
      # A verified sender stays 'verified', and in use, while it is checked
      # again. A definite no demotes it (a record is missing or wrong, or the
      # provider says it is not verified). A check that ends without an answer
      # does not: the response then has last_check_inconclusive.
      #
      # The caller can poll GET /:extid/email-config until both completion
      # timestamps are present (see below).
      #
      # Requires the requesting user to be an organization owner with
      # custom_mail_sender entitlement.
      #
      # ## Enqueued Workers
      #
      # This endpoint enqueues TWO workers that update different fields:
      #
      # 1. DnsRecordCheckWorker (fact-finding, fast):
      #    - Populates: dns_check_results.value (Array with dns_exists, value_matches)
      #    - Populates: dns_verified, dns_check_completed_at (timestamp)
      #
      # 2. DomainValidationWorker (verification, may call provider API):
      #    - Populates: provider_verified, provider_check_completed_at (timestamp)
      #    - Uses DomainValidation::SenderStrategies (different from #1)
      #
      # Each derives verification_status in the write that closes its check
      # (MailerConfig#derive_verification_status).
      #
      # ## Expected State After Completion
      #
      # Poll for: both dns_check_completed_at AND provider_check_completed_at
      # present. Then read verification_status for the final determination.
      # Do not wait for the status to leave 'pending': a verified sender does
      # not go through it.
      #
      # The dns_check_results provide diagnostic detail (which records exist,
      # which values match), while verification_status is the boolean outcome.
      #
      class ValidateSenderConfig < Base
        include Serializers
        include ChangeLogger

        attr_reader :mailer_config

        # What a revalidation resets, grouped by the job that owns the fields.
        # The rollback restores a job's group only while its status field
        # still reads QUEUED, i.e. the job never started (see process).
        JOB_RESET_FIELDS = {
          dns_check_status: [:dns_check_status, :dns_verified, :dns_check_completed_at],
          provider_check_status: [:provider_check_status, :provider_verified, :provider_check_completed_at],
        }.freeze

        # The request mark beside each job's status. The reset writes it; the
        # rollback clears it instead of restoring it (see rollback_reset).
        REQUEST_MARK_FIELDS = {
          dns_check_status: :dns_check_request_id,
          provider_check_status: :provider_check_request_id,
        }.freeze

        VERIFICATION_RESET_FIELDS = ([:verification_status] + JOB_RESET_FIELDS.values.flatten).freeze

        # The reset fields that say what a check found for the sender address.
        # Not restored once the address has changed (see rollback_reset).
        OUTCOME_FIELDS = [:dns_verified, :provider_verified].freeze

        def process_params
          @domain_id = sanitize_identifier(params['extid'])
        end

        def raise_concerns
          raise_form_error('Authentication required', field: :user_id, error_type: :authentication_required) if cust.anonymous?
          raise_form_error('Domain ID required', field: :domain_id, error_type: :missing) if @domain_id.to_s.empty?

          authorize_sender_config!(@domain_id)

          @mailer_config = Onetime::CustomDomain::MailerConfig.find_by_domain_id(@custom_domain.identifier)
          raise_form_error('No sender configuration found for this domain', field: :domain_id, error_type: :missing) unless @mailer_config

          # Require from_address before validation makes sense
          # (provider is resolved from installation-level configuration)
          if @mailer_config.from_address.to_s.empty?
            raise_form_error('Sender configuration must have from_address before validation', field: :from_address, error_type: :missing)
          end

          # Require provisioned DNS records: without them there is nothing to
          # check, and enqueueing would clear verification state for nothing.
          unless @mailer_config.provisioned?
            raise_form_error('Sender configuration must be provisioned before validation', field: :domain_id, error_type: :invalid)
          end
        end

        def process
          OT.ld "[ValidateSenderConfig] Triggering async DNS validation for domain #{@domain_id} by user #{cust.extid}"

          # Acquire lock to prevent concurrent revalidation requests
          lock       = Familia::Lock.new("domain:#{@custom_domain.identifier}:revalidate")
          lock_token = lock.acquire(ttl: 60)
          raise_form_error('Validation already in progress. Please try again.', field: :domain_id, error_type: :conflict) unless lock_token

          model    = Onetime::CustomDomain::MailerConfig
          previous = nil

          # The mark of this request, written beside each check and sent with
          # its message. While the sender is verified, a message an earlier
          # request left in the queue then leaves the checks as they are until
          # it has a result (Workers::SenderCheckRequest).
          check_request_id = SecureRandom.uuid

          begin
            lifecycle = Onetime::Jobs::Workers::JobLifecycle

            # Reset the record as stored now (GuardedConfigWrites), keeping
            # the values it replaces for the rollback. A stale copy would
            # write back, and later restore, whatever a job recorded since
            # raise_concerns loaded it.
            #
            # Set job lifecycle status to QUEUED (jobs are about to be enqueued)
            # Clear outcome fields (nil = unknown/pending)
            # Clear completion timestamps so the UI reflects immediately
            #
            # A verified sender keeps its status: it stays in use until the
            # recheck gives a definite no
            # (MailerConfig#derive_verification_status). Decided on the
            # stored record, whose status is for its current sender address.
            @mailer_config, previous = guarded_config_write do
              model.update_for_domain!(@custom_domain.identifier) do |stored|
                # from_address is not reset. It says which address the
                # replaced outcomes belong to.
                replaced = [:from_address, *VERIFICATION_RESET_FIELDS].to_h { |name| [name, stored.public_send(name)] }

                stored.verification_status         = VERIFICATION_STATUS_PENDING unless stored.verified?
                stored.dns_check_status            = lifecycle::QUEUED
                stored.provider_check_status       = lifecycle::QUEUED
                stored.dns_verified                = nil
                stored.provider_verified           = nil
                stored.dns_check_completed_at      = ''
                stored.provider_check_completed_at = ''
                stored.dns_check_request_id        = check_request_id
                stored.provider_check_request_id   = check_request_id
                stored.updated                     = Familia.now.to_i
                replaced
              end
            end

            # Also clear dns_check_results so stale booleans (dns_exists,
            # value_matches) don't show as verified during pending state. A
            # jsonkey (its own Redis key) writes on assignment.
            previous_dns_check_results             = @mailer_config.dns_check_results&.value
            @mailer_config.dns_check_results.value = nil

            # Enqueue both background validation jobs
            # (user explicitly requested fresh verification via "Verify Now")
            Onetime::Jobs::Publisher.enqueue_dns_record_check(
              @custom_domain.identifier,
              check_request_id: check_request_id,
            )
            Onetime::Jobs::Publisher.enqueue_domain_validation(
              @custom_domain.identifier,
              bypass_cache: true,
              check_request_id: check_request_id,
            )
          rescue StandardError
            # Rollback so nothing stays stuck in 'pending'. Nothing to restore
            # when the reset itself did not happen.
            #
            # The enqueues run in order, so the DNS job can be live (or, with
            # jobs disabled, already complete: the publisher runs it inline)
            # when the second enqueue fails. A job's fields are restored only
            # while its status still reads QUEUED, which means it never
            # started; a job that moved on owns its fields. Restoring the
            # never-enqueued job's prior terminal state is what lets the
            # record settle: derive_verification_status runs here for the
            # case where the other job already completed and found this one
            # QUEUED. verification_status goes back only when neither job
            # started; otherwise the live job, or that derivation, owns it.
            # A record deleted meanwhile is left deleted (update_for_domain_if).
            rollback_reset(model, previous, previous_dns_check_results) if previous
            raise
          ensure
            lock&.release(lock_token) if lock_token
          end

          log_sender_config_event(
            event: :domain_sender_validation_requested,
            domain: @custom_domain,
            org: @organization,
            actor: cust,
            provider: @mailer_config.provider,
          )

          success_data
        end

        def success_data
          {
            user_id: cust.extid,
            record: serialize_sender_config(@mailer_config),
            message: 'DNS validation initiated. Poll GET email-config for status updates.',
          }
        end

        def form_fields
          { domain_id: @domain_id }
        end

        private

        # Restores, per job, the fields the reset replaced (see process).
        #
        # The request mark is cleared, not restored: a message of this
        # request may still be queued. Beside the earlier request's mark it
        # would read as another request's, and leave the restored check of a
        # verified config as it is even when its own run does not finish.
        # Without a mark, any message puts its check to processing
        # (Workers::SenderCheckRequest).
        #
        # The sender address can change between the reset and the rollback:
        # PUT and PATCH do not take the revalidation lock, and they clear both
        # outcomes. The replaced outcomes, and the status derived from them,
        # are then the old address's and are not restored. The other fields
        # are, so the record is as the address change alone would leave it.
        #
        # A check that had not finished when the request came is closed as
        # failed for a sender that is, or was then, verified. Its message may
        # have ended without a result since, and left the check to this request
        # (Workers::SenderCheckRequest); nothing would finish it. If the
        # message still runs, its result is recorded as usual.
        #
        # A sender that was verified when the request came and no longer is was
        # demoted by a definite no. Its status is derived, not put back. When
        # neither stored outcome is that no (Operations::CheckProviderVerification
        # can write the status only), the replaced outcomes are not restored
        # either: they are older, and two passes would verify the sender again.
        #
        # Nothing is written once the domain was removed or moved to another
        # organization. The caller still gets the error of the failed enqueue.
        #
        # @param model [Class] MailerConfig
        # @param previous [Hash{Symbol => Object}] the replaced values
        # @param previous_dns_check_results [Object, nil] the replaced jsonkey value
        # @return [void]
        def rollback_reset(model, previous, previous_dns_check_results)
          lifecycle   = Onetime::Jobs::Workers::JobLifecycle
          not_started = ->(stored, status_field) { stored.public_send(status_field) == lifecycle::QUEUED }
          any_queued  = ->(stored) { JOB_RESET_FIELDS.keys.any? { |status_field| not_started.call(stored, status_field) } }

          stored, untouched = Onetime::Models::Features::GuardedConfigWrites.for_domain(@custom_domain) do
            model.update_for_domain_if(@custom_domain.identifier, any_queued) do |stored|
              same_address = stored.from_address.to_s == previous[:from_address].to_s
              demoted      = same_address && previous[:verification_status] == 'verified' && !stored.verified?
              outdated     = !same_address || (demoted && !outcome_refutes?(stored))
              untouched    = JOB_RESET_FIELDS.keys.select { |status_field| not_started.call(stored, status_field) }
              untouched.each do |status_field|
                fields = JOB_RESET_FIELDS[status_field]
                values = previous.slice(*fields)
                if (stored.verified? || demoted) && lifecycle.active?(previous[status_field])
                  values = fields.zip([lifecycle::FAILED, nil, Familia.now.to_i]).to_h
                end
                values = values.except(*OUTCOME_FIELDS) if outdated
                values.each { |name, value| stored.public_send(:"#{name}=", value) }
                stored.public_send(:"#{REQUEST_MARK_FIELDS[status_field]}=", '')
              end

              if untouched.size == JOB_RESET_FIELDS.size && !demoted
                stored.verification_status = previous[:verification_status] if same_address
              else
                stored.derive_verification_status
              end
              stored.updated = Familia.now.to_i
              untouched
            end
          end
          return unless stored

          # The jsonkey (its own Redis key) belongs to the DNS job's group.
          @mailer_config.dns_check_results.value = previous_dns_check_results if untouched.include?(:dns_check_status)
        rescue Onetime::RecordNotFound
          nil # logged by the guard
        end

        # @return [Boolean] whether a stored check outcome is a definite no
        def outcome_refutes?(stored)
          OUTCOME_FIELDS.any? { |name| stored.parse_boolean_field(stored.public_send(name)) == false }
        end
      end
    end
  end
end
