# apps/api/account/logic/account/request_email_change.rb
#
# frozen_string_literal: true

# ## Security Analysis: Email Change Notification Timing
#
# The request-time notification is the more important of the two because
# it provides the only window for user intervention before account
# takeover is complete.
#
# When an attacker has obtained the user's password (credential stuffing,
# phishing, database breach) or hijacked an active session, the only
# remaining defense is the legitimate user's awareness. Notifying at
# request time gives the user up to 24 hours (the token TTL) to take
# action before the change is finalized. If notification is deferred to
# confirmation time, the user learns about the change only after:
#
# - Their email has been swapped
# - All sessions have been invalidated
# - They can no longer log in with their old email
#
# At that point, the user's only recourse is to contact support. The
# attacker has already completed the takeover.
#
# Password re-authentication is necessary but not sufficient. The flow
# correctly requires the current password, which means a pure session
# hijack without the password cannot initiate the change. However,
# password compromise is the more dangerous scenario, and it is exactly
# the scenario where early notification matters most. The legitimate user
# seeing "someone requested an email change on your account" can
# immediately change their password and revoke the pending change.
#
# The correct approach is to notify the old email at both stages:
# 1. At request time: alert about pending change with intervention guidance
# 2. At confirmation time: definitive notice that the change went through
#
# This matches Google, GitHub, and AWS patterns and satisfies NIST
# 800-63B (Section 6.1.2.1) guidance on pre-change notification for
# authenticator binding changes. OWASP Authentication Cheat Sheet
# recommends notifying when security-sensitive operations occur at
# the existing (old) email address.
#
# From a compliance perspective (SOC 2 CC6.1, CC7.2; NIST 800-53
# AC-2(4), AU-12), credential changes should generate audit events at
# both the initiation and completion of the change.

require_relative '../base'
require_relative '../../../../../lib/onetime/jobs/publisher'
require 'onetime/logic/sso_only_gating'

