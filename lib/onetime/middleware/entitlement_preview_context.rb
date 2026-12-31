# lib/onetime/middleware/entitlement_preview_context.rb
#
# frozen_string_literal: true

require 'digest'
require 'familia'
require 'rack/constants'

require_relative '../admin_reach'
require_relative '../entitlement_preview'
require_relative '../models/colonel_audit_event'

module Onetime
  module Middleware
    # Entitlement Preview Context Middleware (ADR-020)
    #
    # Copies the session's entitlement-preview keys into a Fiber-local once
    # per request so the entitlement/limit chokepoints can consult the
    # preview without a session parameter. Consumers become preview-aware by
    # construction rather than by opt-in. The keys apply only while the
    # session's account is a colonel (see #colonel_session?). When a preview
    # ends because the account is not a colonel, the middleware writes an
    # audit event. The event is best-effort: an ended preview can have no
    # event, or more than one (see #end_preview).
    #
    # Must be mounted after session middleware (reads env['rack.session']).
    #
    # ### Usage
    #
    # ```ruby
    # use Onetime::Middleware::EntitlementPreviewContext
    # ```
    #
    # The ensure-clear is sufficient because all response bodies are
    # serialized eagerly (JSON strings built in-handler). If a streaming or
    # lazy body ever consumes entitlements during server-side body iteration,
    # the clear must move to Rack::BodyProxy#on_close.
    class EntitlementPreviewContext
      # The preview ended because the session's account is not a colonel.
      # This middleware is the only emitter. The operator's own set and clear
      # are `entitlement_preview.set` and `entitlement_preview.clear`
      # (ColonelAPI::Logic::Colonel::SetEntitlementPreview). The three share
      # the `entitlement_preview` prefix that the audit reader filters on;
      # this one is in the operator trail (see #record_end).
      AUDIT_VERB_END = 'entitlement_preview.end'

      # Why the preview ended. Each value comes from the account that the
      # colonel check loaded, with no further read.
      ENDED_BY_NO_ACCOUNT         = 'no_account'         # the session names no account
      ENDED_BY_ACCOUNT_MISSING    = 'account_missing'    # the named account does not exist
      ENDED_BY_ROLE_REMOVED       = 'role_removed'       # the account does not have the colonel role
      ENDED_BY_MAILBOX_UNVERIFIED = 'mailbox_unverified' # a colonel, mailbox not verified

      # The claim on the end of a preview (see #claim_end?). The
      # time is in seconds: longer than requests that are in flight together
      # take, and short, so that the end of a later preview in the same
      # session is recorded too.
      END_CLAIM_PREFIX = 'entitlement_preview:end'
      END_CLAIM_TTL    = 60

      def initialize(app)
        @app = app
      end

      def call(env)
        # Defensive: state leaked by a previous request on this fiber must
        # not bleed into this one.
        Onetime::EntitlementPreview.clear

        session = env['rack.session']
        if session.respond_to?(:[])
          planid      = session[:entitlement_preview_planid]
          grants_key  = session[:entitlement_preview_grants_key]
          revokes_key = session[:entitlement_preview_revokes_key]

          if [planid, grants_key, revokes_key].any? { |val| !val.to_s.empty? } && colonel_session?(env, session)
            Onetime::EntitlementPreview.set(
              planid: planid,
              grants_key: grants_key,
              revokes_key: revokes_key,
            )
          end
        end

        @app.call(env)
      ensure
        Onetime::EntitlementPreview.clear
      end

      private

      # A preview is a colonel tool, so its keys apply only while the
      # session's account is a mailbox-verified colonel: the predicate of the
      # route that sets a preview (has_system_role?) and of the impersonation
      # overlay (Onetime::Session::Impersonation). Read on every request that
      # carries a preview key, and only then, so a demotion or an unverify
      # ends the preview on the next request and a request without a preview
      # pays no customer read.
      #
      # The account is loaded by extid only, as the session's identity is
      # (Onetime::Session::CustomerSessionEvaluator#resolve_customer).
      #
      # An account that is not a colonel ends the preview in the session too
      # (keys and override sets), as a demotion ends an impersonation, and
      # the middleware tries to record the end (see #end_preview). A load
      # that raises says nothing about the role: the preview is not applied
      # to this request, the keys stay, nothing is recorded, and the request
      # is served.
      #
      # On a request where the system roles are not in force
      # (Onetime::AdminReach) the preview is not applied, the keys stay and
      # nothing is recorded.
      def colonel_session?(env, session)
        return false unless Onetime::AdminReach.system_roles_in_force?

        extid     = session['external_id'].to_s
        principal = extid.empty? ? nil : Onetime::Customer.find_by_extid(extid)
        return true if principal&.role?('colonel') && principal.mailbox_verified?

        end_preview(env, session, extid, ended_by(extid, principal))
        false
      rescue StandardError => ex
        OT.le "[entitlement_preview] colonel check failed, preview not applied: #{ex.class}: #{ex.message}"
        false
      end

      def ended_by(extid, principal)
        return ENDED_BY_NO_ACCOUNT if extid.empty?
        return ENDED_BY_ACCOUNT_MISSING if principal.nil?
        return ENDED_BY_ROLE_REMOVED unless principal.role?('colonel')

        ENDED_BY_MAILBOX_UNVERIFIED
      end

      # Ends the preview in the session, then records the end.
      #
      # The keys go first, so a failed audit write cannot keep a preview
      # active. The event is best-effort. The middleware tries to write one
      # event for each ended preview, and this is not a guarantee:
      #
      # - The next request of the session has no preview key, does not come
      #   here, and writes nothing.
      # - Requests that are in flight together each have the keys. One of
      #   them takes the claim and writes the event (see #claim_end?).
      #
      # Two kinds of request leave the keys in the stored session, and
      # record nothing. A later request of the session can record the end.
      #
      # - The session cannot remove its keys. Each request gets an error
      #   line.
      # - The request is marked not to save the session (a probe path,
      #   Onetime::Middleware::SessionSkip). The preview is not applied, and
      #   the override sets are deleted.
      #
      # An ended preview can have no event:
      #
      # - The audit write fails (see #record_end). The request is still
      #   served, and no event is stored.
      # - The session sends only probe requests after the end.
      # - The session cannot remove its keys.
      # - A second preview with the same account and the same preview values
      #   ends while the claim of the first end lasts (see #claim_end?).
      #
      # An ended preview can have more than one event:
      #
      # - The event is written before the session is saved. If the stored
      #   session has the keys again later (the save failed, or a request
      #   that loaded the session earlier saved it afterwards), a request
      #   after the time of the claim records the end again.
      # - The claim gets a datastore error. Requests that are in flight
      #   together can then each write an event.
      def end_preview(env, session, extid, ended_by)
        preview = Onetime::EntitlementPreview::SESSION_MARKER_KEYS.to_h { |key| [key, session[key].to_s] }
        Onetime::EntitlementPreview.clear_session!(session)

        if preview_keys?(session)
          OT.le '[entitlement_preview] preview keys stay in the session, end not recorded', extid: extid
        elsif session_skipped?(env)
          OT.info '[entitlement_preview] preview not applied: the session account is not a colonel. ' \
                  'This request does not save the session, end not recorded',
            extid: extid,
            ended_by: ended_by
        else
          OT.info '[entitlement_preview] preview ended: the session account is not a colonel',
            extid: extid,
            ended_by: ended_by
          record_end(extid, preview, ended_by)
        end
      end

      def preview_keys?(session)
        Onetime::EntitlementPreview::SESSION_MARKER_KEYS.any? { |key| !session[key].to_s.empty? }
      end

      # True when the request is marked not to save its session (the :skip
      # option of rack-session). Read-only: never sets :skip.
      def session_skipped?(env)
        options = env[Rack::RACK_SESSION_OPTIONS]
        options.respond_to?(:[]) && options[:skip] == true
      end

      # Writes the event to the operator trail of the colonel audit log
      # (ColonelAuditEvent.record), next to the `entitlement_preview.set` and
      # `entitlement_preview.clear` events that share its verb prefix. The
      # request that ends a preview comes from an account that is not an
      # operator, which the operator trail otherwise does not take (the
      # write-frequency invariant on Onetime::ColonelAuditEvent). Three
      # things limit how frequently the event is written:
      #
      # - Only a colonel can start a preview
      #   (ColonelAPI::Logic::Colonel::SetEntitlementPreview), so the event
      #   needs a session in which a colonel started one.
      # - The end removes the preview keys from the session. After the
      #   request saves the session, the next request does not come here.
      # - A request tries to set the end claim below before it writes. For
      #   END_CLAIM_TTL seconds, a request for the same account and the same
      #   preview values that finds the claim set does not write.
      #
      # This is a limit on the rate. It is not one write for each preview:
      # #end_preview lists the cases with more than one event.
      #
      # The account is actor and target, as in the set event. The detail is
      # the plan id and the reason: no session identifier, no key name of an
      # override set (the name contains the session's id), no email address.
      #
      # A session that names no account gets the log line only. An event
      # with no actor and no target does not tell an operator whose preview
      # ended, and the session's identifier does not go into an event.
      #
      # The write is fail-open: the preview is already ended, and an audit
      # failure must not stop the request. A failed write leaves no stored
      # event.
      def record_end(extid, preview, ended_by)
        return if extid.empty?
        return unless claim_end?(extid, preview)

        planid = preview[:entitlement_preview_planid]
        Onetime::ColonelAuditEvent.record(
          actor: extid,
          verb: AUDIT_VERB_END,
          target: extid,
          result: :success,
          detail: { planid: planid.empty? ? nil : planid, ended_by: ended_by },
        )
      rescue StandardError => ex
        OT.le "[entitlement_preview] end audit failed: #{ex.class}: #{ex.message}"
      end

      # True when this request can record the end of the preview.
      #
      # The claim is one atomic SET NX on a key made from the account and the
      # three session values of the preview. The first request gets it, and a
      # request that comes while the claim lasts (END_CLAIM_TTL) does not.
      # The names of the override sets contain the session's id, so each
      # session of an account has its own claim. A preview with a plan id
      # only has one claim for the account and the plan. The key is a digest:
      # the session's id is not in its name.
      #
      # Only a refused SET NX stops the event. A datastore error is not a
      # refusal: the end is recorded, and requests that are in flight
      # together can then each record it.
      def claim_end?(extid, preview)
        parts  = [extid, *preview.values]
        digest = Digest::SHA256.hexdigest(parts.map { |part| "#{part.bytesize}:#{part}" }.join('|'))

        Familia.dbclient.set("#{END_CLAIM_PREFIX}:#{digest}", '1', nx: true, ex: END_CLAIM_TTL) != false
      rescue StandardError => ex
        OT.le "[entitlement_preview] end claim failed, end recorded without it: #{ex.class}: #{ex.message}"
        true
      end
    end
  end
end
