# apps/api/domains/logic/incoming_config/put_incoming_config.rb
#
# frozen_string_literal: true

require 'onetime/models/custom_domain/homepage_config'
require_relative 'base'
require_relative 'serializers'

module DomainsAPI
  module Logic
    module IncomingConfig
      # Create/Replace Domain Incoming Configuration
      #
      # @api Creates or updates the incoming secrets configuration for a custom domain.
      #   A recipients list, when sent, replaces the stored list. Settings left
      #   out of the request keep their stored values.
      #   Requires the manage_org capability in the organization that owns the
      #   domain, access to that domain, and the incoming_secrets entitlement on
      #   that organization.
      #
      # Request body:
      # - enabled: Boolean (optional, default false). On an existing
      #   configuration, a request that sends settings and omits enabled
      #   leaves it as stored.
      # - recipients: Array of {email, name} objects. Omit to keep the stored list.
      #   A name is cut at IncomingConfig::MAX_NAME_LENGTH characters.
      # - revision: When replacing recipients, send the version from GET or PUT,
      #   or null if unconfigured. A mismatch returns a conflict. Older clients
      #   can omit this check.
      # - passphrase_required: Require passphrase protection for Incoming submissions.
      # - memo_label, memo_prompt: Optional plain text. Blank restores the translated default.
      # - memo_required: Require a memo on submissions to this domain.
      # - max_ttl: Optional lifetime ceiling in seconds, at least 60. Null clears it.
      # - email_disabled: Reserved delivery setting. Delivery continues by email.
      #
      # Response includes:
      # - domain_id: The domain identifier
      # - enabled: Whether incoming secrets is active
      # - recipients: Array of {email, name}
      # - passphrase_required, max_ttl, email_disabled: The stored settings
      # - memo_label, memo_prompt, memo_required: The stored memo settings.
      #   A null label or prompt means the translated default is shown.
      # - max_recipients: Maximum allowed recipients (20)
      # - created_at: Unix timestamp
      # - updated_at: Unix timestamp
      #
      class PutIncomingConfig < Base
        include Serializers

        attr_reader :incoming_config

        def process_params
          @domain_id           = sanitize_identifier(params['extid'])
          @enabled             = parse_boolean(params['enabled'])
          @recipients_provided = params.key?('recipients')
          @recipients          = parse_recipients(params['recipients'])
        end

        def raise_concerns
          # Require authenticated user
          if cust.anonymous?
            raise_form_error(
              'Authentication required',
              error_key: 'api.errors.authentication_required',
              field: :user_id,
              error_type: :authentication_required,
            )
          end

          # Validate domain_id parameter
          if @domain_id.to_s.empty?
            raise_form_error(
              'Domain ID required',
              error_key: 'api.domains.errors.domain_id_required',
              field: :domain_id,
              error_type: :missing,
            )
          end

          # Load domain and organization, verify ownership and entitlement
          authorize_domain_incoming!(@domain_id)
          @settings = validate_settings

          # Validate recipients
          max = Onetime::CustomDomain::IncomingConfig::MAX_RECIPIENTS
          if @recipients.size > max
            raise_form_error(
              "Maximum #{max} recipients allowed",
              error_key: 'api.domains.errors.recipients_max_exceeded',
              args: { max: max },
              field: :recipients,
              error_type: :invalid,
            )
          end

          # Validate recipient emails with Truemail (write path — admin config)
          @recipients.each do |r|
            next if valid_email?(r[:email])

            raise_form_error(
              "Invalid email: #{r[:email]}",
              error_key: 'api.domains.errors.recipients_invalid_email',
              args: { email: r[:email] },
              field: :recipients,
              error_type: :invalid,
            )
          end

          # Check for duplicate emails
          emails = @recipients.map { |r| r[:email] }
          return unless emails.uniq.size != emails.size

          raise_form_error(
            'Duplicate recipient emails not allowed',
            error_key: 'api.domains.errors.recipients_duplicate',
            field: :recipients,
            error_type: :invalid,
          )
        end

        def process
          OT.ld "[PutIncomingConfig] Setting incoming config for domain #{@domain_id} by user #{cust.extid}"

          model            = Onetime::CustomDomain::IncomingConfig
          @incoming_config = guarded_config_write do
            if model.exists_for_domain?(@custom_domain.identifier)
              # Update existing, re-read under WATCH (GuardedConfigWrites) so
              # omitted recipients keep a concurrent writer's list.
              model.update_for_domain!(@custom_domain.identifier) do |config|
                check_recipient_revision!(config)
                config.created  ||= Familia.now.to_i # repair missing created from legacy records
                # A request editing only the new settings leaves delivery as
                # configured. Older recipient-only PUTs retain their semantics.
                config.enabled    = @enabled.to_s if params.key?('enabled') || @settings.empty?
                config.recipients = @recipients if @recipients_provided
                config.apply_settings(@settings)
                config.updated    = Familia.now.to_i
              end.first
            else
              check_recipient_revision!(nil)
              model.create!(
                domain_id: @custom_domain.identifier,
                enabled: @enabled,
                recipients: @recipients,
                **@settings,
              )
            end
          end

          log_homepage_drift unless @incoming_config.ready?

          success_data
        end

        def success_data
          {
            user_id: cust.extid,
            record: serialize_incoming_config_admin(@incoming_config),
          }
        end

        private

        def check_recipient_revision!(config)
          return unless @recipients_provided && params.key?('revision')

          current = config && serialize_incoming_config_admin(config).fetch(:revision)
          return if current == params['revision']

          raise_form_error(
            'Incoming settings changed. Review the current recipients before saving.',
            error_key: 'api.domains.errors.incoming_recipients_changed',
            field: :revision,
            error_type: :conflict,
          )
        end

        def validate_settings
          model       = Onetime::CustomDomain::IncomingConfig
          keys        = model::SETTING_DEFAULTS.keys
          settings    = params.slice(*keys.map(&:to_s)).transform_keys(&:to_sym)
          # Validate the normalized length, but pass original inputs to the
          # model so the write sanitizes the same source as a direct create.
          if (invalid = model.invalid_setting(model.normalize_settings(settings)))
            raise_form_error 'Invalid Incoming Secrets setting',
              error_key: 'api.domains.errors.invalid_incoming_setting',
              field: invalid,
              error_type: :invalid
          end
          settings
        end

        # This write left the config unready (disabled or zero recipients)
        # while the domain's homepage points at the incoming form.
        # Deliberately permissive — blocking would invert the dependency and
        # trap legitimate edits; the bootstrap serializer fails the homepage
        # closed to the trust card — but leave an audit trail so a silently
        # trust-carded homepage is traceable to this write.
        def log_homepage_drift
          homepage = Onetime::CustomDomain::HomepageConfig.find_by_domain_id(@custom_domain.identifier)
          return unless homepage&.enabled? && homepage.incoming_mode?

          OT.li "[PutIncomingConfig] domain=#{@custom_domain.identifier} homepage secrets_mode=incoming " \
                "now unready (enabled=#{@incoming_config.enabled?} recipients=#{@incoming_config.recipients.size}) " \
                "after update by user=#{cust.extid}; public homepage degrades to trust card"
        end
      end
    end
  end
end
