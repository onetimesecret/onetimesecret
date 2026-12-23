# apps/web/auth/config/features/account_management.rb
#
# frozen_string_literal: true

require 'onetime/security/verification_email_window'
require_relative 'verification_key'

module Auth::Config::Features
  module AccountManagement
    def self.configure(auth)
      # Account lifecycle features
      auth.enable :create_account
      auth.enable :close_account
      auth.enable :change_password
      auth.enable :reset_password

      configure_create_account_response(auth)

      # invite_signup_for, the invitation sign-up rule the blocks below ask.
      auth.auth_class_eval { include InviteSignupRule }

      # Enabled whenever this deployment verifies new accounts
      # (Onetime.auth_config.verify_account_loaded?): by the verify_account
      # flag, or because webauthn_verify_account depends on it. That
      # sub-feature is enabled later, in features/webauthn.rb, so enabling
      # verify_account here as well, in the module that owns the account
      # lifecycle, means the feature exists before the verification email
      # template (config/email.rb) and the after_verify_account hook
      # (config/hooks/account.rb) are configured, and the settings below
      # apply to the passkey signup ceremony too. Off under RACK_ENV=test via
      # the YAML config unless a lane turns it on.
      if Onetime.auth_config.verify_account_loaded?
        auth.enable :verify_account

        # A deadline for the emailed key, and a new key on resend. The
        # deadline needs Sequel's date_arithmetic extension.
        auth.use_date_arithmetic? true
        auth.auth_class_eval { include Auth::Config::Features::VerificationKey }

        # The mailbox holder chooses the password when using the verification
        # link. Passkey verification performs its own credential ceremony.
        auth.verify_account_set_password? do
          !Onetime.auth_config.webauthn_verify_account_loaded?
        end

        # An invitation is validated before account creation in the account
        # hook. Its signup path immediately opens the account, so it still
        # needs a password at creation. Recheck here as this setting controls
        # whether a credential is written.
        auth.create_account_set_password? do
          token = Auth::Config::Features::AccountManagement.invite_token_param(param_or_nil('invite_token'))
          !token.empty? && invite_signup_for(token, param(login_param)).valid?
        end

        # Redirect after email verification.
        #
        # Precedence (issue #4305): a valid paid-plan intent (#3126) wins, then
        # the `?redirect=` the user started signup with, then /account.
        #
        # DOES NOT APPLY TO JSON/SPA CLIENTS. Rodauth's json feature overrides
        # `redirect(_)` to discard its argument and return the JSON body
        # instead (rodauth-2.45.0 features/json.rb:205-208), and
        # verify_account_response calls `redirect verify_account_redirect`
        # (rodauth.rb:254) — so this block still RUNS (Ruby evaluates the
        # argument, which is why the session keys are consumed either way) but
        # its return value is thrown away. The SPA gets its destination from
        # json_response[:redirect], set in the after_verify_account hook. Kept
        # here for the non-JSON form-post path, which is a real 302.
        auth.verify_account_redirect do
          # Consume BOTH keys before picking: chaining the deletes with `||`
          # short-circuits, leaving the losing key in the session to resurface
          # on a later verification in the same session. Single-use means
          # single-use for both.
          checkout_path = session.delete('plan_checkout_redirect')
          auth_path     = session.delete('auth_redirect')

          checkout_path || auth_path || '/account'
        end

        # Claim the address's verification email window at most once per
        # Rodauth instance. A harness that applies this configuration to a
        # subclass of an already configured Auth class (for example
        # full_mfa/webauthn_verify_account_recovery_codes_spec.rb) stacks two
        # send_verify_account_email overrides; without the memo the inner one
        # claims the same address again, gets false and skips the send.
        # rubocop:disable Lint/NestedMethodDefinition -- Rodauth's auth_class_eval pattern
        auth.auth_class_eval do
          def verification_email_window_claimed?
            return @verification_email_window_claimed if defined?(@verification_email_window_claimed)

            @verification_email_window_claimed = Onetime::Security::VerificationEmailWindow.claim?(email_to)
          end
        end
        # rubocop:enable Lint/NestedMethodDefinition

        # Suppress verification email only for valid invite signups.
        # The invite link proves email ownership, so no extra verification needed.
        #
        # As of issue #3221's fix, the invitation token is no longer consumed
        # by the after_create_account hook — acceptance happens via the explicit
        # POST /api/invite/:token/accept call the frontend issues against the
        # established session. find_by_token therefore continues to resolve the
        # invitation across the entire signup lifecycle (before/during/after
        # account creation).
        #
        # SECURITY: Token must be validated here — checking the raw param alone
        # would let an attacker add invite_token=garbage to suppress the email
        # for any signup, enabling email squatting.
        #
        # Every verification email this method sends first claims the
        # recipient address's window (Onetime::Security::VerificationEmailWindow):
        # one per address per hour across create-account and both resend
        # routes. A send inside the window is skipped silently; the caller
        # answers as it would after a send. On a resend the key is replaced
        # just before the email is made (VerificationKey).
        auth.send_verify_account_email do
          # Use Rodauth's `param` rather than `request.params['invite_token']` so
          # this works under internal_request too (internal_request only populates
          # rodauth.params, not the Rack request body).
          invite_token = Auth::Config::Features::AccountManagement.invite_token_param(param_or_nil('invite_token'))
          if invite_token.empty?
            if verification_email_window_claimed?
              renew_verify_account_key
              super()
            end
          else
            invite_signup = invite_signup_for(invite_token, param(login_param))

            if invite_signup.valid?
              Auth::Logging.log_auth_event(
                :verify_email_suppressed,
                level: :info,
                email: OT::Utils.obscure_email(param(login_param)),
                reason: 'valid_invite_token',
                invite_token_prefix: invite_token[0..7],
                organization_id: invite_signup.invitation.organization_objid,
              )
            else
              Auth::Logging.log_auth_event(
                :verify_email_sent_despite_token,
                level: :warn,
                email: OT::Utils.obscure_email(param(login_param)),
                reason: invite_signup.invalid_reason,
                invite_token_prefix: invite_token[0..7].gsub(/[^a-zA-Z0-9\-_]/, '?'),
              )
              if verification_email_window_claimed?
                renew_verify_account_key
                super()
              end
            end
          end
        end
      end

      # No create-account path logs the new account in. Stated here because
      # Rodauth defaults create_account_autologin? to true and verify_account
      # turns it off (rodauth 2.45.0 create_account.rb, verify_account.rb), so
      # with verification off every signup would otherwise be logged in.
      #
      # Invite signups included. The SPA's invite form posts to
      # /api/invite/:token/signup, which calls create_account as an internal
      # request and then sets up the app session itself
      # (SignupAndAccept#setup_session). An autologin there would run against
      # the internal request's own session hash, which is thrown away, and
      # leave behind an active-session row no session can present. A JSON
      # POST to /auth/create-account with an invite_token gets no session:
      # an autologin skips after_login, so the app's `authenticated` flag
      # would never be set, and the next step is signing in (next_action,
      # below).
      auth.create_account_autologin? false

      # Have successful login redirect back to originally requested page
      # @see login_return.rdoc
      auth.login_return_to_requested_location? true

      # Password requirements
      auth.password_minimum_length 8

      # Disable password confirmation field requirement
      # UI sends single password field, not password + confirmation
      auth.require_password_confirmation? false

      # Disable login confirmation field requirement, for the same reason: the
      # SPA signup form sends a single email field, never `login-confirm`.
      # Rodauth defaults this to true (login_password_requirements_base.rb) and
      # only verify_account overrides it to false, so with verify_account
      # disabled (AUTH_VERIFY_ACCOUNT_ENABLED=false) every SPA signup answered
      # 422 "logins do not match". Stated here so signup does not depend on
      # which features are enabled. change_login, the only other route that
      # reads it, is not enabled.
      #
      # Not an access control: the field is a typo guard the caller fills in
      # itself, so any client could always pass it by echoing the login. Who
      # may create which account is unchanged.
      auth.require_login_confirmation? false

      # SECURITY: Genericize the "same as current password" error.
      #
      # reset_password / change_password run an unconditional
      # `password_match?(new_password)` check (rodauth reset_password.rb:134,
      # change_password.rb:48) and, on a match, emit
      # `same_as_existing_password_message`. Rodauth's default text
      # ("invalid password, same as current password") is returned verbatim
      # in the JSON `field-error` tuple and rendered to the user.
      #
      # On the *reset* flow this is an information-disclosure oracle: a holder
      # of a valid reset token can submit a suspected password and have the
      # response confirm it matches the account's current password — without
      # changing it — enabling stealthy credential-reuse checks (OWASP
      # Authentication Cheat Sheet: use generic messages). A generic string
      # removes the explicit confirmation. The check itself is not iterable
      # (a non-matching submission completes the reset), so this is the
      # proportionate remediation; suppressing the check entirely would
      # require overriding Rodauth's reset internals.
      auth.same_as_existing_password_message 'invalid password'

      # Custom error messages
      # Override Rodauth's default generic error message
      # In JSON mode, this becomes the "error" field in the response
      # Field-specific errors are still returned in "field-error" array
      auth.create_account_error_flash 'Unable to create account'
    end

    # JSON clients cannot infer whether account creation requires an email
    # round-trip. Name the usable next step in the success response; any
    # billing_redirect already added by after_create_account remains the
    # validated checkout intent to follow after sign-in.
    #
    # The answer is the status of the account hash this request built. A
    # login that already has an account gets this same response block
    # (duplicate_signup_success_response, overrides/account_enumeration.rb),
    # read from the request's own new-account hash, never from the existing
    # row. So without an invite token a duplicate answers as a new signup
    # does.
    #
    # An invite token is the one input that changes the answer, and
    # before_create_account refuses a token that is not pending for that
    # login with the generic error (hooks/account.rb). The duplicate check
    # runs before the invite check, so a duplicate sent with a valid token
    # answers verify_email where a new invite signup answers sign_in.
    #
    # With verify_account loaded, a new account starts unverified and needs
    # the emailed link. That includes webauthn_verify_account, which depends
    # on verify_account (verify_account_loaded?, the enable above). An invite
    # signup is the exception: after_create_account opens the account and no
    # email is sent, so it answers sign_in.
    #
    # There is no "signed in" answer: create_account_autologin? is false, so
    # this route never establishes a session. The SPA's own invite form posts
    # to /api/invite/:token/signup, which does.
    #
    # The success text follows the same account status. verify_account
    # replaces create_account's notice with "An email has been sent to you
    # with a link to verify your account" for every signup (rodauth 2.45.0
    # verify_account.rb, create_account_notice_flash). An account opened at
    # signup got no email, so it gets create_account's own "Your account has
    # been created", the text a signup already gets without verify_account.
    #
    # Kept apart from configure so a spec can apply it to a Rodauth app with
    # verify_account loaded, which RACK_ENV=test turns off
    # (apps/web/auth/spec/config/features/account_management_spec.rb).
    def self.configure_create_account_response(auth)
      auth.create_account_notice_flash do
        open_account? ? 'Your account has been created' : super()
      end

      auth.create_account_response do
        json_response[:next_action] = open_account? ? 'sign_in' : 'verify_email' if json_request?
        super()
      end
    end

    # The invite_token param as send_verify_account_email reads it: stripped,
    # or '' when absent, not a String, or not valid in its encoding. `strip`
    # raises on an invalid-encoding String, and on verify-account-resend this
    # read runs only for an unverified account with a key row, so the 500
    # told that account apart from a missing login (SEC-B08). Treating such a
    # token as absent sends the ordinary verification email; a token that
    # cannot be valid UTF-8 can never name an invitation anyway.
    # Auth::ParamEncoding refuses such a request before it gets here.
    #
    # @param value [Object] param_or_nil('invite_token')
    # @return [String]
    def self.invite_token_param(value)
      return '' unless value.is_a?(String) && value.valid_encoding?

      value.strip
    end

    # Whether a sign-up is a valid invitation sign-up, and why not when it is
    # not. invalid_reason is nil for a valid one, else the name the auth log
    # uses: token_not_found, not_pending, expired or email_mismatch.
    InviteSignup = Struct.new(:invitation, :invalid_reason) do
      def valid?
        invalid_reason.nil?
      end
    end

    # The invitation sign-up rule: the token names an invitation that is
    # still pending, has not expired and was sent to the address signing up
    # (compared normalized).
    #
    # Three steps of one sign-up depend on it. before_create_account refuses
    # the sign-up when the token is not valid (config/hooks/account.rb), and
    # for a valid one create_account_set_password? stores the password and
    # send_verify_account_email sends no verification email, since
    # after_create_account opens the account. They must not disagree: a
    # sign-up read as an invitation by one and not by another could open an
    # account with no password, or skip verification. So the rule is written
    # here once, and InviteSignupRule answers it once per request.
    #
    # @param token [String] the invite_token param, already stripped
    # @param login [String] the address signing up
    # @return [InviteSignup]
    def self.invite_signup(token, login)
      invitation = Onetime::OrganizationMembership.find_by_token(token)

      invalid_reason =
        if invitation.nil?
          'token_not_found'
        elsif !invitation.pending?
          'not_pending'
        elsif invitation.expired?
          'expired'
        elsif OT::Utils.normalize_email(invitation.invited_email) != OT::Utils.normalize_email(login)
          'email_mismatch'
        end

      InviteSignup.new(invitation, invalid_reason).freeze
    end

    # Included in the Rodauth auth class by this module and by
    # Auth::Config::Hooks::Account, so each works when configured alone.
    module InviteSignupRule
      # invite_signup for this request. A Rodauth instance serves one request
      # (an internal request gets its own), so the invitation is read once
      # per token and address and every step gets the same answer.
      def invite_signup_for(token, login)
        @invite_signups                                            ||= {}
        @invite_signups[[token, OT::Utils.normalize_email(login)]] ||=
          Auth::Config::Features::AccountManagement.invite_signup(token, login)
      end
    end
  end
end
