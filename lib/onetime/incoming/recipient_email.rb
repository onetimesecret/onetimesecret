# lib/onetime/incoming/recipient_email.rb
#
# frozen_string_literal: true

require 'delegate'
require 'truemail'

require_relative '../utils/email_format'

module Onetime
  module Incoming
    # The configured Truemail address pattern and allow and block lists, without
    # two settings that do not belong in a format check.
    class FormatCheckConfiguration < SimpleDelegator
      # The logger writes each refused address in full, to stdout by default.
      def logger = nil

      # validation_type_for replaces :regex with a DNS or SMTP check for its
      # domains, and an outage at startup would then drop a recipient.
      def validation_type_by_domain = {}
    end
    private_constant :FormatCheckConfiguration

    class << self
      # Whether an incoming secret can be sent to this address. Startup and
      # secret creation both ask here, so the form does not offer a recipient
      # that creation then refuses.
      #
      # Truemail accepts some values that address several people, and
      # single_mailbox? accepts a domain without a TLD, so both must pass.
      # Truemail must be configured first.
      #
      # @param email [String] Bare address, no display name
      # @return [Boolean]
      def valid_recipient_email?(email)
        return false unless Onetime::Utils::EmailFormat.single_mailbox?(email)

        Truemail.validate(email.to_s, with: :regex, custom_configuration: format_check_configuration).result.valid?
      rescue EncodingError
        false
      end

      private

      # @return [FormatCheckConfiguration, nil] nil when Truemail is not
      #   configured, which Truemail.validate reports
      def format_check_configuration
        configured = Truemail.configuration
        FormatCheckConfiguration.new(configured) if configured
      end
    end
  end
end
