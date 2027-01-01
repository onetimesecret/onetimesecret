# apps/api/incoming/logic/create_incoming_secret.rb
#
# frozen_string_literal: true

require 'onetime/incoming/recipient_email'
require 'onetime/jobs/publisher'
require 'onetime/logic/passphrase_validation'
require 'onetime/security/no_client_ip'
require 'onetime/security/incoming_rate_limiter'

require_relative 'base'

module Incoming
  module Logic
    # Creates a secret from an incoming request and notifies the recipient.
    #
    # Domain-aware: uses RecipientResolver to look up recipients from
    # either global config (canonical) or per-domain config (custom).
    #
    # @example Request
    #   POST /api/incoming/secret
    #   {
    #     secret: {
    #       memo: "Password reset request",
    #       secret: "the-sensitive-content",
    #       recipient: "abc123..."  # Hash of recipient email
    #     }
    #   }
    #
    # The memo is optional text. On the main site it is reduced to plain
    # text and shortened to the limit. On a custom domain a missing, null
    # or blank memo is no memo, and the request is answered with a 422 on
    # the `memo` field when the memo is not text (a number, boolean, list
    # or object: `memo_invalid`), is longer than the limit after it is
    # reduced to plain text (`memo_too_long`), or is blank while the domain
    # requires one (`memo_required`).
    #
    # @example Response
    #   {
    #     success: true,
    #     record: { receipt: {...}, secret: {...} },
    #     details: { memo: "...", recipient: "abc123..." }
    #   }
    #
    # @api Create a secret destined for a pre-configured recipient and
    #   send them an email notification. The recipient is identified by
    #   a hash rather than a raw email address. Returns the receipt and
    #   secret metadata on success. On a custom domain the memo must be
    #   text or null; other values, memos over the limit and a blank memo
    #   on a domain that requires one are rejected with a 422.
    class CreateIncomingSecret < Incoming::Logic::Base
      include Onetime::LoggerMethods
      include Onetime::Logic::PassphraseValidation
      include Onetime::Security::IncomingRateLimiter

      SCHEMAS = { response: 'incomingSecret' }.freeze

      # Longest part of a submitted recipient hash that is written to the log.
      # A configured recipient's hash is a 64-character SHA-256 hex digest.
      LOGGED_HASH_LENGTH = 64

      attr_reader :memo, :secret_value, :recipient_email, :recipient_hash, :ttl, :passphrase, :receipt, :secret, :greenlighted

      def process_params
        # All parameters are passed in the :secret hash like other V3 endpoints
        @payload = params['secret'] || {}
        # A non-Hash payload (String, or an Array from `secret[]=x`) would
        # raise TypeError out of the reads below and surface as a 500.
        raise_form_error 'Incorrect payload format' unless @payload.is_a?(Hash)

        # The main site keeps its existing optional, truncated memo. Custom
        # domains validate the original value against the resolved policy.
        @memo = sanitize_plain_text(@payload['memo'].to_s, max_length: 500) unless custom_domain?

        # Extract secret value
        @secret_value = @payload['secret'].to_s

        # Extract recipient hash instead of email
        @recipient_hash = sanitize_identifier(@payload['recipient'].to_s.strip)

        # An operator-configured passphrase takes precedence over sender input.
        @passphrase = OT.conf.get('features.incoming.default_passphrase', nil)

        # NOTE: Resolver calls (config_data, lookup) are deferred to
        # raise_concerns/process to avoid Redis I/O before entitlement check
      end

      def raise_concerns
        # On custom domains, require the domain-owning org's entitlement.
        # Uses the resolver to check the org that owns the domain, not
        # the session org (which is nil for anonymous visitors).
        resolver.require_domain_entitlement!('incoming_secrets')

        # Check if feature is enabled (domain-aware)
        unless resolver.enabled?
          raise_form_error 'Incoming secrets feature is not enabled'
        end

        # Domain-specific requirements are checked after resolving the recipient.
        raise_form_error 'Secret content is required' if secret_value.empty?
        validate_secret_size(secret_value)
        raise_form_error 'Recipient is required' if @recipient_hash.to_s.empty?

        # AZ9: throttle anonymous submissions BEFORE the recipient lookup, secret
        # creation, or email enqueue. Raises Onetime::LimitExceeded (mapped by
        # the controller like the login path) when a tier is over its window cap.
        # A submission that gets this far counts against the client IP, also when
        # it names no configured recipient.
        enforce_incoming_rate_limit!(incoming_client_ip)

        resolve_recipient

        # The per-recipient tier builds its key from the submitted hash, so it
        # runs only for a hash that matched a configured recipient. Any other
        # value would let the client choose the name and size of the key.
        enforce_incoming_rate_limit!(nil, @recipient_hash)

        resolve_config

        # A stale lookup can still contain an address that delivery refuses.
        # Check it locally before creating the secret.
        unless Onetime::Incoming.valid_recipient_email?(recipient_email)
          secret_logger.error '[IncomingSecret] Lookup returned invalid email for hash', recipient_hash: @recipient_hash
          raise_form_error 'Invalid recipient configuration'
        end
      end

      def process
        # Create and encrypt secret. spawn_pair returns only a pair whose
        # commit EXEC confirmed and raises Onetime::SecretCreationFailed
        # otherwise, so no stats or notification follow an uncommitted pair.
        create_and_encrypt_secret
        @greenlighted = true

        # Update stats
        update_customer_stats

        # Send notification email
        send_recipient_notification

        success_data
      end

      def success_data
        {
          success: greenlighted,
          record: {
            receipt: receipt.safe_dump,
            secret: secret.safe_dump,
          },
          details: {
            memo: memo,
            recipient: recipient_hash, # Return hash, not email
          },
        }
      end

      def form_fields
        {
          memo: memo,
          secret: secret_value,
          recipient: recipient_hash, # Return hash, not email
        }
      end

      private

      # Edge-masked client IP from the same StrategyResult metadata the login
      # limiter reads (authenticate_session.rb#login_rate_limit_ip). A request
      # with no client IP (otto 2.13) keys the shared no-client-ip bucket rather
      # than falling back to the per-recipient tier alone
      # (Onetime::Security::NoClientIp).
      def incoming_client_ip
        Onetime::Security::NoClientIp.subject_for(strategy_result&.metadata&.[](:ip))
      end

      # Returns the display_name for a recipient hash by scanning the
      # resolver's public_recipients list. Both canonical and per-domain
      # configs produce entries shaped {'digest' => ..., 'display_name' => ...}.
      # Returns an empty string when no match is found so the receipt field
      # is consistently a string (avoids nil vs '' noise downstream).
      def lookup_recipient_display_name(hash)
        return '' if hash.to_s.empty?

        match = resolver.public_recipients.find { |r| r['digest'] == hash }
        match ? match['display_name'].to_s : ''
      end

      # Look up the email address for the submitted hash, via the domain-aware
      # resolver. Refuses a hash that matches no configured recipient.
      def resolve_recipient
        @recipient_email = resolver.lookup(@recipient_hash)

        # Anonymous input until the lookup matches, so the log gets a prefix.
        logged_hash = @recipient_hash[0, LOGGED_HASH_LENGTH]
        Onetime.secret_logger.debug "[IncomingSecret] Recipient hash: #{logged_hash} -> #{@recipient_email ? OT::Utils.obscure_email(@recipient_email) : 'not found'}"
        return unless @recipient_email.nil?

        secret_logger.warn '[IncomingSecret] Invalid recipient hash attempted', recipient_hash: logged_hash
        raise_form_error 'Invalid recipient', field: :recipient, error_key: 'api.incoming.errors.invalid_recipient'
      end

      # Resolve the memo and passphrase requirements independently.
      def resolve_config
        domain_config = resolver.config_data

        @ttl = domain_config.fetch(:default_ttl)
        # The form echoes the lifetime it displayed. Only the resolved policy
        # sets the lifetime, including for clients that omit the comparison.
        if custom_domain? && @payload.key?('expected_ttl') && @payload['expected_ttl'] != @ttl
          raise_form_error 'The expiry changed. Review the new expiry and submit again to confirm.',
            field: :expected_ttl,
            error_key: 'api.incoming.errors.lifetime_changed'
        end

        resolve_memo(domain_config)
        return unless domain_config[:passphrase_input_required]

        @passphrase = @payload['passphrase']
        unless passphrase.is_a?(String) && passphrase.match?(/[^[:space:]]/)
          raise_form_error 'A passphrase is required', field: :passphrase, error_key: 'api.secrets.errors.passphrase_required'
        end
        validate_provided_passphrase
      end

      def resolve_memo(domain_config)
        max = domain_config[:memo_max_length] || 50
        unless custom_domain?
          @memo = memo.slice(0, max) if memo.length > max
          return
        end

        # An explicit null is no memo, the same as leaving the key out. Any
        # other non-text value is refused, not coerced.
        value = @payload['memo']
        value = '' if value.nil?
        unless value.is_a?(String)
          raise_form_error 'Enter the memo as text', field: :memo, error_key: 'api.incoming.errors.memo_invalid'
        end

        @memo = Onetime::CustomDomain::IncomingConfig.normalize_memo_text(value)
        if domain_config[:memo_required] && memo.empty?
          raise_form_error 'A memo is required', field: :memo, error_key: 'api.incoming.errors.memo_required'
        end
        if memo.length > max
          raise_form_error "The memo must be #{max} characters or fewer",
            field: :memo,
            error_key: 'api.incoming.errors.memo_too_long',
            args: { max: max }
        end

        @memo_label = domain_config[:memo_label]
      end

      def create_and_encrypt_secret
        # Use Receipt.spawn_pair to create linked secret and receipt.
        #
        # Bind the pair to the custom domain (share_domain) so the secret
        # link, receipt serialization, and notification email all render the
        # domain the secret was submitted on rather than the canonical host.
        # Incoming routes are anonymous, so the Host-header domain is
        # authoritative — mirrors V2 BaseSecretAction#determine_share_domain.
        @receipt, @secret = Onetime::Receipt.spawn_pair(
          cust&.objid || 'anon',
          ttl,
          secret_value,
          passphrase: passphrase,
          domain: share_domain,
          # Select provenance here, not from client fields, before the first
          # receipt save or any post-save work can expose a standard projection.
          source: 'incoming',
          memo: memo,
          # Keep the resolved raw email at rest; safe_dump obscures it.
          recipients: recipient_email,
          recipient_name: lookup_recipient_display_name(@recipient_hash),
          domain_id: share_domain ? resolved_domain_id : nil,
        ) do |pending_receipt|
          # Required registration, queued inside the commit: the owner's
          # receipt list. Incoming routes are anonymous, so this is normally
          # skipped.
          cust.add_receipt pending_receipt unless anonymous_user?
        end
      end

      # The custom domain a secret submitted via /incoming should be bound to,
      # or nil on the canonical domain. Incoming routes are always anonymous,
      # so the Host-header custom domain (display_domain) is authoritative;
      # this mirrors the anonymous branch of V2
      # BaseSecretAction#determine_share_domain. The custom domain has already
      # been validated in raise_concerns (require_domain_entitlement! and
      # enabled? both require a resolvable, configured domain record).
      #
      # @return [String, nil] Custom domain FQDN, or nil for canonical
      def share_domain
        return @share_domain if defined?(@share_domain)

        # Use custom_domain? (domain_strategy.to_s == 'custom') rather than a
        # strict `== :custom`: domain_strategy comes from StrategyResult metadata
        # and may be the String 'custom' or the Symbol :custom depending on the
        # code path (RecipientResolver normalizes it internally, but this class
        # reads the raw value). A strict symbol compare would miss the String
        # case and leave share_domain nil, silently reintroducing the
        # canonical-host regression. Also guard against a blank display_domain,
        # since an empty string is truthy in Ruby.
        @share_domain = (display_domain if custom_domain? && !display_domain.to_s.empty?)
      end

      # The domain_id (CustomDomain objid) that share_domain resolves to, or nil
      # on the canonical domain. Memoized because resolve_domain_id performs a
      # datastore read and both receipt persistence and the notification's
      # sender-config selection need the value. nil-safe: resolve_domain_id
      # returns nil for a nil/blank fqdn.
      def resolved_domain_id
        return @resolved_domain_id if defined?(@resolved_domain_id)

        @resolved_domain_id = custom_domain_id || Onetime::CustomDomain.resolve_domain_id(share_domain)
      end

      # Optional follow-ups run after the commit. Each failure is logged by
      # creation_followup and never fails a creation that already committed.
      def update_customer_stats
        # Update customer stats if not anonymous
        unless anonymous_user?
          Onetime::Receipt.creation_followup(:customer_stats, receipt) do
            cust.increment_field :secrets_created
          end
        end

        # Update global stats
        Onetime::Receipt.creation_followup(:global_stats, receipt) do
          Onetime::Customer.secrets_created.increment
        end
      end

      def send_recipient_notification
        return if recipient_email.nil? || recipient_email.empty?

        # Reuse the domain_id resolved during secret creation for sender-config
        # selection (nil on the canonical domain).
        domain_id = resolved_domain_id

        # Blank ("") locales are truthy and slip past a bare `||`; treat as missing.
        email_locale = locale
        email_locale = OT.default_locale if email_locale.to_s.strip.empty?

        Onetime::Jobs::Publisher.enqueue_email(
          :incoming_secret,
          {
            secret_key: secret.identifier,
            share_domain: secret.share_domain,
            recipient: recipient_email,
            memo: memo,
            **(@memo_label ? { memo_label: @memo_label } : {}),
            has_passphrase: !passphrase.to_s.empty?,
            locale: email_locale,
          },
          domain_id: domain_id,
        )

        Onetime.secret_logger.info "[IncomingSecret] Notification enqueued for #{OT::Utils.obscure_email(recipient_email)} (receipt: #{receipt.shortid})"
      rescue StandardError => ex
        secret_logger.error '[IncomingSecret] Failed to enqueue notification', exception: ex
        # Don't raise - email failure shouldn't prevent secret creation
      end
    end
  end
end
