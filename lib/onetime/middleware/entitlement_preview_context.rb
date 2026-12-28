# lib/onetime/middleware/entitlement_preview_context.rb
#
# frozen_string_literal: true

require_relative '../admin_reach'
require_relative '../entitlement_preview'

module Onetime
  module Middleware
    # Entitlement Preview Context Middleware (ADR-020)
    #
    # Copies the session's entitlement-preview keys into a Fiber-local once
    # per request so the entitlement/limit chokepoints can consult the
    # preview without a session parameter. Consumers become preview-aware by
    # construction rather than by opt-in. The keys apply only while the
    # session's account is a colonel (see #colonel_session?).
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

          if [planid, grants_key, revokes_key].any? { |val| !val.to_s.empty? } && colonel_session?(session)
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
      # (keys and override sets), as a demotion ends an impersonation. A load
      # that raises says nothing about the role: the preview is not applied
      # to this request, the keys stay, and the request is served.
      #
      # On a request where the system roles are not in force
      # (Onetime::AdminReach) the preview is not applied and the keys stay.
      def colonel_session?(session)
        return false unless Onetime::AdminReach.system_roles_in_force?

        extid     = session['external_id'].to_s
        principal = extid.empty? ? nil : Onetime::Customer.find_by_extid(extid)
        return true if principal&.role?('colonel') && principal.mailbox_verified?

        Onetime::EntitlementPreview.clear_session!(session)
        OT.info '[entitlement_preview] preview ended: the session account is not a colonel', extid: extid
        false
      rescue StandardError => ex
        OT.le "[entitlement_preview] colonel check failed, preview not applied: #{ex.class}: #{ex.message}"
        false
      end
    end
  end
end
