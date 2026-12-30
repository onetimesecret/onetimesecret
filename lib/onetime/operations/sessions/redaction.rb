# lib/onetime/operations/sessions/redaction.rb
#
# frozen_string_literal: true

module Onetime
  module Operations
    module Sessions
      # Takes credentials out of a session payload before it is shown to anyone
      # but the operator at the shell.
      #
      # A session contains more than identity. Some entries name Redis keys that
      # contain the session id, which is the value of the session cookie. Others
      # are the state of an SSO round trip, or a path to return to that can
      # contain a token itself. Rodauth can also keep the token of an emailed
      # link in the session. The JSON-only routes here never let it, and the
      # value is hidden in case one ever does.
      #
      # The fields to show are listed and the value of every other one is
      # replaced. A field that new code or a library adds stays hidden until it
      # is listed here. Its name is still shown, so an operator can see that it
      # is there.
      #
      # This is for display only. It never changes the stored session.
      module Redaction
        extend self

        MARKER = '[redacted]'

        # Single values, or lists of them. Paths, tokens, digests and the name
        # of any key are left out on purpose. The exception is
        # `active_session_id`, which the typed read-out shows as well: a request
        # needs the session cookie, and this value cannot stand in for it.
        FIELDS = %w[
          authenticated authenticated_at authenticated_by auth_method
          account_id external_id account_external_id email role locale
          ip_address user_agent last_seen
          active_session_id authenticated_surface_generation
          awaiting_mfa mfa_verification_start two_factor_auth_setup
          auth_correlation_id mfa_correlation_id
          remember_until remember_me_pending
          organization_id organization_selected_at domain_context
          omniauth_tenant_domain_id omniauth_tenant_host
          omniauth_tenant_started_at omniauth_tenant_outcome_generation
          validated_omniauth_domain_id
          billing_product billing_interval
          entitlement_preview_planid
          error_message info_message success_message
        ].freeze

        # Entries that are a hash, with the fields to show of each.
        NESTED_FIELDS = {
          'authenticated_surface' => %w[kind host id].freeze,
          'elevated_until' => %w[extid exp].freeze,
          'impersonation' => %w[
            id target_extid target_email reason started_at expires_at
          ].freeze,
        }.freeze

        # @param data [Hash] the parsed session payload
        # @return [Hash] a copy to show
        def payload(data)
          data.to_h do |key, value|
            name  = key.to_s
            shown = if NESTED_FIELDS.key?(name)
                      only(value, NESTED_FIELDS[name])
                    elsif FIELDS.include?(name)
                      plain(value)
                    else
                      hide(value)
                    end
            [key, shown]
          end
        end

        private

        def only(value, fields)
          return hide(value) unless value.is_a?(Hash)

          value.to_h { |key, item| [key, fields.include?(key.to_s) ? plain(item) : hide(item)] }
        end

        # A listed field is a single value or a list of them. Anything nested
        # deeper is not what the field is listed for.
        def plain(value)
          nested = value.is_a?(Array) ? value : [value]
          nested.any? { |item| item.is_a?(Hash) || item.is_a?(Array) } ? MARKER : value
        end

        # nil stays nil: that a value is missing can be what an operator needs
        # to know.
        def hide(value)
          value.nil? ? nil : MARKER
        end
      end
    end
  end
end
