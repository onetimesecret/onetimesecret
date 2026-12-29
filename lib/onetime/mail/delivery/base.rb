# lib/onetime/mail/delivery/base.rb
#
# frozen_string_literal: true

require 'openssl'
require 'mail'
require_relative '../errors'
require_relative '../../demo_mode'
require_relative '../../utils/email_format'

module Onetime
  module Mail
    module Delivery
      # Abstract base class for email delivery backends.
      # Subclasses implement provider-specific delivery logic.
      #
      # All backends accept a standardized email hash:
      #   {
      #     to: "recipient@example.com",
      #     from: "sender@example.com",
      #     reply_to: "reply@example.com",  # optional
      #     subject: "Email subject",
      #     text_body: "Plain text content",
      #     html_body: "<html>...</html>"    # optional
      #   }
      #
      # What Base#deliver returns when the backend handled the message
      # without handing it to a mail provider (see Base#transmits?). It is
      # deliberately not nil: nil means nothing was done with the message at
      # all, and callers that need a mailbox to have been reachable refuse on
      # nil. A log-only delivery in development must not trip that refusal.
      #
      #   reason   - reason code, the backend's not_transmitted_reason
      #   response - whatever the backend's perform_delivery returned
      NotTransmitted = Data.define(:reason, :response)

      class Base
        # A mailbox with a display name: Name <local@domain>, or with the name
        # in quotation marks. Captures the address.
        NAMED_MAILBOX = /\A(?:"(?>(?:[^"\\]|\\.)*)"\s*|[^"<>,;:@()\[\]\\]*)<([^<>]+)>\z/

        attr_reader :config

        # Network errors common across all providers
        NETWORK_ERRORS = [
          Errno::ECONNREFUSED,
          Errno::ECONNRESET,
          Errno::ETIMEDOUT,
          Net::OpenTimeout,
          Net::ReadTimeout,
          IOError,
          SocketError,
          OpenSSL::SSL::SSLError,
        ].freeze

        # Top-level config keys are stringified at the boundary so callers
        # may pass symbol- or string-keyed hashes interchangeably (e.g.
        # BYOK backends built with api_key:/api_token:); subclasses read
        # string keys only (config['api_key']).
        def initialize(config = {})
          @config = (config || {}).transform_keys(&:to_s)
          validate_config!
        end

        # Deliver an email message with unified error handling.
        # Subclasses implement perform_delivery and classify_error.
        # @param email [Hash] Email parameters (to, from, subject, text_body, html_body)
        # @return [Object, NotTransmitted, nil] Provider-specific response when
        #   a provider accepted the message. nil when nothing was done with it
        #   (suppressed recipient, or the Disabled backend, whose
        #   perform_delivery returns nil). NotTransmitted when a backend that
        #   does not transmit still handled it (Logger).
        # @raise [DeliveryError] when the send fails, and when the recipient is
        #   not one mailbox (see #require_single_mailbox!)
        # @raise [RecipientBlocked] when the demo mail policy refuses a
        #   recipient. Mailer turns it into nil for every send that goes
        #   through it (Mailer.dispatch).
        def deliver(email)
          # Check before normalization, which can reduce arrays to one recipient.
          enforce_demo_policy!(email[:to]) if transmits?
          email = normalize_email(email)

          # Outbound suppression guard: never send to an address with a recorded
          # bounce/complaint — repeat sends to known-bad addresses are what burn
          # sender reputation. One Redis lookup, fail-open (see the helper).
          if suppressed_recipient?(email)
            log_delivery(email, 'suppressed')
            return nil
          end

          require_single_mailbox!(email)

          result = perform_delivery(email)
          log_delivery(email, delivery_log_status)
          return not_transmitted(result) unless transmits?

          record_sent_metric
          result
        rescue Onetime::Mail::RecipientBlocked
          # The demo mail policy refused a recipient, here or on the final
          # SMTP envelope. An expected outcome: one log line, no error log.
          log_blocked(email)
          raise
        rescue Onetime::Mail::DeliveryError
          raise # pass-through, no double-wrap
        rescue StandardError => ex
          log_error(email, ex)
          record_sync_bounce(email, ex)
          transient = classify_error(ex) == :transient
          raise Onetime::Mail::DeliveryError.new(
            "#{provider_name} delivery error: #{ex.message}",
            original_error: ex,
            transient: transient,
          )
        end

        # Deliver for a caller that tells a person whether the message went
        # out: the test sends and `bin/ots email send`. Same as #deliver,
        # except that nil raises. The outcome is then a DeliveryError, like
        # the other reasons a send does not go out, and a caller cannot read
        # it as sent by ignoring the return value.
        # @param email [Hash] see #deliver
        # @return [Object, NotTransmitted] see #deliver, never nil
        # @raise [NotDispatched] when the backend did nothing with the message
        # @raise [DeliveryError] see #deliver
        def deliver_or_raise(email)
          result = deliver(email)
          raise Onetime::Mail::NotDispatched, not_dispatched_reason(email) if result.nil?

          result
        end

        # Subclass hook: provider-specific send logic
        # @param email [Hash] Normalized email parameters
        # @return [Object] Provider-specific response
        def perform_delivery(email)
          raise NotImplementedError, "#{self.class} must implement #perform_delivery"
        end

        # Subclass hook: classify provider-specific errors.
        # Returns :transient, :fatal, or :unknown.
        # :unknown defaults to non-transient (fail fast).
        # @param error [StandardError] The error to classify
        # @return [Symbol] :transient, :fatal, or :unknown
        def classify_error(error)
          return :transient if NETWORK_ERRORS.any? { |klass| error.is_a?(klass) }

          :unknown
        end

        # Override in subclasses to change the log status label
        # @return [String]
        def delivery_log_status
          'sent'
        end

        # Subclass hook: the reason code for a backend that does not hand
        # messages to a mail provider (Logger, Disabled). nil, the default,
        # means the backend transmits.
        #
        # This is the one place a backend says so. The emails_sent counter and
        # the value #deliver returns both derive from it, so a caller recording
        # the outcome (EmailWorker) cannot count a message as sent that the
        # counter did not. The code reaches callers only through
        # NotTransmitted, so only when perform_delivery returned a response
        # (see #not_transmitted).
        # @return [String, nil]
        def not_transmitted_reason
          nil
        end

        # @return [Boolean] whether a successful perform_delivery means a mail
        #   provider accepted the message
        def transmits?
          not_transmitted_reason.nil?
        end

        # Provider name for logging
        # @return [String]
        def provider_name
          self.class.name.split('::').last
        end

        protected

        def enforce_demo_policy!(addresses)
          return if Onetime.demo_mode.permits_mail_to?(addresses)

          raise Onetime::Mail::RecipientBlocked, 'Recipient blocked by demo mail policy'
        end

        # The stack sends to one mailbox (see #normalize_recipients). Refuse a
        # recipient that a mail parser can read as a list or as a different
        # address: the checks above this layer looked at the text, but the
        # parser in the backend or at the provider decides who gets the mail.
        # A blank recipient is left to the backend, as before.
        def require_single_mailbox!(email)
          given     = email[:to].to_s
          recipient = given.scrub.strip
          return if recipient.empty?

          format  = Onetime::Utils::EmailFormat
          mailbox = recipient[NAMED_MAILBOX, 1] || recipient
          return if given.valid_encoding? && format.single_mailbox?(mailbox) &&
                    !recipient.include?(format::ENCODED_WORD_START)

          error = Onetime::Mail::DeliveryError.new('Recipient is not a single email address')
          log_error(email.merge(to: recipient.gsub(/[[:cntrl:]]+/, ' ')), error)
          raise error
        end

        # Best-effort global "emails sent" tally, surfaced on the colonel stats
        # dashboard (issue #3653, debt §7 — the send chokepoint for emails_sent).
        #
        # This is the single point every backend's successful send converges on,
        # so the counter is incremented exactly once per delivered email. Only real
        # provider sends count: the Disabled and Logger backends do not transmit
        # (see #transmits?), so they must not inflate the metric.
        #
        # A metrics write must never disrupt mail delivery, so the increment is
        # guarded (Onetime::Customer may be absent in isolated mailer tests) and
        # any error is swallowed.
        def record_sent_metric
          return unless transmits?
          return unless defined?(Onetime::Customer)

          Onetime::Customer.emails_sent.increment
        rescue StandardError => ex
          if defined?(OT) && OT.respond_to?(:le)
            OT.le "[mail] emails_sent counter increment failed: #{ex.message}"
          end
          nil
        end

        # Why #deliver returned nil. Reads the list without counting a skip:
        # #deliver has counted this one. A failed read gives no reason.
        # @return [String, nil] a key of NotDispatched::MESSAGES
        def not_dispatched_reason(email)
          return unless defined?(Onetime::EmailSuppression)

          mailboxes = recipient_mailboxes(normalize_recipients(email[:to]))
          'suppressed' if mailboxes.any? { |address| Onetime::EmailSuppression.suppressed?(address) }
        rescue StandardError
          nil
        end

        # The #deliver return value for a backend that does not transmit. A nil
        # response stays nil: the backend did nothing with the message.
        def not_transmitted(response)
          return nil if response.nil?

          NotTransmitted.new(reason: not_transmitted_reason, response: response)
        end

        # The suppression-list check guarding every send (the deliverability
        # counterpart of record_sent_metric — same single chokepoint, so every
        # backend and every entry point above them is covered).
        #
        # FAIL-OPEN by contract: EmailSuppression.skip_send? already swallows
        # Redis errors, and this wrapper adds a second layer (plus the same
        # defined? guard record_sent_metric uses for isolated mailer tests) so
        # a suppression-check failure can NEVER block mail delivery — losing
        # one skip is a rounding error; blocking all outbound mail is an outage.
        #
        # A send fans out to every recipient in email[:to], so the guard must
        # inspect each mailbox individually: a To of "a@x.com, b@x.com" or an
        # Array of addresses would otherwise be looked up as one opaque string
        # and never match a suppressed mailbox in the set. If ANY recipient is
        # suppressed the whole send is skipped — the backends dispatch to all
        # recipients at once, so there is no way to drop just one without
        # rewriting the message; skipping matches the existing return-nil
        # semantics and keeps known-bad addresses off the wire.
        #
        # @return [Boolean] true when any recipient is suppressed (skip the send)
        def suppressed_recipient?(email)
          return false unless defined?(Onetime::EmailSuppression)

          recipient_mailboxes(email[:to]).any? do |address|
            Onetime::EmailSuppression.skip_send?(address)
          end
        rescue StandardError => ex
          if defined?(OT) && OT.respond_to?(:le)
            OT.le "[mail] suppression check failed (failing open): #{ex.message}"
          end
          false
        end

        # Record a synchronous hard bounce into the deliverability event feed.
        #
        # Deliberately narrow: only SMTP 5xx rejections (Net::SMTPFatalError —
        # e.g. 550 mailbox unavailable) are recipient-level feedback we can
        # trust at send time. Other fatal errors (auth failures, API 4xx,
        # config problems) are SENDER-side and must not show up as bounces.
        # Recording is event-only — no auto-suppression from a single
        # synchronous failure; suppression comes from ESP feedback ingestion
        # or an operator decision (see Onetime::EmailSuppression).
        #
        # Best-effort like record_sent_metric: a feed write must never mask
        # the delivery error being raised to the caller.
        def record_sync_bounce(email, error)
          return unless defined?(Onetime::EmailSuppression)
          return unless defined?(Net::SMTPFatalError) && error.is_a?(Net::SMTPFatalError)

          # A 5xx rejection is recipient-level feedback, but a fanned-out send
          # can carry several mailboxes in :to. Record the bounce against each
          # real mailbox rather than the opaque joined "a@x, b@x" string, which
          # no per-address lookup could ever match. Event-only (no
          # auto-suppression), so recording every recipient of a rejected
          # envelope is safe; the single-recipient path records exactly one.
          recipient_mailboxes(email[:to]).each do |address|
            Onetime::EmailSuppression.record_event(
              address: address,
              kind: 'bounce',
              reason: error.message.to_s,
              source: "#{provider_name.downcase}-sync",
            )
          end
        rescue StandardError => ex
          if defined?(OT) && OT.respond_to?(:le)
            OT.le "[mail] sync bounce recording failed: #{ex.message}"
          end
          nil
        end

        # Override in subclasses for provider-specific validation. Report a
        # problem with config_error!, not ArgumentError: the worker treats
        # ArgumentError as a malformed message.
        def validate_config!
          # Base implementation does nothing
        end

        # Raise Onetime::Mail::ConfigurationError for this backend.
        # @param message [String] what is wrong with the configuration
        # @raise [Onetime::Mail::ConfigurationError]
        def config_error!(message)
          raise Onetime::Mail::ConfigurationError.new(message, provider: provider_name.downcase)
        end

        def log_delivery(email, status = 'sent')
          obscured = obscure_email(email[:to])
          message  = "[mail] #{status.capitalize} via #{provider_name} to #{obscured}: #{email[:subject]}"
          if defined?(OT) && OT.respond_to?(:info)
            OT.info message
          else
            puts message
          end
        end

        # The policy also refuses values that are not one plain mailbox (a
        # list, a header injection), and it runs before normalization, so the
        # recipient is reduced to one line of text before it is logged.
        def log_blocked(email)
          refused      = normalize_email(email)
          refused[:to] = refused[:to].gsub(/[[:cntrl:]]+/, ' ')
          log_delivery(refused, 'blocked by demo mail policy')
        end

        def log_error(email, error)
          obscured = obscure_email(email[:to])
          message  = "[mail] Delivery failed via #{provider_name} to #{obscured}: #{error.message}"
          if defined?(OT) && OT.respond_to?(:le)
            OT.le message
          else
            warn message
          end
        end

        # Obscure email address for logging
        def obscure_email(email)
          return email if email.to_s.empty?

          # Try to use OT::Utils if available
          if defined?(OT::Utils) && OT::Utils.respond_to?(:obscure_email)
            OT::Utils.obscure_email(email)
          else
            # Simple fallback obscuring
            parts          = email.to_s.split('@')
            return email if parts.length != 2

            local          = parts[0]
            domain         = parts[1]
            obscured_local = local.length > 2 ? "#{local[0..1]}***" : '***'
            "#{obscured_local}@#{domain}"
          end
        end

        # Canonicalize the :to field to a single-mailbox string the backends can
        # hand to a provider. The delivery stack is single-recipient by contract:
        # Mailer#extract_email_address already collapses an Array to its first
        # entry upstream, and every backend treats :to as one mailbox — SES wraps
        # it as [email[:to]] and SendGrid as { email: email[:to] }. So an Array
        # is collapsed to its first entry (mirroring extract_email_address) rather
        # than comma-joined, which those backends would send as one invalid
        # address. A String passes through unchanged, preserving any display name
        # for the header — mailbox extraction for the guard is handled separately.
        def normalize_recipients(value)
          return value.to_s unless value.is_a?(Array)

          value.map { |entry| entry.to_s.strip }.reject(&:empty?).first.to_s
        end

        # Split a recipient value into individual mailbox addresses for the
        # suppression guard.
        #
        # Uses the mail gem's RFC 5322 parser so address lists with quoted
        # display names ("Doe, John" <john@x.com>) or angle-addr wrappers are
        # parsed correctly rather than naively split on commas. Handles the shapes
        # a mailer can hand us for :to — an Array, a "a@x.com, b@x.com" string, or
        # a bare address — and returns raw mailboxes with display names stripped.
        # Falls back to a naive comma split if the value is not parseable, so a
        # malformed header can never raise out of the delivery path.
        #
        # @return [Array<String>] individual recipient addresses
        def recipient_mailboxes(value)
          Array(value)
            .flat_map { |entry| parse_addresses(entry) }
            .map(&:strip)
            .reject(&:empty?)
        end

        # Parse one recipient value into bare mailbox addresses via Mail's
        # RFC 5322 address-list parser, falling back to a naive comma split
        # (stripping any "Display Name <addr>" wrapper) if it will not parse.
        def parse_addresses(entry)
          str = entry.to_s
          return [] if str.strip.empty?

          Mail::AddressList.new(str).addresses.map(&:address)
        rescue StandardError
          str.split(',').map { |token| token[/<([^>]+)>/, 1] || token }
        end

        # Normalize email hash to ensure required fields
        def normalize_email(email)
          {
            to: normalize_recipients(email[:to]),
            from: email[:from].to_s,
            reply_to: email[:reply_to]&.to_s,
            subject: email[:subject].to_s,
            text_body: email[:text_body].to_s,
            html_body: email[:html_body]&.to_s,
          }
        end

        # Check if we have HTML content
        def html_content?(email)
          !email[:html_body].to_s.empty?
        end
      end
    end
  end
end
