# apps/web/auth/config/hooks/webauthn.rb
#
# frozen_string_literal: true

require 'onetime/session/surface'
require 'onetime/utils/client_ip'
require 'onetime/security/login_source_rate_limiter'
require_relative 'credential_change'

#
# ==============================================================================
# USER JOURNEY: WEBAUTHN AUTHENTICATION (BIOMETRIC/SECURITY KEY)
# ==============================================================================
#
# This file configures Rodauth hooks for WebAuthn authentication, enabling
# users to log in using biometric authentication (fingerprint, Face ID) or
# physical security keys (YubiKey, Titan Key).
#
# WEBAUTHN OVERVIEW:
# WebAuthn is a W3C standard that allows passwordless authentication using:
# - Biometric sensors (Touch ID, Face ID, Windows Hello)
# - Hardware security keys (YubiKey, Titan Key, FIDO2 devices)
# - Platform authenticators (built into devices)
#
# USER JOURNEY - CREDENTIAL REGISTRATION:
#
# 1. USER INITIATES WEBAUTHN SETUP
#    - User navigates to security settings
#    - Clicks "Add Security Key" or "Add Biometric"
#    - Server generates challenge (random bytes)
#
# 2. BROWSER PROMPTS FOR AUTHENTICATION
#    - Browser shows native prompt: "Use Touch ID?" or "Insert security key"
#    - User provides biometric or inserts/taps security key
#    - Device generates public/private key pair
#    - Private key stays on device (never sent to server)
#    - Public key sent to server with attestation
#
# 3. CREDENTIAL STORED (after_webauthn_setup)
#    - Server validates attestation
#    - Public key stored in account_webauthn_keys table
#    - Credential assigned friendly name (e.g., "MacBook Touch ID")
#    - User sees confirmation: "Security key added successfully"
#
# USER JOURNEY - PASSWORDLESS LOGIN:
#
# 1. USER VISITS LOGIN PAGE
#    - Option: Enter email OR use browser autofill
#    - Passwordless mode: No password field shown
#    - User clicks "Sign in with Security Key" or enters email
#
# 2. WEBAUTHN AUTHENTICATION PROMPT (before_webauthn_auth)
#    - Server generates authentication challenge
#    - Browser shows prompt: "Use Touch ID to sign in?"
#    - User provides biometric or taps security key
#
# 3. CRYPTOGRAPHIC VERIFICATION
#    - Device signs challenge with private key
#    - Signed challenge sent to server
#    - Server verifies signature using stored public key
#    - Success: User authenticated without password
#    - Failure: Error message, user can try again or use password
#
# 4. AUTHENTICATED SESSION
#    - Session established with full authentication
#    - Timestamp updated in account_webauthn_keys.last_use
#    - User redirected to dashboard
#    - Base after_login hook fires (session sync, logging)
#
# SECURITY BENEFITS:
# - Phishing resistant (challenge tied to domain)
# - No password to steal or forget
# - Private key never leaves device
# - Multi-factor by design (possession + biometric/PIN)
# - Resistant to credential stuffing attacks
#
# ==============================================================================

