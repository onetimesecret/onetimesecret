# apps/api/colonel/logic/colonel/get_system_settings.rb
#
# frozen_string_literal: true

require_relative '../base'

module ColonelAPI
  module Logic
    module Colonel
      # Get System Settings
      #
      # @api Returns the current system configuration organized by section:
      #   interface, secret options, authentication, emailer, mail, diagnostics,
      #   and features. Sensitive values such as SMTP credentials and API keys
      #   are masked. Requires colonel role.
      #
      # Logging and billing are not reported: they are separate config objects
      # (Onetime.logging_conf, Onetime.billing_config), not sections of OT.conf.
      class GetSystemSettings < ColonelAPI::Logic::Base
        SCHEMAS = { response: 'systemSettings' }.freeze

        attr_reader :config_sections

        def raise_concerns
          verify_one_of_roles!(colonel: true)
        end

        def process
          @config_sections = {}

          # Interface config (UI and API settings)
          @config_sections[:interface] = Onetime.conf.get('site.interface', {})

          # Secret options (TTL, passphrase, password generation)
          @config_sections[:secret_options] = Onetime.conf.get('site.secret_options', {})

          # Authentication config
          @config_sections[:authentication] = Onetime.conf.get('site.authentication', {})

          # Emailer config (SMTP settings - top-level 'emailer' key). Carries
          # user/pass — deep_copy then recursively mask credential-bearing keys
          # so no secret crosses the wire (host/port/region/from stay visible).
          @config_sections[:emailer] = mask_secrets(deep_copy(Onetime.conf.get('emailer', {})))

          # Mail config (TrueMail validation - top-level 'mail' key). Can carry a
          # verification-API key/token — mask the same way.
          @config_sections[:mail] = mask_secrets(deep_copy(Onetime.conf.get('mail', {})))

          # Diagnostics (top-level 'diagnostics' key)
          # Include full diagnostics config, masking sensitive data
          diagnostics_config                          = Onetime.conf.get('diagnostics', {})
          @config_sections[:diagnostics]              = deep_copy(diagnostics_config)
          # Add redis URI with masked password (and query string) for convenience
          redis_uri                                   = Onetime.conf.get('redis.uri', nil)
          @config_sections[:diagnostics]['redis_uri'] = redis_uri && OT::Utils.redact_uri_userinfo(redis_uri, keep_username: true, mask: '****')

          # Features config (top-level 'features' key). Carries the Approximated
          # API key and the incoming default passphrase — mask the same way
          # (flags, hosts, strategies and limits stay visible).
          @config_sections[:features] = mask_secrets(deep_copy(Onetime.conf.get('features', {})))

          success_data
        end

        private

        # Deep copy a frozen hash structure
        def deep_copy(obj)
          case obj
          when Hash
            obj.transform_values { |v| deep_copy(v) }
          when Array
            obj.map { |v| deep_copy(v) }
          else
            obj
          end
        end

        # Mask a key, keeping last 4 characters visible
        def mask_key(key)
          return nil if key.nil?
          return '****' if key.length <= 4

          ('*' * (key.length - 4)) + key[-4..]
        end

        # Keys whose VALUE is a credential and must be masked. Matches user,
        # pass(word), *secret*, *key*, *token*. Non-secret config (host, port,
        # region, from, from_name, domain, tls, mode) stays visible.
        SECRET_KEY_PATTERN = /user|pass|secret|key|token|password/i
        private_constant :SECRET_KEY_PATTERN

        # Keys that SECRET_KEY_PATTERN matches by name but whose value is a
        # translation lookup key, not a credential
        # (features.regions.jurisdictions[].display_name_i18n_key). The value
        # stays visible.
        I18N_KEY_PATTERN = /i18n_key\z/i
        private_constant :I18N_KEY_PATTERN

        # Keys whose value is a passphrase. A passphrase is short and chosen
        # by a person, so the 4 characters mask_key keeps would show much of
        # it: the value is replaced whole. Every set value is replaced,
        # whatever YAML made of it: an unquoted `[word]` or `{word}` is a
        # passphrase that was meant as text.
        PASSPHRASE_KEY_PATTERN = /passphrase\z/i
        private_constant :PASSPHRASE_KEY_PATTERN

        # Recursively mask every credential-bearing value in a (already
        # deep-copied) config section, keying off the FIELD NAME. A Hash
        # under a secret key is a section and is recursed into.
        def mask_secrets(obj)
          case obj
          when Hash
            obj.each_with_object({}) do |(k, v), acc|
              name   = k.to_s
              acc[k] = if name.match?(PASSPHRASE_KEY_PATTERN)
                         v.nil? ? nil : '****'
                       elsif name.match?(SECRET_KEY_PATTERN) && !name.match?(I18N_KEY_PATTERN)
                         mask_credential(v)
                       else
                         mask_secrets(v)
                       end
            end
          when Array
            obj.map { |v| mask_secrets(v) }
          else
            obj
          end
        end

        # The value of a secret key. Its type is not a test for a credential:
        # YAML gives one to each unquoted value, so a credential is an Integer
        # when it is all digits, a Date when it reads as one, a Symbol when it
        # starts with a colon and an Array when it is in brackets. nil is an
        # unset value, and true and false are a flag
        # (features.organizations.incoming_secrets_enabled).
        def mask_credential(value)
          case value
          when nil, true, false then value
          when Hash             then mask_secrets(value)
          when Array            then value.map { |item| mask_credential(item) }
          else mask_key(value.to_s)
          end
        end

        def success_data
          {
            record: {},
            details: config_sections,
          }
        end
      end
    end
  end
end
