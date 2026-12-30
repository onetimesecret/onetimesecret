# lib/onetime/mail/mailer.rb
#
# frozen_string_literal: true

require_relative '../utils/strings' # strict_bool! for boolean provider options
require_relative 'errors'
require_relative 'provider_registry'
require_relative 'delivery/base'
require_relative 'delivery/disabled'
require_relative 'delivery/logger'
require_relative 'delivery/smtp'
require_relative 'delivery/ses'
require_relative 'delivery/sendgrid'
require_relative 'delivery/lettermint'
require_relative 'delivery/smtp2go'
require_relative 'delivery/mailkube'
require_relative 'views/base'
require_relative 'views/secret_link'
require_relative 'views/welcome'
require_relative 'views/password_request'
require_relative 'views/incoming_secret'
require_relative 'views/secret_revealed'
require_relative 'views/expiration_warning'
require_relative 'views/organization_invitation'
require_relative 'views/magic_link'
require_relative 'views/sso_link_verification'
require_relative 'views/email_change_confirmation'
require_relative 'views/email_change_requested'
require_relative 'views/email_changed'
require_relative 'views/new_login_alert'
require_relative 'views/mfa_enabled'
require_relative 'views/mfa_disabled'
require_relative 'views/sign_in_methods_removed'
require_relative 'views/password_changed'
require_relative 'views/role_changed'
require_relative 'views/member_removed'
require_relative 'views/organization_deleted'
require_relative 'views/trial_expiring'
require_relative 'views/subscription_changed'

