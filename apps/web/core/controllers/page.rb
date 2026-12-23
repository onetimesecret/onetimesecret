# apps/web/core/controllers/page.rb
#
# frozen_string_literal: true

require 'ipaddr'
require 'uri'
require 'onetime/application/authorization_policies'
require 'onetime/application/error_correlation'

require_relative 'base'

module Core
  module Controllers
    class Page
      include Controllers::Base
      include Onetime::Application::AuthorizationPolicies

      # ADR-046 step 7. `retry_after` reaches the client as the Retry-After
      # header through Onetime::Middleware::RetryAfterHeader.
      SNAPSHOT_ORDERING_UNAVAILABLE = {
        error: 'Snapshot ordering unavailable',
        error_type: 'SnapshotOrderingUnavailable',
        retry_after: 5,
      }.freeze

      # GET /colonel and /colonel/* (role=colonel).
      #
      # Serves the rebuilt Colonel admin console shell (its own isolated
      # `admin.ts` Vite entry). Since the cutover
      # (docs/specs/colonel-ui/50-cutover-hardening.md) this is unconditional:
      # the admin console is the sole admin frontend and the legacy colonel SPA
      # has been retired. Reuses this core Page controller rather than a second
      # Rack app (D2).
      #
      # role=colonel on the route reads the role alone. The role is in force
      # only with mailbox proof (has_system_role?), which is what every
      # /api/colonel endpoint checks, so the page asks for the same. A console
      # served without it cannot work: the API refuses its requests, and its
      # route guard (handleColonelRequirement) sends the person to the home
      # page with no reason. The 403 names the command that fixes the account.
      #
      # @raise [Onetime::Forbidden] (403) for a colonel without mailbox proof
      def colonel
        verify_one_of_roles!(colonel: true)

        # Keep parity with Base#index: the view layer serializes homepage_mode.
        req.env['onetime.homepage_mode'] = determine_homepage_mode

        view     = Core::Views::AdminPoint.new(req)
        res.body = view.render
      end

      # /imagine/b79b17281be7264f778c/logo.png
      def imagine
        logic = DomainsAPI::Logic::Domains::GetImage.new(strategy_result, req.params, locale)
        logic.raise_concerns
        logic.process

        res['content-type']            = logic.content_type
        res['content-length']          = logic.content_length
        res['x-content-type-options']  = 'nosniff'
        res['content-security-policy'] = "default-src 'none'; sandbox"
        res.write(logic.image_data)
        res.finish
      end

      def bootstrap_me
        # Guard the debug payload behind OT.debug? — Ruby always evaluates
        # method arguments, so an ungated call would run the full
        # Onetime::Session::CustomerSessionEvaluator (customer load + active-session gate) on
        # every request via `authenticated?`, even when the logger is silenced.
        if OT.debug?
          rack_session = req.env['rack.session']
          session_logger.debug 'Exporting bootstrap state',
            {
              session_class: rack_session.class.name,
              authenticated: rack_session['authenticated'] == true,
              has_external_id: !rack_session['external_id'].nil?,
              authenticated_check: authenticated?,
              request_id: req.env['HTTP_X_REQUEST_ID'],
            }
        end

        # Simplified: BaseView now extracts everything from req
        view                         = Core::Views::BootstrapMe.new(req)
        data                         = view.serialized_data
        log_bootstrap_verification
        res.headers['content-type']  = 'application/json; charset=utf-8'
        # On the 503 as well: a stored failure replayed later would read as a
        # fresh one (ADR-046, "Response caching").
        res.headers['cache-control'] = 'private, no-store'

        if snapshot_unordered?(data)
          res.status = 503
          res.body   = Onetime::Application::ErrorCorrelation.apply(
            SNAPSHOT_ORDERING_UNAVAILABLE.dup, req.env
          ).to_json
          return
        end

        res.body = data.to_json
      end

      # GET /feedback
      #
      # The feedback page was removed (!5028), but links to it remain in the
      # wild: bookmarks, older emails, the marketing site, third-party pages.
      # When the operator configured a contact page (CONTACT_URL) and the
      # request is on the canonical domain, send those visitors there with a
      # temporary redirect. Everything else is Not Found, as for any unknown
      # path: no CONTACT_URL, a value that is not an http(s) URL or a
      # site-relative path, a value that points back at /feedback, and every
      # non-canonical host. A custom domain
      # never redirects, so its visitors are not sent to the operator's
      # support desk.
      def feedback_redirect
        target = feedback_redirect_target
        return not_found_response('') if target.nil?

        # The target follows configuration, so nothing may pin an old one.
        res['cache-control'] = 'no-store'
        res.redirect(target, 302)
      end

      def robots_txt
        # Simplified: BaseView now extracts everything from req
        view                        = Core::Views::RobotsTxt.new(req)
        res.headers['content-type'] = 'text/plain'
        res.body                    = view.render
      end

      def webmanifest
        logic = Core::Logic::Page::GetWebmanifest.new(strategy_result, req.params, locale)
        logic.raise_concerns
        logic.process

        res['content-type']  = logic.content_type
        # Shorter TTL than the static pack: this manifest is brand-aware (it
        # overlays BRAND_PRODUCT_NAME / BRAND_PRIMARY_COLOR at request time), so
        # cap caching at 1h to bound how long an env-config change can be stale
        # in CDNs/browsers. Manifests are fetched infrequently, so this is cheap.
        res['cache-control'] = 'public, max-age=3600' # 1 hour
        res.write(logic.manifest_json)
        res.finish
      end

      def favicon
        logic = Core::Logic::Page::GetFavicon.new(strategy_result, req.params, locale)
        logic.raise_concerns
        logic.process

        if logic.redirect_url
          res['cache-control'] = 'public, max-age=86400'
          res.redirect(logic.redirect_url, 302)
        else
          res['content-type']            = logic.content_type
          res['content-length']          = logic.content_length
          res['x-content-type-options']  = 'nosniff'
          res['content-security-policy'] = "default-src 'none'; sandbox"
          res['cache-control']           = 'public, max-age=86400' # Cache for 1 day
          res.write(logic.icon_data)
          res.finish
        end
      end

      private

      # Where GET /feedback redirects, or nil for Not Found.
      #
      # Requires positive evidence of the canonical domain: a custom domain,
      # a subdomain, an unplaceable host and a missing strategy all get nil.
      #
      # The contact URL must be an http(s) URL or a site-relative path, with
      # no whitespace, control character or backslash anywhere in it
      # (browsers read "/\host" like "//host"). Absolute targets also need
      # a hostname. A target that is this route again would loop.
      #
      # @return [String, nil]
      def feedback_redirect_target
        return nil unless feedback_canonical_request?

        url = Onetime::Config.site_contact_url.to_s
        return nil if url.match?(/[\s\\[:cntrl:]]/)
        return nil unless url.match?(%r{\Ahttps?://.+\z}i) || url.match?(%r{\A/(?!/)})
        return nil if unusable_feedback_target?(url)

        url
      end

      def feedback_canonical_request?
        env = req.env
        return false unless env['onetime.domain_strategy'] == :canonical
        return true if Onetime::Runtime.features.domains?

        # With domains disabled, DomainStrategy uses the configured display
        # authority as a fallback for every request.
        canonical = env['onetime.display_domain']
        detected  = env[Rack::DetectHost.result_field_name]
        parser    = Onetime::Utils::DomainParser
        return parser.hostname_matches?(canonical, detected) if detected

        # DetectHost excludes localhost and IP literals. For those hosts,
        # check the direct authority only when a trusted proxy did not send
        # an unresolved forwarded host. The middleware already removed it.
        host = parser.extract_hostname(canonical)
        return false unless Rack::DetectHost::INVALID_HOSTS.include?(host) || Rack::DetectHost.valid_ip?(host)

        stripped  = env[Onetime::Middleware::StripForwardedHost::STRIPPED_HEADERS]
        forwarded = Array(stripped).include?(Onetime::Middleware::StripForwardedHost::X_FORWARDED_HOST)
        return false if forwarded && Rack::DetectHost.from_trusted_proxy?(env)

        received = feedback_authority(env['HTTP_HOST'].to_s)
        received && received == feedback_authority(canonical)
      end

      def feedback_authority(authority)
        return unless authority.match?(/\A(?:\[[0-9a-f:.]+\]|[a-z0-9.-]+)(?::[0-9]+)?\z/i)

        # The request scheme supplies the default when the browser omits
        # its port. URI also parses an explicit port as a number.
        uri = URI.parse("#{req.scheme}://#{authority}")
        [feedback_hostname_key(uri.hostname), uri.port]
      rescue URI::Error
        nil
      end

      def feedback_hostname_key(host)
        name = host.to_s.downcase
        return name unless name.include?(':')

        IPAddr.new(name.delete_prefix('[').delete_suffix(']')).to_s
      rescue IPAddr::InvalidAddressError
        name
      end

      # True when +url+ cannot be parsed as a destination or would bring
      # the browser back to this route.
      #
      # The comparison is on the destination a browser resolves, not on the
      # text: the path is percent-decoded, its dot segments are resolved and
      # a trailing slash is dropped, as Otto matches it. So "/feedback#top",
      # "/%66eedback", "/help/../feedback" and "/help/%2e%2e/feedback" all
      # count. Onetime::Config.site_contact_url drops a plain "/feedback"
      # before this is reached.
      #
      # Only this installation can loop: a site-relative path, or an absolute
      # URL on the request's host or one of the canonical hosts. An absolute
      # URL elsewhere is someone else's page, "/feedback" included.
      #
      # @param url [String]
      # @return [Boolean]
      def unusable_feedback_target?(url)
        uri  = URI.parse(url)
        host = uri.hostname
        return true if uri.absolute? && host.to_s.empty?
        return false if host && !this_installation_host?(host)

        path = URI.decode_uri_component(uri.path.to_s)
        File.expand_path(path, '/').casecmp?('/feedback')
      rescue URI::InvalidURIError, ArgumentError
        true
      end

      # True when +host+ is the host this request came in on (already
      # classified canonical) or any canonical host of the installation,
      # with or without a leading "www.".
      #
      # @param host [String]
      # @return [Boolean]
      def this_installation_host?(host)
        bare   = ->(name) { feedback_hostname_key(name).delete_prefix('www.') }
        target = bare.call(host)

        return true if target == bare.call(req.host)

        Onetime::Utils::CanonicalHosts.normalized_hosts.any? { |known| bare.call(known) == target }
      end

      # What verifying the session cost this poll, for the #4463 rollout
      # review (#4455): the queries and writes Onetime::Session::ActiveSessionGate issued
      # against the active-session table, and whether the route was passive.
      # A passive poll of a live session reads `queries: 1, writes: 0`; a
      # write here means an expired row was removed, which is the one write a
      # poll is meant to make.
      #
      # One line per poll that carried a session claim. A visitor with no
      # session is skipped: it is most of the traffic and verifies nothing.
      # The join is the request id; the line carries no session identifier.
      def log_bootstrap_verification
        verdict = req.env[Onetime::Session::CustomerSessionEvaluator::ENV_KEY]
        return if verdict.nil? || verdict.anonymous?

        stats = req.env[Onetime::Session::ActiveSessionGate::STATS_ENV_KEY] || {}
        session_logger.info 'Bootstrap verification',
          {
            passive: Onetime::Session::Activity.passive?(req.env),
            verdict: verdict.status,
            reason: verdict.reason,
            active_session_queries: stats.fetch(:queries, 0),
            active_session_writes: stats.fetch(:writes, 0),
            request_id: req.env['HTTP_X_REQUEST_ID'],
          }
      rescue StandardError
        nil
      end

      # A snapshot that reports a session must carry the ordering pair
      # (ADR-046): the server never labels an unversioned payload as ordered,
      # and never hands an ordered tab a session snapshot it cannot place. The
      # client treats the 503 as a failed refresh and keeps its last accepted
      # state.
      #
      # A snapshot that reports NO session is served as it is, pair or not.
      # Session expiry, revocation and logout reach the tab that way, and an
      # ordering outage must never be able to withhold them.
      def snapshot_unordered?(data)
        reports_session = data['authenticated'] == true || data['awaiting_mfa'] == true
        reports_session && data['snapshot_version'].nil?
      end
    end
  end
end
