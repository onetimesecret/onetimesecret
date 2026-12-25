# apps/internal/acme/application.rb
#
# frozen_string_literal: true

#
# Internal ACME Application
#
# Provides endpoints for Caddy's on-demand TLS feature to validate
# custom domains before issuing certificates.
#
# Security: This app MUST only respond to direct requests from the local
# Caddy process (loopback peer, no forwarding headers) to prevent
# unauthorized domain validation checks. See LocalhostOnly.
#
# Caddy Configuration:
#   on_demand_tls {
#     permission http http://127.0.0.1:12020/api/internal/acme/ask
#   }
#
# When Caddy receives a TLS request for a domain, it will call this endpoint
# with ?domain=example.com to check if the domain is allowed.
#
# Response Codes:
#   200 - Domain is allowed (verified in CustomDomain database)
#   400 - Bad request (missing domain parameter)
#   401 - Unauthorized (not a direct local call - security violation)
#   403 - Forbidden (domain not verified or not found)
#
# POST /events records certificate events Caddy reports; see EventsHandler.
#

require 'otto'
require 'onetime/application'
require 'onetime/middleware'

module Internal
  module ACME
    # Handler for ACME domain validation endpoint
    class AskHandler
      def self.call(req, res)
        domain = req.params['domain']

        if domain.to_s.empty?
          OT.ld '[Internal::ACME] Missing domain parameter'
          res.status          = 400
          res['content-type'] = 'text/plain'
          res.body            = ['Bad Request - domain parameter required']
          return
        end

        # Always verify domain ownership. The check_verification parameter
        # was removed from the HTTP interface to prevent any local process
        # from bypassing DNS verification via query string.
        reason = Application.refusal_reason(domain)
        status = reason ? 403 : 200

        OT.info "[Internal::ACME] Domain check: #{RefusalLog.loggable(domain)} -> #{status}"
        RefusalLog.record(domain, reason) if reason

        res.status          = status
        res['content-type'] = 'text/plain'
        res.body            = [reason ? 'Forbidden' : 'OK']
      end
    end

    # Warning-level log of permission refusals, with the name Caddy asked
    # about and why it was refused, so a 403 in the request log can be
    # traced to a name. The request log has no query string, and the
    # per-request line above is at info, below the level production and
    # staging log at.
    #
    # Caddy asks on every TLS handshake for a name it has no certificate
    # for, so a scan of random names (or one busy unverified domain) is a
    # burst of refusals. In each process and WINDOW seconds:
    #
    # - a name is written once for each reason it is refused with, so one
    #   busy name takes one line;
    # - at most LIMIT lines are written for names that are no custom domain
    #   (reason "unknown", which is all a scan of random names produces),
    #   and at most LIMIT more for every other reason, so a scan leaves the
    #   lines for refused custom domains alone.
    #
    # The rest are counted, and the count is written in one line with the
    # first refusal after the window closes (none is written if no refusal
    # follows). Refusals that are not written at warn are still logged at
    # debug.
    module RefusalLog
      LIMIT  = 20
      WINDOW = 60

      # Longest name logged; DNS names are at most 253 characters.
      MAX_NAME_LENGTH = 253

      # The reason for a name that is no custom domain (see
      # Application.refusal_reason). It has its own LIMIT.
      UNKNOWN = 'unknown'

      @mutex        = Mutex.new
      @window_start = 0
      @logged       = Hash.new(0) # lines written this window, by budget
      @written      = Set.new     # [name, reason] written this window
      @suppressed   = 0

      class << self
        # @param domain [String] the name Caddy asked about (untrusted)
        # @param reason [String] see Application.refusal_reason
        # @return [void]
        def record(domain, reason)
          name           = loggable(domain)
          line           = "[Internal::ACME] Refused certificate permission for #{name}: #{reason}"
          summary, write = admit(name, reason)
          OT.lw summary if summary
          write ? OT.lw(line) : OT.ld(line)
        end

        # The name as given in the TLS handshake (SNI), so untrusted: one
        # line, printable, bounded.
        def loggable(domain)
          text = domain.to_s.encode('UTF-8', invalid: :replace, undef: :replace, replace: '?')
          text = text.gsub(/[[:cntrl:]\p{Cf}\s]+/, '?')
          text.length > MAX_NAME_LENGTH ? "#{text[0, MAX_NAME_LENGTH]}…" : text
        end

        # Forgets the current window (specs).
        def reset!
          @mutex.synchronize do
            @window_start = 0
            @logged.clear
            @written.clear
            @suppressed   = 0
          end
        end

        private

        # @written only takes a pair that is being written, so it never
        # has more entries than the two budgets allow (2 * LIMIT), each a
        # name of at most MAX_NAME_LENGTH characters.
        #
        # @param name [String] the name as logged (see loggable)
        # @param reason [String]
        # @return [Array(String, nil), Boolean] a summary of the refusals
        #   suppressed in the window that just closed, if any; whether this
        #   refusal may be written
        def admit(name, reason)
          now    = Familia.now.to_i
          budget = reason == UNKNOWN ? :unknown : :other
          pair   = [name.downcase, reason]
          @mutex.synchronize do
            summary = nil
            if now - @window_start >= WINDOW
              if @suppressed.positive?
                summary = "[Internal::ACME] #{@suppressed} further certificate permission " \
                          "refusal(s) not logged in the previous #{WINDOW}s"
              end
              @window_start = now
              @logged.clear
              @written.clear
              @suppressed   = 0
            end

            if !@written.include?(pair) && @logged[budget] < LIMIT
              @logged[budget] += 1
              @written << pair
              [summary, true]
            else
              @suppressed += 1
              [summary, false]
            end
          end
        end
      end
    end

    # Handler for certificate events forwarded from Caddy.
    #
    # Caddy emits `cert_failed` when an issuance or renewal attempt fails and
    # `cert_obtained` when one succeeds. The web hosts' Caddy forwards both
    # here as a form POST (README, "Certificate events"), and the handler
    # records them on the domain (CustomDomain::CertificateIssuance), where
    # the dashboard and the colonel console read them. Behind the same
    # LocalhostOnly gate as the permission endpoint.
    #
    # Parameters: event, domain ({event.data.identifier}), error
    # ({event.data.error}), issuers ({event.data.issuers}), renewal
    # ({event.data.renewal}), at ({event.time_unix}, milliseconds).
    #
    # Response codes:
    #   204 - recorded, or ignored because the name is not a custom domain
    #         (Caddy also reports the install's own site names; answering
    #         them with an error would make Caddy log every renewal of
    #         those as a failed handler)
    #   400 - missing domain, or an event other than the two above
    #   500 - the datastore failed; the event is lost
    class EventsHandler
      EVENTS = %w[cert_failed cert_obtained].freeze

      # How far Caddy's event time may lie from the app's clock before the
      # app's own clock is used instead, in milliseconds.
      MAX_EVENT_AGE  = 86_400_000
      MAX_CLOCK_SKEW = 300_000

      def self.call(req, res)
        event  = req.params['event'].to_s
        domain = req.params['domain'].to_s.strip

        unless EVENTS.include?(event) && !domain.empty?
          OT.ld "[Internal::ACME] Ignored certificate event #{event.inspect} for #{domain.inspect}"
          return respond(res, 400, 'Bad Request - event and domain required')
        end

        # record_for_display_domain, not load_by_display_domain: the latter
        # answers nil on a datastore error, which would read as "not a
        # custom domain" and drop the event without a trace.
        custom_domain = Onetime::CustomDomain.record_for_display_domain(domain)
        if custom_domain.nil?
          OT.ld "[Internal::ACME] Certificate event #{event} for #{domain.inspect}: not a custom domain"
          return respond(res, 204, nil)
        end

        record(custom_domain, event, req.params)
        respond(res, 204, nil)
      rescue StandardError => ex
        OT.le "[Internal::ACME] Error recording certificate event for #{domain.inspect}: #{ex.class}: #{ex.message}"
        respond(res, 500, 'Internal Server Error')
      end

      def self.record(custom_domain, event, params)
        renewal = params['renewal'].to_s == 'true'
        at_ms   = event_time(params['at'])
        if event == 'cert_failed'
          error = Onetime::CustomDomain.normalize_certificate_error(params['error'])
          # The raw error: the CA is named at its end, which the stored
          # (bounded) text can cut off.
          if Onetime::CustomDomain.certificate_test_ca_retry?(params['error'], params['issuers'])
            # The configured CA's own failure was recorded already; see
            # CertificateIssuance.certificate_test_ca_retry?.
            OT.lw '[Internal::ACME] Certificate retry on the test CA failed for ' \
                  "#{custom_domain.display_domain} (not counted): #{error}"
            return
          end

          custom_domain.record_certificate_failure!(
            error: error, renewal: renewal, issuers: params['issuers'], at_ms: at_ms,
          )
          OT.le "[Internal::ACME] Certificate #{renewal ? 'renewal' : 'issuance'} failed for " \
                "#{custom_domain.display_domain} (issuers #{params['issuers']}): #{error}"
        else
          custom_domain.record_certificate_obtained!(at_ms: at_ms)
          OT.info "[Internal::ACME] Certificate #{renewal ? 'renewed' : 'obtained'} for #{custom_domain.display_domain}"
        end
      end

      # Caddy's event time in epoch milliseconds when it is plausible, else
      # now. Kept to the millisecond: events from different web hosts within
      # one second must still order. Using it keeps a late-delivered event
      # from overriding a newer one.
      def self.event_time(millis)
        now = (Familia.now.to_f * 1000).to_i
        return now unless millis.to_s.match?(/\A\d{1,16}\z/)

        at = millis.to_i
        at.between?(now - MAX_EVENT_AGE, now + MAX_CLOCK_SKEW) ? at : now
      end

      def self.respond(res, status, text)
        res.status = status
        if text
          res['content-type'] = 'text/plain'
          res.body            = [text]
        else
          res.body = []
        end
      end
      private_class_method :record, :event_time, :respond
    end

    # Middleware that admits only a direct local call.
    #
    # Defined at module level (not inside Application) so it is available
    # for the class-level `use` directive when Application is parsed.
    #
    # The endpoint's only legitimate caller is Caddy's on-demand TLS
    # permission check, a plain HTTP GET from the Caddy process over the
    # loopback interface. Two things must both hold:
    #
    # 1. The TCP peer is loopback. This is the RAW socket peer, not the
    #    client address resolved from forwarded headers: IPPrivacyMiddleware
    #    runs outermost and may already have rewritten REMOTE_ADDR, so its
    #    verdict on the original peer (env['otto.peer_loopback']) is read
    #    first. Resolving first would let a trusted proxy's forwarded
    #    address, or a private address chain, pass as localhost.
    #
    # 2. The request carries no forwarding headers. Caddy's permission
    #    request sends none, while a request relayed by a reverse proxy
    #    does (X-Forwarded-For, X-Real-IP, Forwarded, X-Forwarded-Host and
    #    the rest of Otto::Utils::RELAY_MARKER_HEADERS). This is what keeps
    #    the endpoint closed when the main process is mounted behind a
    #    proxy that reaches it over loopback: every proxied request has a
    #    loopback peer, but it also carries a forwarding header.
    #    IPPrivacyMiddleware may delete some of those headers before this
    #    middleware runs, so its pre-scrub record (env['otto.peer_relayed'])
    #    is read first.
    #
    # Both records are honored only when they are real booleans; otherwise
    # the check falls back to REMOTE_ADDR. The live headers are always
    # scanned as well, so a recorded "not relayed" never outweighs a
    # forwarding header that is still present. Every Base app (mounted or
    # standalone config.ru) runs IPPrivacyMiddleware first, so the fallback
    # is reached only when the class is used outside Base, as in specs.
    # The rule follows Otto::CaddyTLS::LocalhostGuard, is stricter on the
    # live scan, and shares its Otto::Utils helpers.
    #
    # The header check sees only proxies that add a header: a TCP-level
    # forwarder on loopback adds none. Isolation still comes from running
    # the standalone app on loopback or blocking /api/internal/acme at the
    # proxy (README Security section, etc/examples/Caddyfile-example).
    class LocalhostOnly
      def initialize(app)
        @app = app
      end

      def call(env)
        unless self.class.direct_local_call?(env)
          OT.le "[Internal::ACME] Unauthorized access attempt from #{env['REMOTE_ADDR']}"
          return [401, { 'content-type' => 'text/plain' }, ['Unauthorized - localhost only']]
        end

        @app.call(env)
      end

      # Headers that a relaying proxy or CDN may add and Caddy's permission
      # request never sends: otto's relay markers, the vendor client-address
      # headers and Via.
      RELAY_HEADERS = (
        Otto::Utils::RELAY_MARKER_HEADERS +
        Otto::Utils::VENDOR_CLIENT_ADDRESS_HEADERS +
        %w[HTTP_VIA]
      ).uniq.freeze

      class << self
        # @param env [Hash] Rack environment
        # @return [Boolean] true for a loopback peer that sent no forwarding header
        def direct_local_call?(env)
          loopback_peer?(env) && !relayed?(env)
        end

        private

        def loopback_peer?(env)
          recorded = env['otto.peer_loopback']
          return recorded if [true, false].include?(recorded)

          Otto::Utils.loopback_address?(env['REMOTE_ADDR'])
        end

        def relayed?(env)
          recorded = env['otto.peer_relayed']
          # A recorded "not relayed" is still checked against the live
          # headers: a header present now was present before any scrub.
          return true if recorded == true

          RELAY_HEADERS.any? { |header| !env[header].to_s.strip.empty? }
        end
      end
    end

    # Simple Rack application for ACME domain validation
    #
    # Design Principles (Microservices Pattern):
    #
    # - No shared configuration: This app intentionally uses Rack::CommonLogger
    #   instead of the main application's RequestLogger. It does not depend on
    #   Onetime.logging_conf to remain self-contained and independent.
    #
    # - Self-contained: All logging decisions are made within this module.
    #   Not coupled to main application's logging infrastructure, allowing
    #   this service to be extracted or deployed independently if needed.
    #
    # - Single responsibility: Validates domains for Caddy's on-demand TLS.
    #   Extremely low traffic (only Caddy calls it), simple logging is sufficient.
    #   Application-level logging happens in the handler for domain validation results.
    #
    class Application < Onetime::Application::Base
      @uri_prefix = '/api/internal/acme'

      # Loopback-only service: declares intent and resolves to no extra
      # registry components.
      middleware_profile :internal

      # Security: admit only a direct local call (loopback peer, no
      # forwarding headers). Runs after the universal MiddlewareStack, whose
      # IPPrivacyMiddleware records the raw peer and relay verdicts this
      # middleware reads; see LocalhostOnly.
      use LocalhostOnly

      # Only load when ACME endpoint is explicitly enabled in config
      def self.should_skip_loading?
        OT.conf&.get('features.domains.acme.enabled', nil).to_s != 'true'
      end

      warmup do
        # Preload CustomDomain model for ACME validation
        # This prevents lazy loading during Caddy's on-demand TLS requests
        require 'onetime/models'
      end

      protected

      def build_router
        routes_path = File.join(__dir__, 'routes.txt')
        Otto.new(routes_path)
      end

      class << self
        def domain_allowed?(domain, check_verification: true)
          return refusal_reason(domain).nil? if check_verification

          # Only used from specs and the console: existence alone.
          !Onetime::CustomDomain.load_by_display_domain(domain).nil?
        rescue StandardError => ex
          OT.le "[Internal::ACME] Error checking domain #{RefusalLog.loggable(domain)}: #{ex.message}"
          false
        end

        # Why Caddy may not obtain a certificate for this name, or nil when
        # it may.
        #
        # IMPORTANT: Only allow domains that have been verified via DNS TXT
        # record. This proves the customer actually owns the domain before
        # Caddy issues a cert. The ACME HTTP challenge (handled by Caddy) is
        # separate from DNS ownership proof. serving_authorized? also refuses
        # a record with no organization, which is never served, whatever its
        # verified flag says.
        #
        # @param domain [String]
        # @return [String, nil] unknown (no custom domain by that name),
        #   no_organization, unverified (ownership not proven), no_challenge
        #   (no TXT challenge generated), not_resolving, or "error (<class>)"
        #   when the lookup raised (the datastore failed). The error is
        #   logged here at debug only: Caddy asks on every handshake, so an
        #   outage would log one error per request. RefusalLog writes the
        #   reason, with the class, under its rate limit.
        def refusal_reason(domain)
          custom_domain = Onetime::CustomDomain.record_for_display_domain(domain)
          return 'unknown' if custom_domain.nil?

          unless custom_domain.serving_authorized?
            return custom_domain.org_id.to_s.empty? ? 'no_organization' : 'unverified'
          end
          return nil if custom_domain.ready?

          case custom_domain.verification_state
          when :unverified then 'no_challenge'
          when :pending then 'not_resolving'
          else 'unverified'
          end
        rescue StandardError => ex
          OT.ld "[Internal::ACME] Error checking domain #{RefusalLog.loggable(domain)}: " \
                "#{ex.class}: #{ex.message}"
          "error (#{ex.class})"
        end
      end
    end
  end
end
