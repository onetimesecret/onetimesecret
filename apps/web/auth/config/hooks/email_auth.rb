# apps/web/auth/config/hooks/email_auth.rb
#
# frozen_string_literal: true

#
# ==============================================================================
# USER JOURNEY: EMAIL AUTH (PASSWORDLESS LOGIN VIA MAGIC LINK)
# ==============================================================================
#
# This file configures Rodauth hooks for email auth (aka "magic link" login).
# Users can log in without entering a password by clicking a unique link sent
# to their email.
#
# USER FLOW (WITHOUT MFA):
#
# 1. USER REQUESTS MAGIC LINK
#    - User visits login page and enters email address
#    - Clicks "Send Magic Link" button
#    - System generates unique token and stores in database
#    - Email sent with link: https://example.com/email-auth?key=TOKEN
#    - after_email_auth_request hook fires
#
# 2. USER RECEIVES EMAIL
#    - User opens email client
#    - Sees "Log in to OneTime" email with prominent button/link
#    - Link contains time-limited authentication token (default: 15 min)
#
# 3. USER CLICKS MAGIC LINK
#    - Browser opens the SPA page: GET /email-login?key=TOKEN
#    - The page posts the key: POST /auth/email-login (CSRF token required)
#    - before_email_auth_route hook fires to validate token presence, and to
#      ask for a confirmation in a browser that did not request the link
#    - Rodauth validates token exists and hasn't expired
#    - If valid: User authenticated via email verification
#    - If invalid/expired: Error message, user can request new link
#
# 4. AUTHENTICATED SESSION
#    - Session established with email authentication
#    - Token consumed (one-time use only)
#    - User redirected to dashboard or intended destination
#    - Standard after_login hooks fire (session sync, logging)
#
# USER FLOW (WITH MFA ENABLED):
#
# Steps 1-3 are identical to above, then:
#
# 4. MFA REQUIRED
#    - After successful email verification (step 3)
#    - after_login hook detects user has MFA configured
#    - Session marked with awaiting_mfa = true
#    - User redirected to MFA verification page
#    - Frontend shows partial authentication state
#
# 5. USER COMPLETES MFA
#    - User enters TOTP code or uses WebAuthn device
#    - POST /auth/otp-auth or POST /auth/webauthn-auth
#    - If valid: session['awaiting_mfa'] = false
#    - User now fully authenticated
#
# 6. FULLY AUTHENTICATED SESSION
#    - Multi-factor authentication complete
#    - User has proven: email access + device possession
#    - Full access to account granted
#
# DEFENSE IN DEPTH:
# When MFA is enabled, magic link provides the first factor (email ownership)
# but the user must still complete the second factor (TOTP/WebAuthn).
# This protects against compromised email accounts
#
# SECURITY CONSIDERATIONS:
# - Tokens are single-use and time-limited
# - Token validates email ownership (email is verified through access)
# - No password needed, reduces phishing risk
# - HTTPS required to prevent token interception
# - Token invalidated after use or expiration
# - The token proves access to the mailbox, not that the person at this
#   browser asked to sign in. A browser that did not request the link has to
#   confirm the account first (see CONFIRMATION below)
#
# CONFIRMATION:
# A person must not be signed in to an account they did not choose. Mail is
# also read on another device than the one that asked, so refusing every other
# browser would break an ordinary sign-in. So:
#   - The request (hooks/email_login_request.rb) notes the submitted login in
#     the browser's session. A link for that login signs in directly there.
#   - Any other browser is answered 409 with `reason` =
#     email_auth_confirmation_required and the account's address, and the key
#     is not consumed. The page shows the address and posts again with
#     `confirm` once the person agrees.
#   - The session is per host. A link requested on a custom domain that opens
#     on the canonical host (Auth::PublicHost) is asked for there too, also in
#     the same browser.
# Same consent step as the SSO linking page (routes/sso_link_confirm.rb).
#
# ==============================================================================