module Onetime
  module Mail
    # Unified mailer for Onetime Secret.
    #
    # Provides a simple interface for sending emails with support for
    # multiple delivery backends (SMTP, SES, SendGrid) and ERB templates.
    #
    # Configuration is determined from:
    #   1. emailer.* settings (OT.conf.get('emailer.host', nil), ...)
    #   2. Environment variables (fallback)
    #
    # Example usage:
    #   # Send a secret link email
    #   Onetime::Mail::Mailer.deliver(:secret_link,
    #     secret: secret_obj,
    #     recipient: "user@example.com",
    #     sender_email: "sender@example.com"
    #   )
    #
    #   # Using template class directly
    #   template = Onetime::Mail::Templates::SecretLink.new(
    #     secret: secret,
    #     recipient: "user@example.com",
    #     sender_email: "sender@example.com"
    #   )
    #   Onetime::Mail::Mailer.deliver_template(template)
    #
    class Mailer
      class << self
        # Deliver an email using a named template
        # @param template_name [Symbol] Template name (:secret_link, :welcome, etc.)
        # @param data [Hash] Template data
        # @param locale [String] Locale code (default: 'en')
        # @return [Object, Delivery::NotTransmitted, nil] Delivery response
        #   (see Delivery::Base#deliver)
        def deliver(template_name, data = {}, locale: 'en', sender_config: nil)
          template_class = template_class_for(template_name)
          template       = template_class.new(data, locale: locale)
          deliver_template(template, sender_config: sender_config)
        end

        # Deliver an email using a template instance
        # @param template [Templates::Base] Template instance
        # @return [Object] Delivery response
        def deliver_template(template, sender_config: nil)
          backend    = resolve_backend(sender_config)
          use_sender = sender_config&.enabled? && sender_config.verified?

          email = template.to_email(
            from: use_sender ? sender_config.from_address : from_address,
            reply_to: use_sender && sender_config.reply_to ? sender_config.reply_to : reply_to_address(template),
          )
          dispatch(backend, email)
        end

        # Deliver a raw email hash (for Rodauth integration)
        # @param email [Hash] Email with :to, :from, :subject, :body keys
        # @return [Object] Delivery response
        def deliver_raw(email, sender_config: nil)
          backend    = resolve_backend(sender_config)
          use_sender = sender_config&.enabled? && sender_config.verified?

          normalized = {
            # Let the demo delivery guard inspect the whole list before
            # Base normalizes it to a single recipient.
            to: Onetime.demo_mode.enabled? ? email[:to] : extract_email_address(email[:to]),
            from: use_sender ? sender_config.from_address : (extract_email_address(email[:from]) || from_address),
            reply_to: use_sender && sender_config.reply_to ? sender_config.reply_to : email[:reply_to]&.to_s,
            subject: email[:subject]&.to_s,
            text_body: email[:body]&.to_s,
            html_body: email[:html_body]&.to_s,
          }
          dispatch(backend, normalized)
        end

        # Get the configured delivery backend
        # @return [Delivery::Base]
        def delivery_backend
          @delivery_backend ||= create_delivery_backend
        end

        # Reset the delivery backend (useful for testing)
        def reset!
          @delivery_backend = nil
        end

        # Build the delivery backend once to check the emailer configuration,
        # without memoizing it. The boot check (CheckEmailerConfig) uses this
        # so a bad config shows up on deploy instead of on the first send.
        #
        # @return [String] the transport the backend was built for
        # @raise [ConfigurationError] when the configuration cannot build it
        def validate_delivery_config!
          create_delivery_backend
          backend_provider
        end

        # Get the configured from address
        # @return [String]
        def from_address
          OT.conf&.get('emailer.from', nil) || ENV['FROM_EMAIL'] || 'noreply@example.com'
        end

        # Get the configured from name
        # @return [String, nil]
        def from_name
          from_name = OT.conf&.get('emailer.from_name', nil)
          return from_name if from_name

          fromname = OT.conf&.get('emailer.fromname', nil)
          log_info "[mail] DEPRECATION: 'fromname' config is deprecated since v0.23, use 'from_name' instead" if fromname
          fromname
        end

        # Get provider-specific credentials for API access
        # @param provider [String] Provider name ('ses', 'sendgrid', 'lettermint', 'smtp')
        # @return [Hash] Provider credentials from the emailer config
        # @example
        #   Onetime::Mail::Mailer.provider_credentials('ses')
        #   # => { 'region' => 'us-east-1', 'access_key_id' => '...', 'secret_access_key' => '...' }
        def provider_credentials(provider)
          config = build_provider_config(provider)

          # Sender-domain provisioning is decoupled from the install-level
          # transactional mailer (EMAILER_MODE / EMAILER_REGION / SMTP_*).
          # Provider-specific settings come from email_providers.<provider> so an
          # operator can run, e.g., SMTP for transactional delivery while
          # provisioning sender domains through SES — without EMAILER_REGION or
          # the SMTP credentials (SMTP_USERNAME/SMTP_PASSWORD, which
          # build_provider_config resolves as emailer.user/pass) leaking into the
          # SES provisioning client. email_providers.ses.{region,access_key_id,
          # secret_access_key} default to the dedicated CUSTOM_MAIL_SES_* vars
          # (falling back to AWS_REGION / AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY),
          # so these override the emailer-derived values whenever set. When none
          # are set (e.g. EMAILER_MODE=ses, where emailer.user is the AWS key),
          # the override is skipped and the emailer-derived value is kept. The
          # delivery path (create_delivery_backend) uses emailer config directly.
          if provider.to_s.downcase == 'ses'
            %w[region access_key_id secret_access_key].each do |key|
              value       = OT.conf&.get(['email_providers', 'ses', key], nil)
              config[key] = value.to_s unless value.to_s.empty?
            end
          end

          config
        end

        # Returns the provider for custom mail sender domain provisioning.
        #
        # Resolves, in order: the explicit `sender_provider` emailer config,
        # then the transport the emailer config names (configured_provider,
        # e.g. EMAILER_MODE). Not determine_provider: demo mode turns the
        # transport off there, which decides whether mail is sent and names
        # no provider to set sender domains up with ('disabled' has no
        # sender strategy).
        # Public because per-domain sender configs fall back to it when they
        # carry no explicit provider (see MailerConfig#effective_provider).
        #
        # @return [String] Lowercased provider name (e.g. 'ses', 'lettermint')
        def determine_sender_provider
          sp = OT.conf&.get('emailer.sender_provider', nil)
          return sp.to_s.downcase.strip if sp.is_a?(String) && !sp.strip.empty?

          configured_provider
        end

        # Resolves the active delivery transport: 'disabled' in demo mode
        # without a mail allow list, else the one the emailer config names
        # (configured_provider).
        # Public because it is a plain config query with legitimate callers
        # outside the mailer (e.g. the deliverability feedback sync choosing
        # which provider list to pull).
        #
        # @return [String] provider name: 'ses' | 'sendgrid' | 'lettermint' |
        #   'smtp2go' | 'smtp' | 'mailkube' | 'logger' (the safe fallback).
        def determine_provider
          return 'disabled' if Onetime.demo_mode.mail_disabled?

          configured_provider
        end

        # Transports that are not in the ProviderRegistry: disabled/none
        # swallow mail, logger writes it to the log.
        BUILT_IN_TRANSPORTS = %w[disabled none logger].freeze

        # The transport the delivery backend is built for: determine_provider,
        # except that a name which is neither a registered provider nor a
        # built-in transport resolves to 'logger', the backend such a name
        # falls back to. Config-only; no backend is created. The name is the
        # canonical one (lowercase, no surrounding whitespace), as the
        # ProviderRegistry matches it.
        #
        # @return [String] a registered provider name, 'logger', 'disabled'
        #   or 'none'
        def backend_provider(configured = determine_provider)
          descriptor = ProviderRegistry.descriptor(configured)
          return descriptor.name if descriptor

          name = configured.to_s.strip.downcase
          BUILT_IN_TRANSPORTS.include?(name) ? name : 'logger'
        end

        private

        # Template names whose view classes are only defined when billing is
        # enabled (each billing view wraps its class in
        # `if Onetime.billing_config.enabled?`). Referencing the constant while
        # billing is off raises NameError, so template_class_for rejects these
        # names with the normal ArgumentError before the case reaches them.
        BILLING_TEMPLATE_NAMES = [
          :trial_expiring,
          :subscription_changed,
        ].freeze
        private_constant :BILLING_TEMPLATE_NAMES

        # Hands a message to a backend. A recipient the demo mail policy
        # refuses is not sent and is not an error on this path: nil, as for
        # a suppressed recipient (the backend logged it as blocked). Nothing
        # was handed to a provider and a retry would be refused again;
        # raising made the queue worker record a permanent failure and
        # reject the message to the DLQ.
        #
        # @return [Object, Delivery::NotTransmitted, nil] see Delivery::Base#deliver
        def dispatch(backend, email)
          backend.deliver(email)
        rescue Onetime::Mail::RecipientBlocked
          nil
        end

        # The transport the emailer config names: the explicit `mode`, else
        # auto-detection from the credentials present. Demo mode is not
        # consulted (see determine_provider).
        #
        # @return [String] provider name, as for determine_provider
        def configured_provider
          mode = OT.conf&.get('emailer.mode', nil).to_s.strip.downcase

          return mode if mode && !mode.empty?

          # Test environment always uses logger
          return 'logger' if ENV['RACK_ENV'] == 'test'

          # Auto-detect provider from config keys. Each ProviderRegistry
          # descriptor declares its detect_keys; the registry order is the
          # precedence order (e.g. region+user -> ses is tested before
          # host -> smtp). No match -> logger (safe fallback).
          ProviderRegistry.detect_provider || 'logger'
        end

        def template_class_for(name)
          sym = name.to_sym

          if BILLING_TEMPLATE_NAMES.include?(sym) && !Onetime.billing_config.enabled?
            raise ArgumentError, "Unknown template: #{name} (billing disabled)"
          end

          case sym
          when :secret_link
            Templates::SecretLink
          when :welcome
            Templates::Welcome
          when :password_request
            Templates::PasswordRequest
          when :incoming_secret
            Templates::IncomingSecret
          when :secret_revealed
            Templates::SecretRevealed
          when :expiration_warning
            Templates::ExpirationWarning
          when :organization_invitation
            Templates::OrganizationInvitation
          when :sso_link_verification
            Templates::SsoLinkVerification
          when :email_change_confirmation
            Templates::EmailChangeConfirmation
          when :email_change_requested
            Templates::EmailChangeRequested
          when :email_changed
            Templates::EmailChanged
          when :new_login_alert
            Templates::NewLoginAlert
          when :mfa_enabled
            Templates::MfaEnabled
          when :mfa_disabled
            Templates::MfaDisabled
          when :sign_in_methods_removed
            Templates::SignInMethodsRemoved
          when :password_changed
            Templates::PasswordChanged
          when :role_changed
            Templates::RoleChanged
          when :member_removed
            Templates::MemberRemoved
          when :organization_deleted
            Templates::OrganizationDeleted
          when :trial_expiring
            Templates::TrialExpiring
          when :subscription_changed
            Templates::SubscriptionChanged
          else
            raise ArgumentError, "Unknown template: #{name}"
          end
        end

        # Building the backend reads only install configuration, never the
        # message, so anything config-shaped it raises is a ConfigurationError.
        # The backends raise that themselves (validate_config!); the rescue
        # below also covers an ArgumentError from a backend check and the
        # Onetime::ConfigError that strict boolean coercion raises (smtp2go
        # fastaccept). Without it the worker would read either as a malformed
        # message, or retry it as an unexpected error.
        def create_delivery_backend
          configured = determine_provider
          provider   = backend_provider(configured)
          unless provider == configured
            log_error "[mail] Unknown provider '#{configured}', falling back to logger"
          end
          config     = build_provider_config(configured)
          descriptor = ProviderRegistry.descriptor(provider)

          backend = if descriptor
                      descriptor.delivery_class.new(config)
                    elsif provider == 'logger'
                      Delivery::Logger.new(config)
                    else
                      Delivery::Disabled.new(config)
                    end

          log_info "[mail] Using #{provider} delivery backend"
          backend
        rescue ConfigurationError
          raise
        rescue *config_error_classes => ex
          raise ConfigurationError.new(ex.message, provider: provider)
        end

        # Error classes create_delivery_backend reports as ConfigurationError.
        # Onetime::ConfigError is absent when the mail library is loaded on
        # its own.
        def config_error_classes
          [ArgumentError, (Onetime::ConfigError if defined?(Onetime::ConfigError))].compact
        end

        # Returns the delivery backend for the given sender config.
        # Currently always uses the global backend — per-domain sender
        # identity is applied at the email level (from/reply_to override),
        # not at the backend level.
        def resolve_backend(_sender_config)
          delivery_backend
        end

        # Logging helpers that work with or without OT defined
        def log_info(message)
          if defined?(OT) && OT.respond_to?(:info)
            OT.info message
          else
            puts message
          end
        end

        def log_error(message)
          if defined?(OT) && OT.respond_to?(:le)
            OT.le message
          else
            warn message
          end
        end

        def build_provider_config(provider)
          descriptor = ProviderRegistry.descriptor(provider)
          return {} unless descriptor

          # Each descriptor names its config-builder method (the
          # *_provider_config methods below).
          send(descriptor.provider_config_method)
        end

        # Treat a blank config value as absent.
        #
        # config.defaults.yaml renders `pass: "<%= ENV['SMTP_PASSWORD'] %>"`
        # (quoted so credentials with YAML-significant characters survive), so
        # an unset SMTP_PASSWORD arrives here as "" rather than nil. "" is
        # truthy, which made every `conf['pass'] || ENV.fetch(...)` chain below
        # stop at the empty string and never reach SENDGRID_API_KEY,
        # AWS_SECRET_ACCESS_KEY, etc. Run each candidate through this so the
        # first non-blank value wins, as the env reference documents.
        #
        # @param value [Object, nil]
        # @return [Object, nil] value, or nil when nil/blank
        def present(value)
          value.to_s.strip.empty? ? nil : value
        end

        def smtp_provider_config
          auth = OT.conf&.get('emailer.auth', nil)
          {
            'host' => present(OT.conf&.get('emailer.host', nil)) || present(ENV.fetch('SMTP_HOST', nil)),
            'port' => present(OT.conf&.get('emailer.port', nil)) || present(ENV.fetch('SMTP_PORT', nil)),
            'username' => present(OT.conf&.get('emailer.user', nil)) || present(ENV.fetch('SMTP_USERNAME', nil)),
            'password' => present(OT.conf&.get('emailer.pass', nil)) || present(ENV.fetch('SMTP_PASSWORD', nil)),
            # Not `present(...) || ENV`: `||` would drop an explicit
            # `auth: false` and select PLAIN, where Delivery::SMTP rejects
            # it. A blank value still falls through to SMTP_AUTH.
            'auth' => present(auth).nil? ? present(ENV.fetch('SMTP_AUTH', nil)) : auth,
            'domain' => present(OT.conf&.get('emailer.domain', nil)) || present(ENV.fetch('SMTP_DOMAIN', nil)),
            'tls' => OT.conf&.get('emailer.tls', nil),
            'ssl' => OT.conf&.get('emailer.ssl', nil),
            'allow_unauthenticated_fallback' => OT.conf&.get('emailer.allow_unauthenticated_fallback', nil),
          }
        end

        def ses_provider_config
          {
            'region' => ses_region,
            'access_key_id' => present(OT.conf&.get('emailer.user', nil)) || present(ENV.fetch('AWS_ACCESS_KEY_ID', nil)),
            'secret_access_key' => present(OT.conf&.get('emailer.pass', nil)) || present(ENV.fetch('AWS_SECRET_ACCESS_KEY', nil)),
          }
        end

        # Placeholder emailer.region renders when EMAILER_REGION is unset
        # (`region: <%= ENV['EMAILER_REGION'] || 'smtp' %>`). It keeps the
        # SMTP-shaped config valid but is not an AWS region.
        SES_REGION_PLACEHOLDER = 'smtp'
        private_constant :SES_REGION_PLACEHOLDER

        # Resolve the SES region: EMAILER_REGION (emailer.region), then
        # AWS_REGION. The 'smtp' placeholder default is not a region, so it is
        # skipped rather than handed to Aws::SESV2::Client. Returns nil when
        # nothing is configured; Delivery::SES applies its own us-east-1
        # default and provisioning reports the key as missing.
        def ses_region
          region = present(OT.conf&.get('emailer.region', nil))
          region = nil if region.to_s.strip == SES_REGION_PLACEHOLDER
          region || present(ENV.fetch('AWS_REGION', nil))
        end

        def sendgrid_provider_config
          {
            'api_key' => present(OT.conf&.get('emailer.sendgrid_api_key', nil)) ||
              present(OT.conf&.get('emailer.pass', nil)) ||
              present(ENV.fetch('SENDGRID_API_KEY', nil)),
          }
        end

        def mailkube_provider_config
          api_key = present(ENV.fetch('MAILKUBE_API_KEY', nil))
          # No key, no credentials: {} as smtp2go_provider_config signals it,
          # so the suffix never makes a keyless hash look configured.
          return {} unless api_key

          {
            'api_key' => api_key,
            'user_agent_suffix' => present(ENV.fetch('MAILKUBE_USER_AGENT_SUFFIX', nil)),
          }.compact
        end

        def lettermint_provider_config
          {
            # Sending API token (x-lettermint-token header) - for email delivery
            'api_token' => present(OT.conf&.get('emailer.lettermint_api_token', nil)) ||
              present(OT.conf&.get('email_providers.lettermint.api_token', nil)) ||
              present(OT.conf&.get('emailer.pass', nil)) ||
              present(ENV.fetch('LETTERMINT_API_TOKEN', nil)),
            # Team API token (Authorization: Bearer header) - for domain provisioning
            'team_token' => OT.conf&.get('emailer.lettermint_team_token', nil) ||
              OT.conf&.get('email_providers.lettermint.team_token', nil) ||
              ENV.fetch('LETTERMINT_TEAM_TOKEN', nil),
            'base_url' => OT.conf&.get('emailer.lettermint_base_url', nil) ||
              OT.conf&.get('email_providers.lettermint.api_base_url', nil) ||
              ENV.fetch('LETTERMINT_BASE_URL', nil),
            'timeout' => OT.conf&.get('emailer.lettermint_timeout', nil),
          }.compact
        end

        def smtp2go_provider_config
          # Single API key covers both email delivery and domain provisioning
          api_key = OT.conf&.get('emailer.smtp2go_api_key', nil) ||
                    OT.conf&.get('email_providers.smtp2go.api_key', nil) ||
                    ENV.fetch('SMTP2GO_API_KEY', nil)

          # Without the API key nothing SMTP2GO-related can work, so signal
          # no-credentials with an empty hash (same contract as lettermint
          # with no tokens). The subdomain/base_url defaults below would
          # otherwise survive .compact and defeat the `creds.empty?` guards
          # in DomainValidationWorker / check_essentials!. The DNS validation
          # layer reads subdomain defaults independently via
          # DomainValidation::SenderStrategies::ProviderConfig, and
          # Smtp2goSenderStrategy applies its own defaults, so nothing needs
          # these values when the key is absent.
          return {} if api_key.to_s.empty?

          {
            'api_key' => api_key,
            'base_url' => OT.conf&.get('email_providers.smtp2go.api_base_url', nil) || ENV.fetch('SMTP2GO_BASE_URL', nil),
            # Subdomains for the SPF/Return-Path and tracking CNAME records
            'returnpath_subdomain' => OT.conf&.get('email_providers.smtp2go.returnpath_subdomain', nil) ||
              ENV.fetch('CUSTOM_MAIL_SMTP2GO_RETURNPATH_SUBDOMAIN', 'bounce'),
            'tracking_subdomain' => OT.conf&.get('email_providers.smtp2go.tracking_subdomain', nil) ||
              ENV.fetch('CUSTOM_MAIL_SMTP2GO_TRACKING_SUBDOMAIN', 'track'),
            'timeout' => OT.conf&.get('emailer.smtp2go_timeout', nil),
            # Always a real boolean, never nil: .compact must not drop it,
            # otherwise Delivery::Smtp2go falls back to its own default and
            # the configured value never reaches the payload.
            'fastaccept' => smtp2go_fastaccept,
          }.compact
        end

        # Resolve the SMTP2GO fastaccept toggle.
        #
        # The provider config section wins (config.defaults.yaml already
        # evaluates CUSTOM_MAIL_SMTP2GO_FASTACCEPT to a boolean there); the
        # ENV read is the fallback for configs built without that template.
        # Default false = synchronous per-recipient accounting, so a failed
        # delivery raises instead of disappearing into fire-and-forget.
        #
        # @return [Boolean] never nil — see the .compact note above
        def smtp2go_fastaccept
          raw = OT.conf&.get('email_providers.smtp2go.fastaccept', nil)
          unless raw.nil?
            return Onetime::Utils::Strings.strict_bool!(
              "email_providers.smtp2go 'fastaccept'", raw, default: false
            )
          end

          Onetime::Utils::Strings.strict_bool!(
            'CUSTOM_MAIL_SMTP2GO_FASTACCEPT', ENV.fetch('CUSTOM_MAIL_SMTP2GO_FASTACCEPT', nil), default: false
          )
        end

        def reply_to_address(template)
          # Some templates may have a specific reply-to
          template.data[:reply_to] || template.data[:sender_email]
        end

        def extract_email_address(value)
          return nil if value.nil?

          # Check for Array specifically, not respond_to?(:first)
          # because String#first returns the first character in Ruby 3.x
          if value.is_a?(Array)
            value.first&.to_s
          else
            value.to_s
          end
        end
      end
    end
  end
end
