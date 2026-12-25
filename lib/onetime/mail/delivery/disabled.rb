# lib/onetime/mail/delivery/disabled.rb
#
# frozen_string_literal: true

require_relative 'base'

module Onetime
  module Mail
    module Delivery
      # No-op delivery backend for instances that intentionally have no email delivery.
      #
      # Useful for:
      #   - SSO-only deployments with AUTH_AUTOVERIFY=true
      #   - Air-gapped or internal instances without outbound SMTP
      #   - Staging/testing environments
      #
      # Enable with EMAILER_MODE=disabled (or EMAILER_MODE=none).
      # #deliver returns nil with no side effects and no error. A caller that
      # reports the outcome to a person uses #deliver_or_raise, which refuses.
      #
      class Disabled < Base
        def perform_delivery(_email)
          nil
        end

        def delivery_log_status
          'skipped'
        end

        # Marks the backend as one that does not transmit, which keeps it
        # out of the emails_sent counter. The code itself is not reported:
        # perform_delivery returns nil, so Base#deliver returns nil and
        # callers see "nothing dispatched", the same as a suppressed
        # recipient. Callers that need a mailbox to be reachable rely on
        # that nil.
        def not_transmitted_reason
          'disabled'
        end

        protected

        # The transport is off for every recipient, suppressed or not.
        def not_dispatched_reason(_email)
          'disabled'
        end

        private

        def validate_config!
          # No config required
        end
      end
    end
  end
end
