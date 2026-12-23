# lib/onetime/jobs/workers/sender_check_request.rb
#
# frozen_string_literal: true

module Onetime
  module Jobs
    module Workers
      # Tells a message of an earlier sender check request from one of the
      # current request.
      #
      # Each request (ValidateSenderConfig) resets the two checks on the
      # MailerConfig, writes a new mark beside each
      # (dns_check_request_id, provider_check_request_id) and queues one
      # message per check with the same mark (check_request_id). A message
      # of an earlier request can still be redelivered after that. It may
      # run, and its result is recorded as any other, but the status of the
      # newer request's check is not its to change before it has a result:
      # it does not put that check back to processing, and when it is
      # refused at the lease takeover limit it does not close it. The newer
      # request has its own message for that.
      #
      # Used by DnsRecordCheckWorker and DomainValidationWorker.
      module SenderCheckRequest
        private

        # False when either mark is missing: a message queued, or a record
        # written, by a release without marks. The worker then treats the
        # stored check as the message's own.
        #
        # @param data [Hash] the message payload
        # @param stored [Onetime::CustomDomain::MailerConfig] the record as
        #   read by the guarded write
        # @param field [Symbol] the mark beside the worker's own check
        # @return [Boolean]
        def check_of_another_request?(data, stored, field)
          message_mark = data[:check_request_id].to_s
          return false if message_mark.empty?

          stored_mark = stored.public_send(field).to_s
          !stored_mark.empty? && stored_mark != message_mark
        end
      end
    end
  end
end
