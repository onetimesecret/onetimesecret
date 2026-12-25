# lib/onetime/jobs/workers/sender_check_request.rb
#
# frozen_string_literal: true

module Onetime
  module Jobs
    module Workers
      # What the two sender check workers share: the guarded write of a check,
      # and telling a message of an earlier check request from one of the
      # current request.
      #
      # Each request (ValidateSenderConfig) resets the two checks on the
      # MailerConfig, writes a new mark beside each
      # (dns_check_request_id, provider_check_request_id) and queues one
      # message per check with the same mark (check_request_id). A message
      # of an earlier request can still be delivered after that.
      #
      # While the config is verified, such a message leaves the check of the
      # newer request as it is until it has a result: it does not put the
      # check to processing, and an error, a rate limit or its refusal at
      # the lease takeover limit does not close it. The newer request's own
      # message does that. A result it reaches is recorded like any other,
      # and a definite no demotes the config.
      #
      # A config that is not verified is not spared: the message does what a
      # message of the current request does. Sparing the check there too
      # would let a sender that was never verified read verified, and mail go
      # out from it, in more states than before, and could leave a check in
      # progress with no message to finish it.
      #
      # Used by DnsRecordCheckWorker and DomainValidationWorker.
      module SenderCheckRequest
        private

        # Writes the worker's own check to the stored record
        # (MailerConfig.record_job_result!), while the domain is still stored
        # for the organization it had when the check started. The config
        # handlers of the API write under the same condition. A definite no
        # is recorded after a move too (record_job_result!).
        #
        # @param domain [Onetime::CustomDomain] as loaded when the check started
        # @param mailer_config [Onetime::CustomDomain::MailerConfig] likewise
        # @param refuted [Boolean] whether the check ended with a definite no
        # @yield [stored] the stored record; assign the check's fields
        # @return [Array(Onetime::CustomDomain::MailerConfig, Object), nil] nil
        #   when nothing was written
        def record_check!(domain, mailer_config, refuted: false, &)
          Onetime::Models::Features::GuardedConfigWrites.for_domain(domain) do
            Onetime::CustomDomain::MailerConfig.record_job_result!(
              mailer_config.domain_id, mailer_config.from_address, refuted: refuted, &
            )
          end
        end

        # Whether the config is verified and the worker's check was requested
        # by another request than the message.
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
        def newer_request_has_check?(data, stored, field)
          message_mark = data[:check_request_id].to_s
          return false if message_mark.empty?

          stored_mark = stored.public_send(field).to_s
          return false if stored_mark.empty? || stored_mark == message_mark

          stored.verified?
        end
      end
    end
  end
end
