# apps/web/auth/config/hooks/credential_change.rb
#
# frozen_string_literal: true

require 'onetime/jobs/publisher'
require 'onetime/operations/sessions/revoke_all_for_customer_except_current'
require 'onetime/session/csrf_token'

module Auth::Config::Hooks
  # What a signed-in person's credential change does to the sessions of the
  # account: every other session ends and the current one goes on under a new id.
  #
  # Defines NO hook. The owners call these methods, in this order:
  #   - after_change_password (account.rb)
  #   - after_webauthn_remove and after_two_factor_disable (webauthn.rb), through
  #     end_other_sessions_after_passkey_removal
  # after_reset_password (account.rb) has its own steps: nobody is signed in
  # there, so there is no session to keep.
  #
  # Call them inside the transaction that changes the credential.
  module CredentialChange
    def self.configure(auth)
      auth.auth_class_eval { include CredentialChange }
    end

    private

    # A session does not tell another request which passkey opened it, so all
    # other sessions of the account end. The current one goes on under a new id,
    # unless Rodauth has already ended it because the removed passkey was its
    # only proof.
    #
    # The watermark is required here: without it the removal could report success
    # while a session that the passkey opened is still accepted. When it cannot
    # be written, the removal rolls back and can be tried again.
    #
    # The API key is not changed. A password change or a new key replaces it.
    #
    # @param hook [Symbol] the calling hook, for the log
    def end_other_sessions_after_passkey_removal(hook:)
      stamp_credential_watermark(hook: hook, required: true)
      end_other_sessions_after_credential_change(
        hook: hook,
        revoked_event: :sessions_revoked_on_passkey_removal,
      )
    end

    # @param hook [Symbol] the calling hook, for the log
    # @param required [Boolean] raise when the write fails, so that the
    #   transaction rolls back and the credential stays as it was. An account
    #   without a customer record is only logged: no session of it is accepted
    def stamp_credential_watermark(hook:, required: false)
      # Rodauth is the source of truth for credentials. Here, we sync metadata
      # to the customer record: the credential watermark
      # (Customer#last_password_update), the authoritative revocation boundary
      # session validation and the async sweep below both key on.
      #
      # NOT wrapped in ErrorHandler.safe_execute (same reasoning as
      # after_reset_password in account.rb): a silently-missing watermark means the
      # async sweep runs UNGUARDED and may kill the just-rotated session —
      # fail-secure, but it must be attributable, not swallowed into routine
      # :warn logging. The stamp failure fails the change only when the caller
      # asks for that (`required`).
      stamped = Auth::Operations::UpdatePasswordMetadata.new(account: account).call
      unless stamped
        Auth::Logging.log_auth_event(
          :credential_watermark_stamp_FAILED,
          level: :error,
          account_id: account_id,
          hook: hook,
          reason: 'customer not found',
          security_warning: 'credential watermark not stamped; the watermark is the authoritative revocation boundary — the async sweep runs unguarded',
        )
      end
    rescue StandardError => ex
      Auth::Logging.log_auth_event(
        :credential_watermark_stamp_FAILED,
        level: :error,
        account_id: account_id,
        hook: hook,
        error: ex.message,
        security_warning: 'credential watermark not stamped; the watermark is the authoritative revocation boundary — the async sweep runs unguarded',
      )

      if defined?(Sentry) && Sentry.initialized?
        Sentry.capture_exception(ex) do |scope|
          scope.set_level(:error)
          scope.set_tags(component: 'auth.session_revocation', hook: hook.to_s, finding: 'M-2')
          scope.set_context('session_revocation', { account_id: account_id })
        end
      end

      raise if required
    end

    # @param hook [Symbol] the calling hook, for the log
    # @param revoked_event [Symbol] the log event for the sessions that ended
    def end_other_sessions_after_credential_change(hook:, revoked_event:)
      # SECURITY (M-2): the change must sign out every OTHER session (the
      # standard "someone else may have this credential" remediation) while
      # KEEPING the session the user makes it from. Unlike a reset, neither
      # change_password nor webauthn_remove triggers Rodauth's clear_tokens, so
      # BOTH session stores must be handled here.
      #
      # Resolve the current Rack session id (== the sid tracked in
      # Customer#active_sessions). If it cannot be determined we fail SECURE:
      # except_session_id stays nil, revoking ALL sessions incl. the current one,
      # so the user is simply logged out rather than a stale session surviving.
      current_sid = begin
        session.id&.public_id
      rescue StandardError => ex
        # Item 6: surface the swallowed error so a failure to resolve the
        # current sid is visible. We still fall through to nil (fail SECURE:
        # except_session_id stays nil → the user is logged out of every
        # session incl. the current one, rather than a stale one surviving).
        Auth::Logging.log_auth_event(
          :current_session_id_unresolved,
          level: :warn,
          account_id: account_id,
          error: ex.message,
        )
        nil
      end

      # (1) Rodauth SQL account_active_session_keys (full mode only; the
      # active_sessions feature is toggleable via AUTH_ACTIVE_SESSIONS_ENABLED and
      # absent in simple mode, so guard on respond_to?). Keeps the current Rodauth
      # session key. The user is logged in here, so the helper's except-current
      # path applies.
      if respond_to?(:remove_all_active_sessions_except_current)
        Onetime::ErrorHandler.safe_execute('revoke_rodauth_sessions_on_change', account_id: account_id) do
          remove_all_active_sessions_except_current
        end
      end

      # (2) Encrypted Redis session blobs — the real app auth gate
      # (BaseSessionAuthStrategy). Keep the current sid; revoke the rest.
      #
      # Deliberately NOT wrapped in Onetime::ErrorHandler.safe_execute (same
      # reasoning as after_reset_password in account.rb): that helper would swallow a
      # Redis-raise into routine :warn error-handler logging and return nil, so a
      # failed DELETE leaves the OTHER session blobs ALIVE while the change still
      # reports success — fail-OPEN for this remediation. We handle the raise EXPLICITLY: distinct error-level event +
      # Sentry re-capture so a non-revoking change alerts.
      #
      # RESIDUAL RISK, NOW BACKSTOPPED (#3810): revocation here is still
      # best-effort, but the durable idempotent retry exists — the after_commit
      # block below enqueues an async FULL sweep (untracked keyspace scan
      # included) after the change commits, and the credential watermark
      # (UpdatePasswordMetadata above) is the authoritative revocation boundary
      # regardless of what either deletion reaches.
      #
      # Fail SECURE (M-2): revocation MUST still run when external_id is absent.
      # A bare `next unless account[:external_id]` would silently skip the revoke
      # and leave OTHER live session blobs alive across the change. Fall back to
      # the account email — RevokeAllForCustomerExceptCurrent resolves it the same
      # way (Customer.load_by_extid_or_email). Only when neither identifier is
      # usable do we skip, and then LOUDLY so a non-revoking change is visible.
      custid = Auth::Config::Hooks::Account.resolve_custid(account)
      if custid.to_s.strip.empty?
        Auth::Logging.log_auth_event(
          :sessions_revoke_skipped_no_identity,
          level: :warn,
          account_id: account_id,
        )
      else
        # Durable follow-up (#3810): enqueue the async FULL sweep once the
        # change actually COMMITS, mirroring after_reset_password in account.rb (see the
        # after_commit rationale there — deferred to commit, skipped on
        # rollback, registered BEFORE the inline revoke so it enqueues even when
        # that revoke raises). except_session_id carries the PRE-rotation sid;
        # the rotated current session is protected by the worker honoring the
        # credential watermark, not by sid identity — protection that applies
        # only when the watermark stamp above was written. When it did
        # not, the sweep runs unguarded and may log the user out (fail-secure);
        # the :credential_watermark_stamp_FAILED event makes that attributable.
        db.after_commit do
          # MANDATORY internal rescue: an exception escaping an after_commit
          # block propagates out of the ALREADY-COMMITTED transaction and would
          # 500 a successful credential change. Broker failure degrades to a loud
          # log + Sentry capture instead.
          Onetime::Jobs::Publisher.enqueue_session_revocation_sweep(custid, except_session_id: current_sid)

          Auth::Logging.log_auth_event(
            :sessions_sweep_enqueued,
            level: :info,
            account_id: account_id,
          )
        rescue StandardError => ex
          Auth::Logging.log_auth_event(
            :sessions_sweep_enqueue_FAILED,
            level: :error,
            account_id: account_id,
            hook: hook,
            error: ex.message,
            security_warning: 'async session sweep not enqueued; untracked pre-change blobs rely on watermark validation + TTL',
          )

          if defined?(Sentry) && Sentry.initialized?
            Sentry.capture_exception(ex) do |scope|
              scope.set_level(:error)
              scope.set_tags(component: 'auth.session_revocation', hook: hook.to_s, finding: 'M-2')
              scope.set_context('session_revocation', { account_id: account_id })
            end
          end
        end

        begin
          # scan_untracked: false keeps the bounded keyspace SCAN out of Rodauth's
          # open change transaction; the guaranteed tracked kill still revokes every
          # OTHER post-sidecar session (see RevokeAllForCustomerExceptCurrent docs).
          # `custid:` is a genuine id-only entry point: this hook holds a Rodauth
          # account row (external_id/email), never a Customer record.
          result = Onetime::Operations::Sessions::RevokeAllForCustomerExceptCurrent.new(
            custid: custid,
            except_session_id: current_sid,
            scan_untracked: false,
          ).call

          Auth::Logging.log_auth_event(
            revoked_event,
            level: :info,
            account_id: account_id,
            blobs_deleted: result.blobs_deleted,
            kept_current: !current_sid.to_s.empty?,
            scan_capped: result.scan_capped,
          )
        rescue StandardError => ex
          # FAIL-OPEN, MADE LOUD: the credential change commits all the same, but the
          # OTHER encrypted Redis session blobs may STILL be live. Emit a distinct
          # error-level event and re-capture to Sentry so this alerts rather than
          # hiding in routine error-handler logging.
          Auth::Logging.log_auth_event(
            :sessions_revoke_FAILED,
            level: :error,
            account_id: account_id,
            hook: hook,
            error: ex.message,
            security_warning: 'credential change succeeded but other session blobs may still be live',
          )

          if defined?(Sentry) && Sentry.initialized?
            Sentry.capture_exception(ex) do |scope|
              scope.set_level(:error)
              scope.set_tags(component: 'auth.session_revocation', hook: hook.to_s, finding: 'M-2')
              scope.set_context('session_revocation', { account_id: account_id })
            end
          end
        end
      end

      # Rotate the session id + re-stamp the kept session (#3810). The two are
      # ordering-coupled, so both live inside the rotation block:
      #
      # ROTATION (session-fixation finding): a credential change is a privilege
      # boundary, so the sid that existed before the change must not remain
      # valid after it. Setting :renew makes Rack's commit path call
      # Onetime::Session::RackStore#delete_session (which DELETES the old sid's blob) and
      # re-persist the session data under a fresh sid — the same lever the
      # logout controller uses. write_session then re-creates the sidecar +
      # index entry for the NEW sid via TrackMetadata, so only the old sid's
      # metadata needs tidying here (the tidy_sidecars pattern from
      # RevokeAllForCustomerExceptCurrent).
      #
      # RE-STAMP (watermark survival): the credential watermark stamped above
      # (UpdatePasswordMetadata) rejects — via the auth-time `<=` check — any
      # session whose authenticated_at is at or before it, so the kept session
      # must be stamped to a value STRICTLY GREATER than the watermark or
      # validation kills it on its very next request. The re-stamp runs ONLY
      # after :renew has been requested, so a rotation that cannot happen fails
      # SECURE: the un-rotated pre-change sid keeps its stale authenticated_at
      # and the watermark (<=) retires it on its next request. Same string key
      # + clock as SyncSession#populate_session stamps at login.
      begin
        if request.env['rack.session.options']
          request.env['rack.session.options'][:renew] = true

          # The CSRF secrets stay behind with the old id. The response
          # carries a token for the new one.
          Onetime::Session::CsrfToken.drop!(session)

          # One Customer load drives both the watermark read and the stale-sid
          # index cleanup below. A blank custid (or a miss) yields nil, and the
          # `&.` chains degrade every use to a no-op — the same fail-secure
          # outcome the separate `custid` blank-guard gave, without the reload.
          rotation_customer = Onetime::Customer.load_by_extid_or_email(custid)

          # Strictly postdate the watermark UpdatePasswordMetadata just wrote.
          # [now, watermark + 1].max is > watermark under any clock relationship;
          # if the watermark cannot be resolved (0) fall back to now + 1 so the
          # "strictly greater than the real watermark" invariant still holds.
          watermark                   = rotation_customer&.last_password_update.to_i
          session['authenticated_at'] =
            watermark.positive? ? [Familia.now.to_i, watermark + 1].max : Familia.now.to_i + 1

          # The index entry stays until the store writes the new id: "revoke
          # all" finds the session through it (RackStore#write_session).
          Onetime::SessionMetadata.load(current_sid)&.destroy! unless current_sid.to_s.empty?
        else
          # rack.session.options absent → Rack's renew lever is unavailable, so
          # the sid cannot be rotated. Do NOT re-stamp: leaving the pre-change
          # sid's stale authenticated_at in place lets the watermark (<=) retire
          # it on its next request (fail SECURE). Log loudly so it is attributable.
          Auth::Logging.log_auth_event(
            :session_rotation_FAILED,
            level: :error,
            account_id: account_id,
            security_warning: 'rack.session.options missing; session id not rotated, watermark will retire old sid',
          )
        end
      rescue StandardError => ex
        # Rotation failure must never fail the credential change, but must never
        # be silent either: without rotation the pre-change sid stays live
        # (session fixation) until watermark validation or TTL retires it.
        Auth::Logging.log_auth_event(
          :session_rotation_FAILED,
          level: :error,
          account_id: account_id,
          error: ex.message,
          security_warning: 'credential change succeeded but the session id was not rotated',
        )
      end
    end
  end
end
