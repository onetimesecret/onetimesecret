# apps/api/domains/logic/sender_config/send_test_email.rb
#
# frozen_string_literal: true

require 'onetime/models/custom_domain/mailer_config'
require 'onetime/security/sender_test_email_rate_limiter'
require_relative 'base'
require_relative 'change_logger'

module DomainsAPI
  module Logic
    module SenderConfig
      # Send Test Email for Domain Sender Configuration
      #
      # Sends a test email using the domain's saved email config to verify
      # delivery works before the user enables the feature. The recipient
      # is always the authenticated user's own email address.
      #
      # Key design decisions:
      #   - Does NOT require enabled or verified status on the MailerConfig.
      #     The whole point is testing before committing.
      #   - Does NOT accept a user-supplied recipient. Always sends to the
      #     authenticated user to prevent abuse.
      #   - Bypasses the Mailer's `enabled? && verified?` gate by building
      #     the email hash with from/reply_to pre-populated and calling
      #     the delivery backend directly. The test uses the global backend
      #     for Mailkube and when no per-domain backend can be built.
      #   - Full authorization (domain ownership + entitlement) is enforced.
      #   - Rate limited per CUSTOMER (Onetime::Security::
      #     SenderTestEmailRateLimiter, kind `sender_test_email`, 10 sends
      #     per hour by default), charged on the last line of raise_concerns
      #     so a refused request costs nothing. Over the cap the API answers
      #     429 with retry_after and a Retry-After header, and nothing is sent.
      #
      # Response mirrors the SSO TestConnection pattern:
      #   { success: true/false, message: "...", details: { ... } }
      #
      class SendTestEmail < Base
        include ChangeLogger
        include Onetime::Security::SenderTestEmailRateLimiter

        attr_reader :mailer_config

        def process_params
          @domain_id = sanitize_identifier(params['extid'])
        end

        def raise_concerns
          raise_form_error('Authentication required', field: :user_id, error_type: :authentication_required) if cust.anonymous?
          raise_form_error('Domain ID required', field: :domain_id, error_type: :missing) if @domain_id.to_s.empty?

          authorize_sender_config!(@domain_id)

          @mailer_config = Onetime::CustomDomain::MailerConfig.find_by_domain_id(@custom_domain.identifier)
          raise_form_error('No sender configuration found for this domain', field: :domain_id, error_type: :missing) unless @mailer_config

          if @mailer_config.from_address.to_s.empty?
            raise_form_error('Sender configuration must have a from_address before sending a test email', field: :from_address, error_type: :missing)
          end

          # The provider sends for a domain that anybody has set up with it, so
          # it does not refuse a sender domain of a different organization.
          unless @mailer_config.sender_domain_proven?
            raise_form_error(
              'Publish the TXT record that proves your sender domain and validate the DNS records before sending a test email',
              field: :from_address,
              error_type: :invalid,
            )
          end

          # Last, so only a send that will actually happen is charged.
          enforce_sender_test_email_rate_limit!(cust.extid)
        end

        def process
          OT.ld "[SendTestEmail] Sending test email for domain #{@domain_id} to #{cust.email}"

          result = send_test_email
          log_test_email_event(result)
          success_data(result)
        end

        def success_data(result = {})
          {
            user_id: cust.extid,
            **result,
          }
        end

        def form_fields
          { domain_id: @domain_id }
        end

        private

        # Build and deliver the test email.
        #
        # Bypasses the Mailer's sender_config gate by constructing the
        # email hash with from/reply_to from the saved config, then
        # calling deliver_raw without a sender_config argument. The
        # backend sends whatever email hash it receives.
        #
        # @return [Hash] Result hash with :success, :message, :details
        def send_test_email
          domain_display = @custom_domain.display_domain
          from_name      = @mailer_config.from_name.to_s.strip
          from_address   = @mailer_config.from_address
          reply_to       = @mailer_config.reply_to
          recipient      = cust.email

          # Format the From header with display name if present
          from = if from_name.empty?
                   from_address
                 else
                   "#{from_name} <#{from_address}>"
                 end

          email = {
            to: recipient,
            from: from,
            reply_to: reply_to,
            subject: "Test email from #{domain_display}",
            text_body: build_text_body(domain_display, from_name, from_address, reply_to),
            html_body: build_html_body(domain_display, from_name, from_address, reply_to),
          }

          sent_at = Time.now.utc

          backend  = build_test_backend
          provider = if backend.is_a?(Onetime::Mail::Delivery::Mailkube)
                       'mailkube'
                     else
                       @mailer_config.effective_provider || 'default'
                     end
          outcome  = backend.deliver_or_raise(email)
          return log_only_result if outcome.is_a?(Onetime::Mail::Delivery::NotTransmitted)

          {
            success: true,
            message: 'Test email sent successfully',
            details: {
              sent_to: recipient,
              from_address: from_address,
              from_name: from_name.empty? ? nil : from_name,
              provider: provider,
              sent_at: sent_at.iso8601,
            },
          }
        rescue Onetime::Mail::NotDispatched => ex
          # No provider was involved: delivery is turned off, or the user's own
          # address is on the suppression list.
          OT.info "[SendTestEmail] Nothing sent for domain #{@domain_id}: #{ex.message}"

          {
            success: false,
            message: 'Failed to send test email',
            details: {
              error_code: 'not_dispatched',
              description: ex.message,
            },
          }
        rescue Onetime::Mail::DeliveryError => ex
          OT.info "[SendTestEmail] Delivery error for domain #{@domain_id}: #{ex.message}"

          # Check for domain-not-found errors (domain removed from provider)
          if domain_not_provisioned_error?(ex)
            return {
              success: false,
              message: 'Sender domain not found on provider',
              details: {
                error_code: 'domain_not_provisioned',
                description: 'This domain is no longer registered with the email provider. ' \
                             'Please re-provision the sender configuration to restore sending capability.',
              },
            }
          end

          {
            success: false,
            message: 'Failed to send test email',
            details: {
              error_code: ex.transient? ? 'transient_error' : 'delivery_failed',
              description: sanitize_error_message(ex.message),
            },
          }
        rescue StandardError => ex
          OT.le "[SendTestEmail] Unexpected error for domain #{@domain_id}: #{ex.class.name} - #{ex.message}"
          {
            success: false,
            message: 'Failed to send test email',
            details: {
              error_code: 'unexpected_error',
              description: 'An unexpected error occurred while sending the test email. Please try again.',
            },
          }
        end

        # The backend wrote the message to the log and gave it to no provider.
        # Not a success: the test says whether mail from this sender arrives,
        # and none was sent.
        #
        # @return [Hash] see #send_test_email
        def log_only_result
          OT.info "[SendTestEmail] Logged, not mailed, for domain #{@domain_id}"

          {
            success: false,
            message: 'Test email was not mailed',
            details: {
              error_code: 'log_only',
              description: 'The message was written to the server log. ' \
                           'Mail delivery is set to log only on this server.',
            },
          }
        end

        # Build a delivery backend using the domain's own API key.
        #
        # Provider tokens are project-scoped — the platform's global token
        # cannot send from a custom sender domain. We decrypt the stored
        # api_key and construct a fresh backend instance for test delivery.
        #
        # Falls back to the global backend if no api_key is stored (e.g.
        # BYOK/SMTP domains where credentials live outside MailerConfig).
        #
        # @return [Onetime::Mail::Delivery::Base]
        def build_test_backend
          # Verify that the actual Mailkube key can send from this address,
          # even when the domain has credentials from a provisioning provider.
          return Onetime::Mail::Mailer.delivery_backend if Onetime::Mail::Mailer.backend_provider == 'mailkube'

          provider = @mailer_config.effective_provider
          api_key  = @mailer_config.api_key.to_s.strip

          if api_key.empty?
            OT.info '[SendTestEmail] Using global mail credentials (domain-specific credentials not configured)'
            OT.info "[SendTestEmail] Sending from validated domain: #{@custom_domain.display_domain}"
            return Onetime::Mail::Mailer.delivery_backend
          end

          case provider
          when 'lettermint'
            Onetime::Mail::Delivery::Lettermint.new(api_token: api_key)
          when 'sendgrid'
            Onetime::Mail::Delivery::SendGrid.new(api_key: api_key)
          when 'smtp2go'
            # Test emails need real delivery accounting, not fire-and-forget
            Onetime::Mail::Delivery::Smtp2go.new('api_key' => api_key, 'fastaccept' => false)
          else
            # SES requires IAM credentials (key + secret + region) which
            # can't be reconstructed from a single api_key field — fall back
            # to the global backend which has the full SES config.
            OT.info "[SendTestEmail] Provider #{provider} requires multi-field credentials; using global backend"
            OT.info "[SendTestEmail] Sending from validated domain: #{@custom_domain.display_domain}"
            Onetime::Mail::Mailer.delivery_backend
          end
        end

        # Install-branded platform name for outbound copy — a hardcoded vendor
        # literal here would leak into a white-label install's test emails.
        def platform_name
          Onetime::CustomDomain::BrandSettingsConstants.global_defaults[:product_name] ||
            Onetime::CustomDomain::BrandSettingsConstants::NEUTRAL_PRODUCT_NAME
        end

        def build_text_body(domain, from_name, from_address, reply_to)
          lines = []
          lines << "Test Email from #{domain}"
          lines << ''
          lines << "This is a test email sent via #{platform_name} to verify your"
          lines << 'email sender configuration is working correctly.'
          lines << ''
          lines << 'Configuration details:'
          lines << "  Domain:       #{domain}"
          lines << "  From name:    #{from_name.to_s.empty? ? '(not set)' : from_name}"
          lines << "  From address: #{from_address}"
          lines << "  Reply-to:     #{reply_to.to_s.empty? ? '(not set)' : reply_to}"
          lines << ''
          lines << 'If you received this email, your sender configuration is working.'
          lines << 'You can now enable it in your domain settings.'
          lines.join("\n")
        end

        def build_html_body(domain, from_name, from_address, reply_to)
          <<~HTML
            <!DOCTYPE html>
            <html>
            <head><meta charset="utf-8"></head>
            <body style="font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, sans-serif; max-width: 600px; margin: 0 auto; padding: 20px; color: #333;">
              <h2 style="color: #1a1a1a; border-bottom: 2px solid #e5e7eb; padding-bottom: 12px;">
                Test Email from #{escape_html(domain)}
              </h2>
              <p>
                This is a test email sent via #{escape_html(platform_name)} to verify your
                email sender configuration is working correctly.
              </p>
              <table style="border-collapse: collapse; margin: 20px 0; width: 100%;">
                <tr>
                  <td style="padding: 8px 12px; font-weight: 600; color: #6b7280; white-space: nowrap;">Domain</td>
                  <td style="padding: 8px 12px;">#{escape_html(domain)}</td>
                </tr>
                <tr style="background: #f9fafb;">
                  <td style="padding: 8px 12px; font-weight: 600; color: #6b7280; white-space: nowrap;">From name</td>
                  <td style="padding: 8px 12px;">#{from_name.to_s.empty? ? '<em style="color:#9ca3af;">(not set)</em>' : escape_html(from_name)}</td>
                </tr>
                <tr>
                  <td style="padding: 8px 12px; font-weight: 600; color: #6b7280; white-space: nowrap;">From address</td>
                  <td style="padding: 8px 12px;">#{escape_html(from_address)}</td>
                </tr>
                <tr style="background: #f9fafb;">
                  <td style="padding: 8px 12px; font-weight: 600; color: #6b7280; white-space: nowrap;">Reply-to</td>
                  <td style="padding: 8px 12px;">#{reply_to.to_s.empty? ? '<em style="color:#9ca3af;">(not set)</em>' : escape_html(reply_to)}</td>
                </tr>
              </table>
              <p style="background: #f0fdf4; border: 1px solid #bbf7d0; border-radius: 6px; padding: 12px 16px; color: #166534;">
                If you received this email, your sender configuration is working.
                You can now enable it in your domain settings.
              </p>
            </body>
            </html>
          HTML
        end

        # Minimal HTML escaping for dynamic values in the email body.
        def escape_html(text)
          text.to_s
            .gsub('&', '&amp;')
            .gsub('<', '&lt;')
            .gsub('>', '&gt;')
            .gsub('"', '&quot;')
        end

        # Detect errors indicating the sender domain is not registered with the provider.
        #
        # This happens when a domain was manually removed from the provider dashboard
        # or never provisioned. The provider rejects the send because it doesn't
        # recognize the sender domain.
        #
        # @param ex [Onetime::Mail::DeliveryError] The delivery error
        # @return [Boolean] true if this is a domain-not-provisioned error
        def domain_not_provisioned_error?(ex)
          original = ex.original_error
          return false unless original

          # Lettermint: 422 with "domain" or "sender" in the error message
          if defined?(::Lettermint::HttpRequestError) && original.is_a?(::Lettermint::HttpRequestError)
            return true if original.status_code == 422

            msg = original.message.to_s.downcase
            return true if msg.include?('domain') && (msg.include?('not found') || msg.include?('not registered'))
            return true if msg.include?('sender') && msg.include?('not')
          end

          # SendGrid: 403 with "not verified" in message
          if original.respond_to?(:status_code) && original.status_code == 403
            msg = original.message.to_s.downcase
            return true if msg.include?('not verified') || msg.include?('sender')
          end

          # SMTP2GO: unverified senders surface as a per-recipient failure
          # envelope (HTTP 200, error_code E_DeliveryFailures) rather than a
          # 4xx. Recipient addresses in the message are redacted upstream
          # (Delivery::Smtp2go), so match on the stable error_code plus the
          # "unable to verify sender" reason wording — narrow enough not to
          # swallow unrelated per-recipient delivery failures.
          if defined?(Onetime::Mail::Smtp2goClient::APIError) &&
             original.is_a?(Onetime::Mail::Smtp2goClient::APIError) &&
             original.error_code == 'E_DeliveryFailures'
            msg = original.message.to_s.downcase
            return true if msg.include?('unable to verify sender')
          end

          false
        end

        # Remove potentially sensitive information from error messages.
        def sanitize_error_message(message)
          message.to_s
            .gsub(/\b\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}\b/, '[IP]')
            .gsub(/:[0-9]+/, ':[PORT]')
            .slice(0, 200)
        end

        def log_test_email_event(result)
          log_sender_config_event(
            event: :domain_sender_test_email_sent,
            domain: @custom_domain,
            org: @organization,
            actor: cust,
            provider: @mailer_config.effective_provider,
            details: {
              success: result[:success],
              recipient: cust.email,
              from_address: @mailer_config.from_address,
              error_code: result.dig(:details, :error_code),
            }.compact,
          )

          # Persist to the audit trail for admin visibility. The recipient is
          # always the actor, whom the extid already identifies, so the
          # address is stored obscured.
          record_test_email_audit(
            actor: cust,
            verb: 'domain_sender.test_email_sent',
            target: @custom_domain.identifier,
            result: result[:success] ? :success : :failure,
            detail: {
              recipient: OT::Utils.obscure_email(cust.email),
              from_address: @mailer_config.from_address,
              provider: @mailer_config.effective_provider,
              error_code: result.dig(:details, :error_code),
            }.compact,
          )
        end

        # A domain owner's test send is a self-service action and goes to the
        # SECURITY trail: owners can send at will, and ColonelAuditEvent's
        # write-frequency invariant keeps the operator trail's count-capped,
        # no-TTL budget for operator activity. A colonel passes the
        # entitlement check on any domain (require_entitlement_in!), and that
        # send is operator activity, so it stays on the operator trail.
        def record_test_email_audit(**event)
          if has_system_role?('colonel')
            Onetime::ColonelAuditEvent.record(**event)
          else
            Onetime::ColonelAuditEvent.record_security(**event)
          end
        end
      end
    end
  end
end
