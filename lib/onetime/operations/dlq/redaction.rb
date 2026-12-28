# lib/onetime/operations/dlq/redaction.rb
#
# frozen_string_literal: true

require 'json'

module Onetime
  module Operations
    module Dlq
      # Takes credentials out of a dead-lettered payload before it is shown.
      #
      # Two queues carry values that are enough on their own to act as somebody:
      #
      # - `dlq.email.message`: reset, verification, sign-in, invitation and
      #   secret links, as the finished body of a raw email or as the token a
      #   template builds its link from.
      # - `dlq.session.revoke`: the id of the session a sweep has to keep, which
      #   is the value of that session's cookie.
      #
      # For email the fields to show are listed and every other one is replaced.
      # A field that a new template adds stays hidden until it is listed here.
      # Payloads of the other queues are returned as they are.
      #
      # This is for display only. Replay and discard work on the message in the
      # broker.
      module Redaction
        module_function

        EMAIL_QUEUE   = 'dlq.email.message'
        SESSION_QUEUE = 'dlq.session.revoke'

        MARKER = '[redacted]'

        # Who the email is for, what it is about and when it was made: what an
        # operator needs to decide on a replay. Free text that a customer typed
        # (a memo) and every form of link or token are left out on purpose.
        EMAIL_DATA_FIELDS = %w[
          to email_address recipient sender_email
          invited_email inviter_email old_email new_email
          organization_name role old_role new_role
          removed_by deleted_by changed_by
          removed_at deleted_at changed_at requested_at enabled_at disabled_at
          login_at revealed_at expires_at
          device_info location provider
          old_plan new_plan plan_name effective_date trial_ends_at days_remaining
          secret_shortid has_passphrase share_domain
          locale
        ].freeze

        RAW_EMAIL_FIELDS = %w[to from subject].freeze

        EMAIL_ENVELOPE_FIELDS = %w[
          template raw domain_id correlation_id event_type customer_extid
        ].freeze

        SESSION_ID_FIELD = 'except_session_id'

        # @param dlq_name [String] a full DLQ name
        # @param payload [Object] the parsed payload, or the message body as text.
        #   The publisher sets no content type, so what it queued comes as text.
        # @return [Object] the payload to show; a body that cannot be read, or not
        #   be written as JSON again, on one of the two queues becomes a marker
        #   with its length
        def payload(dlq_name, payload)
          return payload unless [EMAIL_QUEUE, SESSION_QUEUE].include?(dlq_name)

          parsed = payload.is_a?(String) ? parse(payload) : payload
          return unreadable(payload) unless parsed.is_a?(Hash)

          shown = dlq_name == EMAIL_QUEUE ? email(parsed) : session_sweep(parsed)
          JSON.generate(shown)
          shown
        rescue JSON::JSONError, EncodingError
          unreadable(payload)
        end

        # The payload as text, for a preview. Shorten it after this and not
        # before: a shortened body can no longer be read, so nothing in it can
        # be told apart.
        #
        # @param dlq_name [String]
        # @param body [String] the message body
        # @return [String]
        def text(dlq_name, body)
          shown = payload(dlq_name, body.to_s)
          shown.is_a?(String) ? shown : JSON.generate(shown)
        end

        def email(message)
          message.to_h do |key, value|
            shown = case key
                    when 'data' then only(value, EMAIL_DATA_FIELDS)
                    when 'email' then raw_email(value)
                    else EMAIL_ENVELOPE_FIELDS.include?(key) ? plain(value) : hide(value)
                    end
            [key, shown]
          end
        end

        def raw_email(value)
          shown = only(value, RAW_EMAIL_FIELDS)
          return shown unless value.is_a?(Hash) && value.key?('body')

          shown.merge('body' => "[redacted: auth mail body, #{value['body'].to_s.length} characters]")
        end

        def session_sweep(message)
          return message unless message.key?(SESSION_ID_FIELD)

          message.merge(SESSION_ID_FIELD => hide(message[SESSION_ID_FIELD]))
        end

        def only(value, fields)
          return hide(value) unless value.is_a?(Hash)

          value.to_h { |key, item| [key, fields.include?(key) ? plain(item) : hide(item)] }
        end

        # A listed field is a single value or a list of them. Anything nested
        # deeper is not what the field is listed for.
        def plain(value)
          nested = value.is_a?(Array) ? value : [value]
          nested.any? { |item| item.is_a?(Hash) || item.is_a?(Array) } ? MARKER : value
        end

        # nil stays nil: that a value is missing can be why the email failed.
        def hide(value)
          value.nil? ? nil : MARKER
        end

        def unreadable(body)
          "[redacted: unreadable message, #{body.to_s.length} characters]"
        end

        def parse(body)
          JSON.parse(body)
        rescue JSON::JSONError, EncodingError
          nil
        end

        private_class_method :email, :raw_email, :session_sweep, :only, :plain, :hide, :unreadable, :parse
      end
    end
  end
end