module AccountAPI::Logic
  module Account
    using Familia::Refinements::TimeLiterals

    class RequestEmailChange < UpdateAccountField
      include Onetime::LoggerMethods
      include Onetime::Logic::SsoOnlyGating

      # Per-customer rate limit: at most MAX_REQUESTS email change requests
      # within a 24-hour rolling window. Prevents billing API exhaustion via
      # automated abuse of this authenticated endpoint.
      MAX_REQUESTS = 5

      attr_reader :new_email

      def raise_concerns
        require_non_sso_only!
        require_account_wide_session!
        super
      end

      def process_params
        @password  = self.class.normalize_password(params['password'])
        # The form that the account stores, so the link is mailed to it.
        @new_email = OT::Utils.canonical_email(sanitize_email(params['new_email']))
      end

      def success_data
        { sent: true, delivery_status: 'queued' }
      end

      private

      def field_name
        :email
      end

      def field_specific_concerns
        raise_form_error 'Password is required', field: 'password', error_type: 'required' if @password.empty?
        raise_form_error 'New email is required', field: 'new_email', error_type: 'required' if @new_email.empty?

        # Rate-limit check (before password verification to avoid timing oracle)
        if request_count >= MAX_REQUESTS
          raise_form_error(
            "Maximum email change attempts (#{MAX_REQUESTS}) reached. Try again in 24 hours.",
            error_type: :rate_limited,
          )
        end

        incorrect_password! unless password_verified?

        raise_form_error 'Please enter a valid email address', field: 'new_email', error_type: 'invalid' unless acceptable_new_email?
        raise_form_error 'New email must be different from current email', field: 'new_email', error_type: 'same_as_current' if @new_email == cust.email

        # Generic message to avoid revealing whether an email is in use
        raise_form_error 'This email cannot be used', field: 'new_email', error_type: 'unavailable' if Onetime::Customer.email_exists?(@new_email)
      end

      def valid_update?
        password_verified? && acceptable_new_email? && @new_email != cust.email
      end

      # Case folding turns a few addresses into a different one (ß -> ss). The
      # account would get the folded address, and the link would prove the
      # mailbox of the other one.
      def acceptable_new_email?
        OT::Utils.normalized_email?(@new_email) && valid_email?(@new_email)
      end

      def perform_update
        Onetime::SecretVerifier.ensure_writes_allowed!

        secret = cust.with_email_change_lock do
          incorrect_password! unless @generation && cust.email_change_generation.value == @generation

          store_pending_change
        end

        send_notifications(secret)
      end

      def store_pending_change
        # Supersede any earlier pending confirmation. Only the secret recorded
        # on pending_email_change is recognised as the email-change link; a
        # second request would otherwise leave the first secret live but
        # unrecorded, and revealing THAT one would read as proof of the
        # current mailbox (Customer#mailbox_proof_secret?, #4735). One pending
        # email-change secret per customer, always the recorded one.
        previous_identifier = cust.pending_email_change.value.to_s
        unless previous_identifier.empty?
          superseded = Onetime::Secret.find_by_identifier(previous_identifier)
          superseded.destroy! if superseded&.exists?
        end

        # Create a verification secret with 24h TTL following ResetPasswordRequest pattern
        secret                    = Onetime::Secret.create!(owner_id: cust.objid)
        secret.default_expiration = 24.hours
        secret.verification       = 'true'
        secret.kind               = 'email_change' # never mailbox proof for the CURRENT address (#4735)
        secret.custid             = cust.objid
        secret.ciphertext         = @new_email
        secret.save

        unless cust.publish_email_change(@generation, secret.identifier)
          secret.destroy!
          incorrect_password!
        end

        # Count the request only once durable state exists: the pending-change
        # secret and its pointer on the customer. Failed validations never reach
        # this method, and a Redis write error during secret creation/save
        # raises above — so flaky saves can't burn the MAX_REQUESTS quota with
        # no pending change ever created (PR #3915 review). Increment BEFORE the
        # email enqueues below: those are best-effort (each is rescued), and a
        # failure after the pending change is recorded must not skip the count.
        increment_request_count
        secret
      end

      def send_notifications(secret)
        OT.info "[request-email-change] Email change requested cid/#{cust.objid} new_email/#{OT::Utils.obscure_email(@new_email)}"

        # Blank ("") locales are truthy and slip past a bare `||`; treat as missing.
        email_locale = locale
        email_locale = cust.locale if email_locale.to_s.strip.empty?
        email_locale = OT.default_locale if email_locale.to_s.strip.empty?

        # Send confirmation email to the NEW address
        begin
          Onetime::Jobs::Publisher.enqueue_email(
            :email_change_confirmation,
            {
              new_email: @new_email,
              confirmation_token: secret.identifier,
              customer_objid: cust.objid,
              locale: email_locale,
            },
            fallback: :sync,
          )
        rescue StandardError => ex
          auth_logger.error '[request-email-change] Failed to send confirmation email', exception: ex
        end

        # Send notification email to the OLD address (request-time, present tense)
        begin
          Onetime::Jobs::Publisher.enqueue_email(
            :email_change_requested,
            {
              old_email: cust.email,
              new_email: @new_email,
              locale: email_locale,
            },
            fallback: :async_thread,
          )
        rescue StandardError => ex
          auth_logger.error '[request-email-change] Failed to send notification email', exception: ex
        end
      end

      def incorrect_password!
        raise_form_error 'Current password is incorrect', field: 'password', error_type: 'incorrect'
      end

      # Memoized wrapper around verify_password so field_specific_concerns and
      # valid_update? share a single verification per request. In full auth
      # mode each verify_password call is a Rodauth internal_request round-trip
      # to the auth database; both call sites need the answer (PR #3915
      # review). A cancellation invalidates the generation, so a cached
      # success alone cannot authorize the write.
      def password_verified?
        return @password_verified unless @password_verified.nil?

        @generation        = cust.begin_email_change
        @password_verified = verify_password(@password)
      end

      # Verify password using the appropriate mechanism based on auth mode.
      def verify_password(password)
        return false if password.to_s.empty?

        if Onetime.auth_config.full_enabled?
          verify_password_full_mode(password)
        else
          # The session may have loaded cust before the generation changed.
          Onetime::Customer.load(cust.objid)&.passphrase?(password)
        end
      end

      # Verify password against Rodauth's auth database (full mode).
      # Uses Rodauth's internal_request feature which handles argon2 secret,
      # password hash lookup, and verification internally.
      def verify_password_full_mode(password)
        Auth::Config.valid_login_and_password?(login: cust.email, password: password)
      rescue Rodauth::InternalRequestError => ex
        auth_logger.error '[request-email-change] Rodauth verification failed', exception: ex
        false
      rescue StandardError => ex
        auth_logger.error '[request-email-change] Password verification error', exception: ex
        false
      end

      # Redis key for per-customer email change request rate limiting.
      # TTL of 24 hours aligns with the verification secret TTL so that
      # the window resets naturally when secrets expire.
      def request_count_key
        "email_change_request:#{cust.objid}"
      end

      def request_count
        Familia.dbclient.get(request_count_key).to_i
      end

      def increment_request_count
        key = request_count_key
        # Use MULTI/EXEC to atomically increment and set TTL, preventing a
        # permanent-block if the process crashes between incr and expire.
        Familia.dbclient.multi do |transaction|
          transaction.incr(key)
          transaction.expire(key, 24 * 60 * 60)
        end
      end

      # Mask email: "user@example.com" → "u***@example.com"
      def mask_email(email)
        OT::Utils.obscure_email(email)
      end
    end
  end
end