module Auth::Config::Hooks
      module WebAuthn
        def self.configure(auth)
      CredentialChange.configure(auth)

      # CONFIGURATION NOTE:
      # Passwordless WebAuthn login is enabled by default - users can sign in
      # with ONLY their biometric/security key, no password required.
      #
      # Browser autofill integration allows users to select their credential
      # from browser's saved credentials list for one-click authentication.
      # Customize via webauthn_auth_js if autofill behavior needs adjustment.

      # ========================================================================
      # HOOK: Before WebAuthn Registration
      # ========================================================================
      #
      # Fires inside the setup transaction, after the credential has
      # verified and before it is stored. Records whether the session is
      # two-factor authenticated yet, which decides whether
      # after_webauthn_setup renews the session id (hooks/two_factor.rb,
      # #4466).
      #
      auth.before_webauthn_setup do
        refuse_setup_past_admin_session!
        Auth::Operations::RemoveUnprovenAccess.refuse_overtaken!(db: db, account_id: account_id, env: request.env)
        note_two_factor_state_before_setup
      end

      # ========================================================================
      # HOOK: After WebAuthn Registration (Credential Stored)
      # ========================================================================
      #
      # USER JOURNEY CONTEXT:
      # This hook fires after user successfully registers a WebAuthn credential
      # (biometric or security key). The credential is now stored and ready to use.
      #
      # USER ACTION: Provided biometric or tapped security key during setup
      # SERVER ACTION: Validated attestation and stored public key
      #
      # WHAT HAPPENS:
      # 1. Browser's WebAuthn API collected credential from authenticator
      # 2. Rodauth validated attestation and credential format
      # 3. Public key stored in account_webauthn_keys table with:
      #    - account_id (owner of credential)
      #    - webauthn_id (unique credential identifier)
      #    - public_key (for signature verification)
      #    - sign_count (replay attack prevention)
      #    - last_use (tracking timestamp)
      # 4. **THIS HOOK FIRES** for logging and timestamp update
      #
      # DATABASE STATE:
      # - account_webauthn_keys has new row with credential data
      # - User can now authenticate with this credential
      # - Multiple credentials can be registered per account
      #
      # USER EXPERIENCE:
      # - User sees "Security key added successfully" message
      # - Credential appears in security settings list
      # - Can assign friendly name (e.g., "Work MacBook", "YubiKey")
      # - Can immediately use for login
      #
      auth.after_webauthn_setup do
        # First, so a refused setup stamps nothing (hooks/two_factor.rb, #4466).
        renew_session_id_after_factor_setup('webauthn')
        end_other_sessions_after_first_factor

        # Rodauth exposes no accessor for the credential it just stored, and
        # `webauthn_setup_webauthn_id_param` never existed in the gem (the
        # NameError rolled back the whole setup transaction — every passkey
        # registration 500'd). The stored webauthn_keys_webauthn_id_column
        # value is PublicKeyCredential#id, which the webauthn gem reads from
        # the client payload's "id" (public_key_credential.rb from_client);
        # webauthn_setup_data is the feature's own parsed view of that payload.
        webauthn_id = webauthn_setup_data['id']

        Onetime.get_logger('Auth::WebAuthn').info 'WebAuthn credential registered',
          account_id: account[:id],
          email: account[:email],
          webauthn_id: webauthn_id

        # Stamp the surface_scope column with the descriptor of the surface
        # this credential was registered against (#4414). This is the SAME
        # {Onetime::Session::Surface} classifier the login-side surface binding
        # (#4409) uses, so the two markers agree at ceremony time. Stored as
        # JSON so a NULL is distinguishable from a legitimate descriptor and
        # so read-side parsing can be tolerant. An :invalid request is
        # classified again, so a datastore blip still stamps the real
        # surface. A nil descriptor (a host we do not serve, an unresolved
        # :custom) is stored as NULL — the same value legacy rows carry —
        # which {Onetime::Session::ReauthPolicy} treats as :platform. An outage that
        # leaves the surface unreadable does not get here: the session
        # evaluator refuses the registration request first. That is
        # the right refusal shape here too: if we cannot classify the
        # registration surface, we must not later widen offer rules based on
        # a guess.
        #
        # Non-fatal: the credential itself is already written by the
        # webauthn gem's setup route; if the scope stamp fails, the row
        # exists (and remains offerable on canonical) — we log and move on.
        # A failure here must not fail the registration ceremony the user
        # just completed.
        begin
          surface_descriptor = Onetime::Session::Surface.for_env(request.env)
          surface_payload    = surface_descriptor.nil? ? nil : JSON.generate(surface_descriptor)
          db[webauthn_keys_table]
            .where(webauthn_keys_account_id_column => account_id,
              webauthn_keys_webauthn_id_column => webauthn_id,
            )
            .update(
              webauthn_keys_last_use_column => Sequel::CURRENT_TIMESTAMP,
              surface_scope: surface_payload,
              rp_id: webauthn_rp_id,
            )
        rescue StandardError => ex
          Onetime.get_logger('Auth::WebAuthn').error 'WebAuthn surface stamp failed',
            account_id: account[:id],
            webauthn_id: webauthn_id,
            error: ex.message,
            error_class: ex.class.name
          # Best-effort: still refresh last_use so the row's timestamp is
          # accurate even when the scope stamp path fails.
          db[webauthn_keys_table]
            .where(webauthn_keys_account_id_column => account_id,
              webauthn_keys_webauthn_id_column => webauthn_id,
            )
            .update(webauthn_keys_last_use_column => Sequel::CURRENT_TIMESTAMP)
        end
      end

      # ========================================================================
      # HOOK: Before WebAuthn Authentication (Login Attempt)
      # ========================================================================
      #
      # USER JOURNEY CONTEXT:
      # This hook fires when user attempts to authenticate using WebAuthn.
      # User has provided biometric or tapped security key to sign challenge.
      #
      # USER ACTION: Provided biometric or tapped security key at login prompt
      # SERVER ACTION: About to verify cryptographic signature
      #
      # WHAT HAPPENS:
      # 1. User clicked "Sign in with Security Key" or browser autofill
      # 2. Server generated cryptographic challenge (random bytes)
      # 3. Browser prompted: "Use Touch ID?" or "Insert security key"
      # 4. User provided biometric or tapped security key
      # 5. Authenticator signed challenge with private key
      # 6. **THIS HOOK FIRES** before signature verification
      # 7. Rodauth verifies signature using stored public key
      # 8. Success: User authenticated, after_login hook fires
      # 9. Failure: after_webauthn_auth_failure hook fires
      #
      # AUTHENTICATION FLOW:
      # - Signature verified against public key in account_webauthn_keys
      # - Sign count validated (must increment, prevents replay attacks)
      # - Challenge must match (prevents man-in-the-middle attacks)
      # - Domain must match (prevents phishing)
      #
      # USER EXPERIENCE:
      # - Success: Instant login, redirected to dashboard
      # - Failure: "Authentication failed" error, can retry
      # - Much faster than password entry
      # - No typing required, works on mobile and desktop
      #
      # A source locked out for failed sign-ins (LoginSourceRateLimiter) is
      # refused on the passkey route too, so it cannot switch routes. WebAuthn
      # login failures are not counted: an assertion cannot be guessed, and
      # Rodauth has no failure hook on that route.
      #
      # Registered only where webauthn_login is enabled (production enables it
      # with webauthn; a Rodauth config with webauthn alone has no such hook).
      if auth.respond_to?(:before_webauthn_login_route)
        auth.before_webauthn_login_route do
          if request.post?
            Onetime::Security::LoginSourceRateLimiter.check_login_source_rate_limit!(
              Onetime::Utils::ClientIp.from_request(request),
            )
          end
        end
      end

      # ========================================================================
      # Passwordless login requires user verification
      # ========================================================================
      #
      # A passkey that signs in WITHOUT a password must prove both factors
      # itself: possession of the key AND the user's PIN or biometric (the
      # UV flag in the signed authenticator data). A security key with no
      # PIN reports UV=0: it is a single possession factor, and it is often
      # the very key a user registered as the SECOND factor behind their
      # password. Accepting it here let that key alone replace password +
      # key. NIST SP 800-63B treats a non-verifying cryptographic device as
      # single-factor; WebAuthn Level 3 calls passwordless without UV a
      # single-factor login.
      #
      # So a webauthn-login assertion whose signature verified but whose
      # authenticator did not verify the user is refused with 401. The user
      # signs in with their password and uses the same key as the second
      # factor (webauthn-auth, where UV is not required). Platform passkeys
      # (Touch ID, Face ID, Windows Hello, synced passkeys) always verify,
      # and a FIDO2 key with a PIN set prompts for it under 'preferred'.
      #
      # The check sits on the credential parse rather than a hook because
      # before_webauthn_login receives no credential. It only applies on the
      # webauthn_login route; the MFA route (webauthn_auth) is unchanged.
      # rubocop:disable Lint/NestedMethodDefinition -- auth_class_eval evaluates in Auth class context
      auth.auth_class_eval do
        def webauthn_auth_credential_from_form_submission
          credential = super
          if current_route == :webauthn_login && !credential.response.authenticator_data.user_verified?
            Onetime.get_logger('Auth::WebAuthn').info 'Passwordless login refused: authenticator did not verify the user',
              account_id: account && account[:id]
            @webauthn_user_verification_refused = true
            throw_error_reason(
              :webauthn_user_verification_required,
              invalid_key_error_status,
              webauthn_auth_param,
              webauthn_user_verification_required_message,
            )
          end
          refuse_passkey_of_another_domain!(credential.id)
          credential
        end

        # A passkey registered on a custom domain signs in on that domain
        # only. A browser keeps to that by itself, because the RP ID is the
        # domain; this is the same rule on the server. A session on a custom
        # domain can register one, and must not gain the rest of the account
        # with it (Onetime::Session::OrganizationScope). Answered like an
        # assertion that does not verify. A passkey from another host, or from
        # before the surface was recorded, is left to the RP ID.
        def refuse_passkey_of_another_domain!(webauthn_id)
          recorded = webauthn_keys_ds.where(webauthn_keys_webauthn_id_column => webauthn_id).get(:surface_scope)
          return if recorded.to_s.empty?

          surface = JSON.parse(recorded)
          return unless surface['kind'] == 'custom'
          return if surface == Onetime::Session::Surface.for_env(request.env)

          Onetime.get_logger('Auth::WebAuthn').warn 'Passkey refused: registered on another custom domain',
            account_id: account && account[:id]
          throw_error_reason(
            :invalid_webauthn_auth_param,
            invalid_key_error_status,
            webauthn_auth_param,
            webauthn_invalid_auth_param_message,
          )
        end

        # The route reports webauthn_login_error_flash as the JSON `error`,
        # which is what the sign-in page shows; the reason's message alone
        # would only reach `field-error`.
        def webauthn_login_error_flash
          return webauthn_user_verification_required_message if @webauthn_user_verification_refused

          super
        end

        # Worded for every account: an SSO-only account has no password.
        def webauthn_user_verification_required_message
          'This security key did not verify you with a PIN or biometric. ' \
            'Use a passkey that asks for one, or sign in another way and use ' \
            'this key as your second factor.'
        end
      end
      # rubocop:enable Lint/NestedMethodDefinition

      auth.before_webauthn_auth do
        Onetime.get_logger('Auth::WebAuthn').debug 'Processing WebAuthn authentication',
          account_id: account[:id]

        # NOTE: Session synchronization happens after successful verification
        # The base after_login hook will fire to:
        # - Sync session data (user_id, email, etc.)
        # - Update last_login timestamp
        # - Log successful authentication
        # - Redirect to intended destination
      end

      # ========================================================================
      # HOOK: After WebAuthn Authentication Failure
      # ========================================================================
      #
      # USER JOURNEY CONTEXT:
      # This hook fires when WebAuthn authentication fails. The signature
      # verification did not succeed, or another validation step failed.
      #
      # USER ACTION: Attempted to authenticate with biometric/security key
      # SERVER ACTION: Signature verification failed
      #
      # COMMON FAILURE SCENARIOS:
      # 1. User cancelled browser prompt (didn't provide biometric)
      # 2. Wrong security key used (not registered for this account)
      # 3. Sign count decreased (potential cloned credential)
      # 4. Challenge expired (took too long to respond)
      # 5. Credential revoked or deleted
      # 6. Browser/device not compatible with WebAuthn
      #
      # WHAT HAPPENS:
      # 1. Rodauth signature verification failed
      # 2. **THIS HOOK FIRES** for logging and monitoring
      # 3. Error message shown to user
      # 4. User remains unauthenticated
      #
      # USER EXPERIENCE:
      # - User sees error message: "Authentication failed"
      # - Can retry with same credential
      # - Can try different credential if multiple registered
      # - Can fall back to password authentication if enabled
      # - Security team may investigate repeated failures
      #
      # SECURITY CONSIDERATIONS:
      # - Multiple failures may indicate attack attempt
      # - Sign count regression indicates credential cloning
      # - Log failure for security monitoring and alerts
      #
      auth.after_webauthn_auth_failure do
        Onetime.get_logger('Auth::WebAuthn').warn 'WebAuthn authentication failed',
          account_id: account[:id],
          email: account[:email]

        # Counted against the source's failed sign-in budget, like a wrong
        # password (LoginSourceRateLimiter).
        Onetime::Security::LoginSourceRateLimiter.record_login_source_failure!(
          Onetime::Utils::ClientIp.from_request(request),
        )
      end

      # ========================================================================
      # HOOK: Before WebAuthn Credential Removal
      # ========================================================================
      #
      # USER JOURNEY CONTEXT:
      # This hook fires when user removes a WebAuthn credential from their
      # security settings. The credential will be deleted after this hook.
      #
      # USER ACTION: Clicked "Remove" button next to credential in settings
      # SERVER ACTION: About to delete credential from database
      #
      # WHAT HAPPENS:
      # 1. User navigates to security settings
      # 2. Views list of registered WebAuthn credentials
      #    - Each shows: name, type (biometric/security key), last used
      # 3. Clicks "Remove" on specific credential
      # 4. Confirms removal (if confirmation enabled)
      # 5. **THIS HOOK FIRES** for logging before deletion
      # 6. Credential deleted from account_webauthn_keys table
      # 7. User sees "Credential removed successfully"
      #
      # DATABASE STATE:
      # - Credential still exists but about to be deleted
      # - After hook completes, row removed from account_webauthn_keys
      # - User cannot authenticate with this credential anymore
      #
      # USER EXPERIENCE:
      # - Credential disappears from settings list
      # - If last credential: Warning about losing passwordless access
      # - May need to use password or add new credential
      # - Cannot undo removal (must re-register if needed)
      # - Every other session of the account ends
      #
      # COMMON SCENARIOS:
      # - Lost device (remove compromised credential)
      # - Upgraded device (remove old, add new)
      # - Security cleanup (remove unused credentials)
      # - Switching authentication methods
      #
      # SECURITY CONSIDERATIONS:
      # - Log removal for audit trail
      # - Consider notification email if credential removed
      # - Prevent account lockout if removing last auth method
      #
      auth.before_webauthn_remove do
        Onetime.get_logger('Auth::WebAuthn').info 'Removing WebAuthn credential',
          account_id: account[:id],
          email: account[:email],
          webauthn_id: param(webauthn_remove_param)

        # Log credential removal for security audit
        # Consider sending notification email to account owner
        # System may prevent removal if it's the only auth method
      end

      # ========================================================================
      # HOOK: After WebAuthn Credential Removal
      # ========================================================================
      #
      # The credential is gone. A recent full re-authentication proof (#4410)
      # produced by it — a WebAuthn-primary login, or WebAuthn as the second
      # factor of a password ceremony — must not outlive the credential, so
      # the proof is cleared here (#4420). Fires inside Rodauth's remove
      # transaction, after the row is deleted.
      #
      # Then the other sessions end: see
      # CredentialChange#end_other_sessions_after_passkey_removal.
      #
      auth.after_webauthn_remove do
        Onetime::Session::RecentReauth.clear(session)
        end_other_sessions_after_passkey_removal(hook: :after_webauthn_remove)
      end

      # ========================================================================
      # HOOKS: Removal of every second factor at once
      # ========================================================================
      #
      # POST /auth/multifactor-disable deletes the passkeys with the other
      # factors and does not call after_webauthn_remove. An account without a
      # passkey loses no way to sign in here, so its sessions go on.
      #
      auth.before_two_factor_disable do
        @two_factor_disable_removes_passkeys = webauthn_setup?
      end

      auth.after_two_factor_disable do
        next unless @two_factor_disable_removes_passkeys

        Onetime::Session::RecentReauth.clear(session)
        end_other_sessions_after_passkey_removal(hook: :after_two_factor_disable)
      end
        end
  end
end
