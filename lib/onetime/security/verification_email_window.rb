# lib/onetime/security/verification_email_window.rb
#
# frozen_string_literal: true

require 'openssl'

module Onetime
  module Security
    # VerificationEmailWindow - at most one account verification email per
    # address per window, across every path that sends one.
    #
    # Spam complaints on the verification email (Lettermint case, Dec 2026)
    # come from people who never signed up: someone else typed their
    # address. The existing throttles are per account and five minutes long
    # (Rodauth's verify_account_skip_resend_email_within in full mode,
    # VerificationResendCooldown in simple mode), so one address can still
    # receive a verification email every five minutes, and a new account for
    # the same address starts with no throttle at all.
    #
    # This gate sits at the two places a verification email is sent:
    #
    #   - full mode: the send_verify_account_email override
    #     (apps/web/auth/config/features/account_management.rb), which covers
    #     create-account, POST /auth/verify-account-resend and the uniform
    #     POST /api/account/resend-verification-email
    #   - simple mode: Logic::Base#send_verification_email, which covers
    #     signup, duplicate signup, unverified sign-in, password reset for a
    #     pending account and POST /api/account/resend-verification-email
    #
    # It is a Familia::Lock that is never released: the first send in a
    # window acquires it, and Redis expiry ends the window. While the lock
    # is held every other send for the address is skipped silently. Callers
    # answer exactly as they would after a send, so a skipped send is not an
    # account-existence oracle.
    #
    # The key holds an HMAC of the normalized address under the site secret
    # with its own domain label (the same construction as
    # Secret.delivery_digest_for), never the address itself. A SECRET
    # rotation only starts every window afresh:
    #
    #   verification_email:window:{hmac}
    #
    # Redis errors propagate (fail closed), like the other gates in
    # lib/onetime/security/: an outage never becomes an unthrottled send.
    #
    # The window is taken before the provider is called, so a send that the
    # provider then fails still uses up the window. The affected person can
    # ask again once it ends.
    #
    # The length comes from site.authentication.unverified_signups
    # .verification_email_window (AUTH_VERIFICATION_EMAIL_WINDOW), one hour
    # by default. Raise it during active abuse; a value that is not a
    # positive integer falls back to the default, so a typo never turns the
    # gate off.
    module VerificationEmailWindow
      # Default: one verification email per address per hour.
      WINDOW = 3600

      CONFIG_PATH = %w[site authentication unverified_signups verification_email_window].freeze

      KEY_PREFIX    = 'verification_email:window'
      DIGEST_DOMAIN = 'verification_email.address.v1'

      module_function

      # Claim the address's window. True exactly once per window; false
      # means a verification email already went to this address within the
      # window (or the address is blank) and the caller must not send.
      #
      # @param address [String, nil] recipient address as entered or stored
      # @param window [Integer] seconds; defaults to the configured window
      # @return [Boolean]
      def claim?(address, window: configured_window)
        key = key_for(address)
        return false if key.nil?

        token = Familia::Lock.new(key).acquire(ttl: window)
        unless token
          OT.info "[verification-email-window] Skipping verification email to #{OT::Utils.obscure_email(address)} " \
                  "(one per address per #{window}s)"
        end
        !!token
      end

      # The configured window in seconds, or WINDOW when the setting is
      # absent or not a positive integer.
      #
      # @return [Integer]
      def configured_window
        value = Integer(OT.conf&.get(CONFIG_PATH, nil), exception: false)
        value&.positive? ? value : WINDOW
      end

      # End the address's window now. Called by tests that send twice on
      # purpose. No operator command calls it: for a person who lost the
      # email and cannot wait out the window, an operator can verify the
      # account with `bin/ots customers verify`.
      #
      # @param address [String, nil]
      # @return [Boolean] true when a window was open
      def reset!(address)
        key = key_for(address)
        return false if key.nil?

        lock = Familia::Lock.new(key)
        lock.dbclient.del(lock.dbkey).to_i.positive?
      end

      # @param address [String, nil]
      # @return [String, nil] the Redis key, nil for a blank address
      def key_for(address)
        digest = digest_for(address)
        digest && "#{KEY_PREFIX}:#{digest}"
      end

      # @param address [String, nil]
      # @return [String, nil] hex HMAC-SHA256 of the normalized address
      def digest_for(address)
        normalized = OT::Utils.normalize_email(address)
        return nil if normalized.empty?

        OpenSSL::HMAC.hexdigest(
          OpenSSL::Digest.new('sha256'),
          Onetime::Runtime.security.global_secret.to_s,
          "#{DIGEST_DOMAIN}:#{normalized}",
        )
      end
    end
  end
end
