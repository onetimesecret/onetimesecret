# lib/onetime/mail/views/sign_in_methods_removed.rb
#
# frozen_string_literal: true

require_relative 'base'

module Onetime
  module Mail
    module Templates
      # Security notification sent when the owner of an address first used a
      # mailed link on an account that an SSO sign-in had opened without a
      # verified address (Auth::Operations::RemoveUnprovenAccess).
      #
      # Required data:
      #   email_address: Account email address
      #   removed_at:    ISO8601 timestamp
      #   removed:       what was removed, names from ITEMS
      #
      # Optional data:
      #   baseuri: Override site base URI
      #
      class SignInMethodsRemoved < Base
        ITEMS = %w[sso passkeys two_factor password api_key connected_apps].freeze

        protected

        def validate_data!
          raise ArgumentError, 'Email address required' unless data[:email_address]
          raise ArgumentError, 'Removed at timestamp required' unless data[:removed_at]
          raise ArgumentError, 'Removed items required' if removed.empty?
        end

        public

        def subject
          EmailTranslations.translate(
            'email.sign_in_methods_removed.subject',
            locale: locale,
            display_domain: display_domain,
          )
        end

        def recipient_email
          data[:email_address]
        end

        def removed_at
          data[:removed_at]
        end

        def removed_at_formatted
          time = Time.parse(removed_at.to_s)
          time.strftime('%B %d, %Y at %H:%M UTC')
        rescue ArgumentError
          removed_at.to_s
        end

        # In the order of ITEMS. A name that is not one of them is left out.
        def removed
          ITEMS & Array(data[:removed]).map(&:to_s)
        end

        def removed_labels
          removed.map { |item| EmailTranslations.translate("email.sign_in_methods_removed.item_#{item}", locale: locale) }
        end

        def security_settings_path
          '/account/settings/profile/security'
        end

        def baseuri
          data[:baseuri] || site_baseuri
        end

        private

        def template_binding
          computed_data = data.merge(
            removed_labels: removed_labels,
            removed_at: removed_at,
            removed_at_formatted: removed_at_formatted,
            security_settings_path: security_settings_path,
            baseuri: baseuri,
          )
          TemplateContext.new(computed_data, locale).get_binding
        end
      end
    end
  end
end