module Auth::Config::Hooks
  module EmailAuth
    # Session key (a String, as all session keys are) for the login this
    # browser last requested a link for.
    REQUESTED_LOGIN_KEY = 'email_auth_requested_login'
    CONFIRM_PARAM       = 'confirm'
    CONFIRM_REASON      = :email_auth_confirmation_required

    # Notes which login this browser requested a link for. Called for every
    # accepted request, whether or not the login has an account, so the
    # session says nothing about account existence.
    def self.remember_request!(rodauth)
      login = rodauth.param_or_nil(rodauth.login_param)
      return if login.nil?

      rodauth.session[REQUESTED_LOGIN_KEY] = rodauth.normalize_login(login)
    end

    # The address to confirm before this request may sign in, or nil when no
    # confirmation is due: it was given, this browser requested the link, or
    # the key matches no account (Rodauth then answers its own invalid-key
    # error). Reads the key the way Rodauth's route does, session value first,
    # so the address shown is the account that would be signed in.
    def self.login_to_confirm(rodauth)
      return if rodauth.param_or_nil(CONFIRM_PARAM) == 'true'

      key     = rodauth.send(:session_param, rodauth.email_auth_session_key, rodauth.email_auth_key_param)
      account = key && rodauth.send(:_account_from_email_auth_key, key)
      return unless account

      login = account[rodauth.login_column]
      return if rodauth.session[REQUESTED_LOGIN_KEY] == rodauth.normalize_login(login)

      login
    end

    def self.configure(auth)
      # ========================================================================
      # HOOK: Before Email Auth Route (Token Validation)
      # ========================================================================
      #
      # USER JOURNEY CONTEXT:
      # This hook fires when the sign-in page the emailed link opens posts the
      # key from its URL.
      #
      # USER ACTION: Clicks link in email
      # REQUEST: POST /auth/email-login { key, confirm? }
      #
      # WHAT HAPPENS:
      # 1. Extract 'key' parameter
      # 2. Validate token is present (not nil or empty)
      # 3. If missing: Redirect to login with error message
      # 4. If this browser did not request the link and the person has not
      #    confirmed: 409 with the account's address; the key stays valid
      # 5. Otherwise: Continue to Rodauth's token verification
      #    - Rodauth checks token exists in account_email_auth_keys table
      #    - Validates token hasn't expired (default: 1 day)
      #    - Validates token hasn't been used
      # 6. Success: User logged in, token marked as consumed
      # 7. Failure: Error page, user can request new magic link
      #
      # USER EXPERIENCE:
      # - Success: Instant login, redirected to dashboard
      # - Token missing: "Authentication token is missing" error
      # - Token expired: "This link has expired" error
      # - Token used: "This link has already been used" error
      #
      auth.before_email_auth_route do
        Onetime.get_logger('Auth').debug 'Processing magic link authentication'

        # Extract authentication token from URL query parameter
        # Expected format: ?key=TOKEN
        auth_token = param_or_nil('key')

        # Validate token presence before continuing to Rodauth verification
        if auth_token.nil? || auth_token.to_s.empty?
          Onetime.get_logger('Auth').error 'The email authentication token is missing.'
          # Redirect to Vue frontend login page with error indicator
          # (Vue reads auth_error query param; flash not used by frontend)
          redirect '/signin?auth_error=token_missing'
        end

        # Internal requests are server-initiated; no person to ask.
        next if respond_to?(:internal_request?, true) && internal_request?

        if request.post? && (login = Auth::Config::Hooks::EmailAuth.login_to_confirm(self))
          json_response[:email] = login
          set_redirect_error_status 409
          set_error_reason CONFIRM_REASON
          set_redirect_error_flash 'Confirm that you want to sign in with this link'
          redirect email_auth_email_sent_redirect
        end

        # Token present - Rodauth will now verify validity and expiration
      end

      # ========================================================================
      # HOOK: After Email Auth Request (Magic Link Sent)
      # ========================================================================
      #
      # USER JOURNEY CONTEXT:
      # This hook fires after Rodauth successfully generates a magic link token
      # and sends the email to the user. The user has not yet clicked the link.
      #
      # USER ACTION: Submitted email address and clicked "Send Magic Link"
      # SERVER ACTION: Generated token, stored in database, sent email
      #
      # WHAT HAPPENS:
      # 1. Rodauth generates cryptographically secure random token
      # 2. Token stored in account_email_auth_keys table with:
      #    - account_id (links token to user)
      #    - key (the token value)
      #    - deadline (expiration timestamp)
      #    - email_last_sent (rate limiting)
      # 3. Email composed with link: https://app.com/email-auth?key=TOKEN
      # 4. Email sent via configured mailer
      # 5. **THIS HOOK FIRES** for logging and tracking
      #
      # DATABASE STATE:
      # - account_email_auth_keys has new row with unused token
      # - Token valid until deadline (15 minutes after issue; see
      #   config/features/email_auth.rb)
      #
      # USER EXPERIENCE:
      # - User sees "Check your email" confirmation message
      # - Email arrives with "Log in to OneTime" subject
      # - User can click link anytime before expiration
      # - User can request new link if needed (rate limited)
      #
      # NEXT STEPS:
      # - User opens email → clicks link → before_email_auth_route fires
      # - Token validates → user logged in → base after_login hook fires
      #
      auth.after_email_auth_request do
        Onetime.get_logger('Auth').info 'Magic link email sent',
          account_id: account[:id],
          email: account[:email]

        # NOTE: Successful login tracking happens later in the flow
        # When user clicks link and authenticates, the base after_login
        # hook will fire to sync session and log successful authentication
      end
    end
  end
end
