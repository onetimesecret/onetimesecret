# lib/onetime/operations/delete_sender_domain.rb
#
# frozen_string_literal: true

require 'mail'

require_relative '../mail/sender_strategies'
require_relative '../domain_validation/ascii_hostname'

module Onetime
  module Operations
    # Deletes a sender domain from its mail provider.
    # Extracted from RemoveDomain and DeleteSenderConfig for reuse.
    #
    # Dispatches on the mailer config's effective_provider, so each
    # provider's sender identity is torn down through its own strategy
    # (SES, SendGrid, Lettermint). SMTP is a no-op — there is no remote
    # sender identity to delete. Configs that resolve to no provider, or
    # to a transport without a sender strategy (e.g. 'logger'), are
    # skipped rather than treated as errors.
    #
    # The identity that the installation's own mail is sent with is not
    # deleted. A provider has one identity per sender domain, and a sender
    # config can name the domain of the installation's sender address
    # (emailer.from) or a parent of it. Deleting the identity with that
    # config would take it from the installation as well, so it is left in
    # place and the outcome is :kept. A comparison that raises deletes
    # nothing and reports :failed. An installation address with no domain
    # that can be read protects nothing: the identity is deleted as before.
    #
    # Never raises — all errors are wrapped in the Result.
    # Callers can fire-and-forget: domain/config removal proceeds regardless.
    #
    #   result = DeleteSenderDomain.new(mailer_config: config).call
    #   result.success?  # => true/false
    #   result.outcome   # => :deleted, :absent, :skipped, :kept, or :failed
    #
    class DeleteSenderDomain
      include Onetime::LoggerMethods

      # outcome is the validated strategy outcome, :kept when the identity
      # is the installation's and was left in place, or :failed when the
      # strategy raised or returned an invalid result. success is false only
      # for :failed.
      Result = Data.define(:success, :message, :error, :outcome) do
        def success? = success == true
        def failed? = !success?
      end

      # @param mailer_config [CustomDomain::MailerConfig, nil]
      def initialize(mailer_config:)
        @mailer_config = mailer_config
      end

      def call
        return skipped('no mailer config') unless @mailer_config

        # effective_provider is the single source of truth: it returns the
        # config's provider, or the installation default, already normalized.
        # Legacy configs predating the provider field resolve correctly here
        # via that installation-level fallback.
        provider = @mailer_config.effective_provider.to_s
        return skipped('no effective provider', provider: provider) if provider.empty?
        return skipped("unsupported provider '#{provider}'", provider: provider) unless
          Onetime::Mail::SenderStrategies.supported?(provider)

        credentials = Onetime::Mail::Mailer.provider_credentials(provider)
        strategy    = Onetime::Mail::SenderStrategies.for_provider(provider)
        return kept(provider) if installation_identity?(provider)

        result = strategy.delete_sender_identity(@mailer_config, credentials: credentials)

        validate_deletion_result!(result)

        context = {
          domain_id: @mailer_config.domain_id,
          provider: provider,
          outcome: result[:outcome],
          message: result[:message],
        }
        case result[:outcome]
        when :failed
          logger.error 'Sender domain deletion failed', **context, error: result[:error]
          return Result.new(success: false, message: result[:message], error: result[:error], outcome: :failed)
        when :deleted
          logger.info 'Sender domain deleted', **context
        when :absent
          logger.info 'Sender domain already absent', **context
        when :skipped
          logger.info 'Sender domain deletion skipped (no-op)', **context
        end

        Result.new(success: true, message: result[:message], error: nil, outcome: result[:outcome])
      rescue StandardError => ex
        error = ex.message.to_s
        error = ex.class.to_s if error.strip.empty?
        logger.error 'Sender domain deletion failed',
          domain_id: @mailer_config&.domain_id,
          provider: provider,
          outcome: :failed,
          error: error,
          error_class: ex.class.name
        Result.new(success: false, message: nil, error: error, outcome: :failed)
      end

      private

      # Whether deleting this config's identity would take away the one the
      # installation's own mail is sent with: the installation's sender
      # address (emailer.from) is on the config's sender domain or on a
      # subdomain of it. A provider can let a verified domain cover its
      # subdomains (SES does), so an installation that sends from
      # mail.example.com can depend on the identity of example.com. The
      # installation's provider is not compared: its mail can go through
      # the account that sender identities are registered in under another
      # provider name. Providers that register no identity (SMTP) are not
      # checked; their strategy deletes nothing.
      def installation_identity?(provider)
        return false unless Onetime::Mail::SenderStrategies.supports_provisioning?(provider)

        sender       = address_domain(@mailer_config.from_address)
        installation = address_domain(Onetime::Mail::Mailer.from_address)
        return false unless sender && installation

        installation == sender || installation.end_with?(".#{sender}")
      end

      # The domain of an address in the form DNS uses (lower case, A-labels,
      # no trailing dot), so that two spellings of one domain compare equal.
      #
      # @return [String, nil] nil when the address has no domain part
      def address_domain(address)
        text   = address.to_s.strip
        domain = (parsed_domain(text) || unparsed_domain(text)).to_s.strip.downcase.chomp('.')
        return nil if domain.empty?

        Onetime::DomainValidation::AsciiHostname.call(domain)
      rescue Onetime::DomainValidation::AsciiHostname::ConversionError
        domain
      end

      # emailer.from can have a display name ("Name <address>"). The mail
      # gem reads that and the other RFC 5322 forms.
      def parsed_domain(text)
        domain = ::Mail::Address.new(text).domain.to_s
        domain.empty? ? nil : domain
      rescue StandardError
        nil
      end

      # For an address the mail gem does not read: what follows the last @,
      # inside the angle brackets when the address ends with a pair.
      def unparsed_domain(text)
        _, at, domain = (text[/<([^<>]*)>\z/, 1] || text).rpartition('@')
        at.empty? ? nil : domain
      end

      def kept(provider)
        message = 'kept: the installation sends with this identity'
        logger.info 'Sender domain kept (installation identity)',
          domain_id: @mailer_config.domain_id,
          provider: provider,
          outcome: :kept,
          message: message
        Result.new(success: true, message: message, error: nil, outcome: :kept)
      end

      def validate_deletion_result!(result)
        unless result.is_a?(Hash) && [:outcome, :deleted, :message, :error].all? { |key| result.key?(key) }
          raise ArgumentError, 'Invalid sender deletion result: expected a hash with outcome, deleted, message, and error'
        end
        unless [:deleted, :absent, :skipped, :failed].include?(result[:outcome])
          raise ArgumentError, 'Invalid sender deletion result: unknown outcome'
        end
        unless result[:deleted] == (result[:outcome] == :deleted)
          raise ArgumentError, 'Invalid sender deletion result: deleted contradicts outcome'
        end
        unless nonempty_string?(result[:message])
          raise ArgumentError, 'Invalid sender deletion result: message must be a nonempty string'
        end

        valid_error = result[:outcome] == :failed ? nonempty_string?(result[:error]) : result[:error].nil?
        raise ArgumentError, 'Invalid sender deletion result: error contradicts outcome' unless valid_error
      end

      def nonempty_string?(value)
        value.is_a?(String) && !value.strip.empty?
      end

      def skipped(reason, provider: nil)
        message = "skipped: #{reason}"
        logger.info 'Sender domain deletion skipped (no-op)',
          domain_id: @mailer_config&.domain_id,
          provider: provider,
          outcome: :skipped,
          message: message
        Result.new(success: true, message: message, error: nil, outcome: :skipped)
      end

      def logger
        @logger ||= Onetime.get_logger('Operations')
      end
    end
  end
end
