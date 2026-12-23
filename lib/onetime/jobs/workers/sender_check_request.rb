# lib/onetime/jobs/workers/sender_check_request.rb
#
# frozen_string_literal: true

module Onetime
  module Jobs
    module Workers
      # Tells a message of an earlier sender check request from one of the
      # current request, once the current one has verified the config.
      #
      # Each request (ValidateSenderConfig) resets the two checks on the
      # MailerConfig, writes a new mark beside each
      # (dns_check_request_id, provider_check_request_id) and queues one
      # message per check with the same mark (check_request_id). A message
      # of an earlier request can still be redelivered after that. If it put
      # a check of the verified config back to processing and its worker
      # died, the refusal at the lease takeover limit would close that check
      # as failed, and the config would read failed until it is checked
      # again. So it leaves the check as it is.
      #
      # Only a verified config is kept this way. While a check of the newer
      # request is queued or running, or once one has not passed, a message
      # of an earlier request does what a message of the current one does:
      # it puts its check to processing, and closes an active check when it
      # is refused. Sparing the check there too would let the config read
      # verified, and mail go out from its sender, in more states, and could
      # leave a check in progress with no message to finish it.
      #
      # The mark does not decide about results: one that a message reaches is
      # recorded, and an unexpected error marks the check failed.
      #
      # Used by DnsRecordCheckWorker and DomainValidationWorker.
      module SenderCheckRequest
        private

        # Writes the worker's own check to the stored record
        # (MailerConfig.record_job_result!), while the domain is still stored
        # for the organization it had when the check started. The config
        # handlers of the API write under the same condition.
        #
        # @param domain [Onetime::CustomDomain] as loaded when the check started
        # @param mailer_config [Onetime::CustomDomain::MailerConfig] likewise
        # @yield [stored] the stored record; assign the check's fields
        # @return [Array(Onetime::CustomDomain::MailerConfig, Object), nil] nil
        #   when nothing was written
        def record_check!(domain, mailer_config, &)
          Onetime::Models::Features::GuardedConfigWrites.for_domain(domain) do
            Onetime::CustomDomain::MailerConfig.record_job_result!(mailer_config.domain_id, mailer_config.from_address, &)
          end
        end

        # Whether both stored checks have completed and passed, and the
        # worker's own was requested by another request than the message.
        #
        # False when either mark is missing: a message queued, or a record
        # written, by a release without marks, or a check put back by the
        # rollback of a request (ValidateSenderConfig#rollback_reset). The
        # worker then treats the stored check as the message's own.
        #
        # @param data [Hash] the message payload
        # @param stored [Onetime::CustomDomain::MailerConfig] the record as
        #   read by the guarded write
        # @param field [Symbol] the mark beside the worker's own check
        # @return [Boolean]
        def verified_by_another_request?(data, stored, field)
          message_mark = data[:check_request_id].to_s
          return false if message_mark.empty?

          stored_mark = stored.public_send(field).to_s
          return false if stored_mark.empty? || stored_mark == message_mark

          stored.computed_verification_status == 'verified'
        end
      end
    end
  end
end
