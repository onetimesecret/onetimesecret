# apps/api/account/logic/account/create_account.rb
#
# frozen_string_literal: true

require 'onetime/logic/signup_config_resolution'
require 'onetime/security/create_account_rate_limiter'
require 'onetime/security/verification_resend_cooldown'

module AccountAPI::Logic
  module Account
    # Create Account
    #
    # @api Creates a new user account with the provided email and password.
    #   Returns a success response regardless of whether the account already
    #   exists to prevent email enumeration. Sends a verification email to
    #   new and unverified accounts.
    class CreateAccount < AccountAPI::Logic::Base
      include Onetime::Logic::SignupConfigResolution
      include Onetime::Security::CreateAccountRateLimiter
      include Onetime::Security::VerificationResendCooldown

      SCHEMAS = { response: 'createAccount' }.freeze

      using Familia::Refinements::TimeLiterals

      attr_reader :cust, :autoverify, :customer_role, :email, :password, :skill
      attr_accessor :token

      def process_params
        OT.ld "[CreateAccount#process_params] param keys: #{params.keys.sort}"

        # NOTE: The parameter names should match what rodauth uses.
        @email    = sanitize_email(params['login'])
        @password = self.class.normalize_password(params['password'])

        @autoverify = resolve_autoverify

        # This is a hidden field, so it should be empty. If it has a value, it's
        # a simple bot trying to submit the form or similar chicanery. We just
        # quietly redirect to the home page to mimic a successful response.
        @skill = sanitize_plain_text(params['skill'], max_length: 60)
      end

      def raise_concerns
        raise OT::FormError, "You're already signed up" if @strategy_result.authenticated?

        # Throughput cap (audit 2026-07-30 finding #4). Placed AFTER the
        # already-authenticated guard above — a signed-in caller here is a UI
        # mistake, not the abuse this bounds, and charging them would let one
        # user's stray posts drain a shared masked-IP bucket — but ahead of every
        # check below, so a throttled caller reaches neither the format/domain
        # validation nor the Customer.find_by_email lookup and Customer.create!
        # in #process. Malformed and disallowed-domain submissions DO cost
        # budget: they are free to generate and equally good for flooding.
        #
        # Single tier, keyed on the client IP alone — never on the submitted
        # address. Every request in the abuse pattern carries a FRESH address, so
        # a per-email tier would mint one bucket per request and cap nothing; and
        # keying on anything account-derived would punch a hole through this
        # class's byte-identical-response contract. See the module for both.
        enforce_create_account_rate_limit!(create_account_client_ip)

        # Security: Email enumeration prevention - don't check if email_exists? in the
        # validation layer. Do it in the  process() method where we can handle both new
        # account creation and existing account scenarios uniformly, returning the same
        # success response in both cases. This prevents attackers from discovering which
        # emails are registered in the system by observing different validation error messages.
        unless valid_email?(email)
          raise_form_error 'Is that a valid email address?',
            error_key: 'api.account.errors.invalid_email',
            field: 'login',
            error_type: 'invalid'
        end
        # Security: reuse `api.account.errors.invalid_email` — identical user-visible
        # text prevents enumeration of which domains are on the signup allowlist.
        # Do not split into a domain-specific key without re-reviewing this threat.
        unless allowed_signup_domain?(email)
          raise_form_error 'Is that a valid email address?',
            error_key: 'api.account.errors.invalid_email',
            field: 'login',
            error_type: 'invalid'
        end
        return if password.size >= 6

        raise_form_error 'Password is too short',
          error_key: 'api.account.errors.password_too_short',
          field: 'password',
          error_type: 'too_short'
      end

      def process
        # Always return the same success message regardless of account existence
        existing_customer = Onetime::Customer.find_by_email(email)

        if existing_customer
          # Account already exists - handle silently without revealing this fact
          @cust = existing_customer

          # Match the new account's hashing work while leaving credentials intact.
          @cust.hash_passphrase(password)

          # If the account carries no mailbox proof, resend the verification
          # email; if it does, do nothing but still return success. An
          # IdP-asserted or payment stamp is not mailbox proof (#4735), so
          # such a record gets the chance to acquire it here — the link goes
          # to the account's own address, never to the requester. Under
          # autoverify the deployment sends no verification mail at all, so a
          # duplicate signup stays silent there exactly as before.
          if @cust.mailbox_verified? || @autoverify
            OT.info "[account-exists-verified] Silent success for #{@cust.obscure_email}"
          elsif claim_verification_resend_slot?(@cust)
            # Cooldown claimed: this is the first duplicate signup in the
            # window, so the resend proceeds. The cooldown bounds mailbox
            # spam AND reset_secret rotation from unauthenticated repeat
            # signups (each resend invalidates the previous verification
            # link). When the claim fails the resend is skipped SILENTLY —
            # the response below stays byte-identical either way, because
            # any observable difference would be an enumeration oracle.
            OT.info "[account-exists-unverified] Resending verification for #{@cust.obscure_email}"
            send_verification_email
          end

          # Use existing customer attributes
          @customer_role = @cust.role || 'customer'
        else
          # Read and compute all that a request can make fail before the
          # record is written. A step that raises after that leaves the record
          # of a sign-up that was answered with an error: it has no password,
          # and every later sign-up for the address is taken as a duplicate.
          credentials         = Onetime::Customer.new.update_passphrase(password)
          custom_domain       = if display_domain
                                  Onetime::CustomDomain.load_by_display_domain(display_domain)
                                end
          # The provisioning origin is lifecycle/audit metadata only:
          # capabilities are governed by org role.
          provisioning_origin = if invite_token_given?
                                  'invite'
                                elsif custom_domain
                                  'domain_signup'
                                else
                                  'canonical_signup'
                                end

          @cust = Onetime::Customer.create!(email: email)

          cust.passphrase            = credentials.passphrase
          cust.passphrase_encryption = credentials.passphrase_encryption

          # New accounts default to 'customer' role. Colonel promotion
          # is handled exclusively via CLI: bin/ots customers role promote user@example.com
          @customer_role = 'customer'

          cust.verified            = @autoverify
          cust.verified_by         = 'autoverify' if @autoverify  # Track verification method
          cust.role                = @customer_role
          # The signup domain is kept for re-verification and background jobs.
          cust.signup_domain_id    = custom_domain.identifier if custom_domain
          cust.provisioning_origin = provisioning_origin

          cust.save

          # An unverified account expires unless it is verified within the
          # configured period (Customer::Features::UnverifiedExpiration).
          # A no-op under autoverify, where the account is already verified.
          cust.expire_unless_verified!

          session_id = @strategy_result.session['id']
          ip_address = create_account_client_ip
          OT.info "[new-customer] #{cust.objid} #{cust.role} #{ip_address} #{session_id}"

          # Send verification email for new accounts (unless autoverify is enabled)
          unless @autoverify
            case send_verification_email
            when false
              # The email could not be handed over. A delivery that fails later
              # is logged where it happens (Logic::Base#send_verification_email).
              OT.lw "[signup] Verification email failed for #{cust.obscure_email} — account is unverified and cannot sign in. " \
                    'Fix emailer config (EMAILER_MODE/SMTP_HOST), or run: bin/ots customers verify EMAIL. ' \
                    'AUTH_AUTOVERIFY=true applies to later sign-ups only'
            when :throttled
              # Not a mail problem: the per-address window
              # (Onetime::Security::VerificationEmailWindow) held it back.
              OT.info "[signup] Verification email not sent for #{cust.obscure_email}: one was already sent to this address within the window"
            end
          end
        end

        success_message = if autoverify
                            I18n.t('web.COMMON.autoverified_success', locale: @locale)
                          else
                            # Security: Return generic success message that doesn't reveal account existence
                            # This message is identical for: new accounts, existing verified, and existing unverified
                            # Note: Even though we say "verification email", we don't reveal if account already exists
                            I18n.t('web.COMMON.signup_success_generic', locale: @locale)
                          end

        @sess['success_message'] = success_message

        success_data
      end

      def success_data
        # Security: Use obscured email to prevent email enumeration.
        # Returning the exact email would confirm account existence.
        { user_id: cust.extid, email: cust.obscure_email, role: customer_role }
      end

      private

      # Whether the request names an invitation. The value is not validated
      # here, so a String that is not valid UTF-8 must not raise.
      def invite_token_given?
        params['invite_token'].to_s.scrub('').strip != ''
      end

      def form_fields
        { email: email }
      end

      # The limiter subject, and the IP in the [new-customer] log line.
      #
      # SYMBOL key. build_metadata (auth_strategies/helpers.rb) builds this hash
      # with symbol keys, and every other reader in the codebase uses :ip; this
      # class was the sole site indexing it with the string 'ip', which returned
      # nil, so [new-customer] had been logging a blank IP. Reading it once here
      # keeps the limiter key and the log line on the same value.
      #
      # AuthStrategies::Helpers#client_ip sources it from env['otto.client_ip'],
      # so it is trusted-proxy-resolved and privacy-masked, not header-spoofable
      # — subject to the collapse condition documented on the limiter module.
      def create_account_client_ip
        @strategy_result&.metadata&.[](:ip)
      end

      # Validates if the email domain is allowed for account creation.
      #
      # Resolution order:
      #   1. Per-domain SignupConfig (if display_domain available and config enabled)
      #   2. Global allowed_signup_domains config (fallback)
      #
      # @param email [String] The email address to validate
      # @return [Boolean] true if domain is allowed or no restrictions configured
      #
      # @note This method is security-sensitive:
      #   - Does not reveal which domains are allowed in error messages
      #   - Uses case-insensitive domain matching
      def allowed_signup_domain?(email)
        Onetime::SignupValidation.valid_signup_email?(
          email,
          display_domain: display_domain,
          custom_domain_lookup: custom_domain_lookup,
          domain_strategy: domain_strategy,
        )
      end

      def signup_config_display_domain
        display_domain
      end

      # Classification hook for SignupConfigResolution's read-failure path
      # (#4157). Same value the controller gate uses — Logic::Base lifts it
      # from the strategy result's metadata, which DomainStrategy populated —
      # so autoverify resolution and the gate carve out the same operator
      # hosts. Without this the mixin's fail-closed default (nil) would 503
      # canonical sign-ups on any Redis blip during process_params.
      def signup_config_domain_strategy
        domain_strategy
      end

      # The request's shared CustomDomain lookup (#4220), lifted off the
      # strategy metadata by Logic::Base. nil when the request made no
      # lookup, in which case the mixin reads the display domain itself.
      def signup_config_custom_domain_lookup
        custom_domain_lookup
      end

      def signup_config_auth_setting(key)
        OT.conf.get(['site', 'authentication', key], nil)
      end
    end
  end
end
