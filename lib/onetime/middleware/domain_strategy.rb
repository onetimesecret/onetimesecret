# lib/onetime/middleware/domain_strategy.rb
#
# frozen_string_literal: true

require 'ipaddr'
require 'public_suffix'
require_relative '../logger_methods'

module Onetime
  module Middleware
    # DomainStrategy Middleware
    #
    # Classifies incoming request domains and determines the appropriate routing strategy.
    #
    # Instantiated once per Rack application in the modular monolith. Multiple instances
    # share class-level configuration while maintaining isolated request processing.
    #
    # @example Domain Classification
    #   example.com        #=> :canonical (configured primary domain)
    #   www.example.com    #=> :canonical (www variant of primary)
    #   api.example.com    #=> :subdomain (subdomain of primary)
    #   partner.com        #=> :custom (registered and served, see below)
    #   pending.com        #=> :unverified (registered, not served: 404)
    #   invalid.tld        #=> :invalid (malformed or unrecognized)
    #
    # ## :unverified — a registration that is not served
    #
    # A host with a CustomDomain record classifies :custom only when
    # Onetime::CustomDomain#served_as_tenant? is true: the record has an
    # organization and, under a validation strategy that proves ownership
    # (approximated, caddy_on_demand), its ownership is verified or held by a
    # colonel override. Under passthrough, registration is the basis
    # (ADR-049). features.domains.serve_unverified=true serves every
    # registered record that has an organization. Any other found record
    # classifies :unverified.
    #
    # `call` answers :unverified itself: 404, a fixed plain-text body and
    # `cache-control: no-store`, without calling the application below and
    # without writing any onetime.* env key or O-* response header. Nothing
    # downstream ever reads :unverified on a served request, and the response
    # does not name the classification. It logs one info line in the HTTP
    # category with the host and the reason (CustomDomain#unserved_reason:
    # unverified or orphan), since the request logger below never sees the
    # request. Off the middleware path (classify! from
    # Onetime::Session::Surface) it maps to no surface.
    #
    # @note Adds to Rack environment (not on an :unverified answer):
    #   - env['onetime.display_domain']  : Normalized domain for display
    #   - env['onetime.domain_strategy'] : Classification symbol (:canonical, :subdomain, :custom, :invalid)
    #   - env['onetime.custom_domain']   : Resolved CustomDomain instance (:custom only)
    #   - env['onetime.custom_domain_id']: CustomDomain#identifier (:custom only)
    #   - env['onetime.custom_domain_lookup']: Onetime::CustomDomain::Lookup
    #     for the display domain (found, absent or read_failed), set whenever
    #     classification performed the custom-domain read. Not set when no read
    #     was needed (an exact canonical host, domains disabled, an unparseable
    #     host); Onetime::CustomDomain::Lookup.for(env) reads on demand then.
    #     Request-path code reads the domain through that method rather than
    #     calling CustomDomain.from_display_domain again (#4220).
    #
    # ## :invalid is NOT only a property of the hostname (#4139)
    #
    # The one-liner above reads as if :invalid described the host. It also
    # describes a FAILURE. There are two ways to land on it, and downstream
    # code that treats them alike is wrong for one of them:
    #
    # 1. The host is genuinely unplaceable — unparseable by PublicSuffix, or
    #    matching nothing in the canonical set and no CustomDomain record.
    #    Not a customer domain, so operator treatment is correct.
    # 2. `known_custom_domain?` RAISED. That predicate is a datastore read
    #    (`CustomDomain.from_display_domain`); `Chooserator.choose_strategy`
    #    wraps the whole chain in `rescue StandardError => ex … nil`, and
    #    `call` turns that nil into :invalid (`resolved_domain_strategy =
    #    domain_strategy || :invalid`). So a datastore blip classifies a REAL
    #    customer domain :invalid, and every consumer testing `== :custom`
    #    silently downgrades it to the operator's own polarity.
    #
    # The published Onetime::CustomDomain::Lookup tells the two apart
    # (#4220): case 2 carries a read_failed lookup, while a host with no
    # record carries an absent one. The classification symbol is unchanged:
    # both are still :invalid.
    #
    # Case 2 is why a fail-closed check must be a POSITIVE test against
    # :canonical/:subdomain and never `!= :custom` — see
    # Onetime::CustomDomain::SigninConfig.operator_host?.
    #
    # ## Invariant: a datastore failure can never PRODUCE :canonical/:subdomain
    #
    # The property that makes those two safe to carve out of a fail-closed
    # rule is one-directional, and it is worth stating precisely because the
    # obvious stronger version is FALSE:
    #
    # - :canonical is fully read-free. The exact / `www.` arm runs BEFORE
    #   `known_custom_domain?`, so the canonical host classifies :canonical
    #   whether or not the datastore is reachable.
    # - :subdomain is NOT read-free. Its sweeps run AFTER
    #   `known_custom_domain?`, and the rescue wraps the entire if/elsif
    #   chain — so a raise aborts the method rather than falling through, and
    #   a subdomain host classifies :invalid during a blip. It fails closed
    #   with the custom domains; it does not quietly keep operator treatment.
    #
    # Neither can be MANUFACTURED by a failure, which is the direction the
    # carve-out depends on: `operator_host?` may only ever be over-strict
    # during an outage, never over-permissive. Preserve that. A new datastore
    # read added to `choose_strategy` ahead of the exact canonical arm would
    # break it silently and take canonical sign-in dark with everything else.
    #
    # :unverified adds no read. It is decided from the record the custom-domain
    # read already returned (fields loaded with it, plus configuration), so a
    # failed read still classifies nil (→ :invalid) and never :unverified, and
    # a found record never falls through to the sweeps below it.
    #
    # ## How downstream reads this
    #
    # Consumers split into two groups, and the split IS the policy
    # (ADR-024#identity-predicates-are-not-auth-gates):
    #
    # - AUTH decisions ask a POSITIVE test — `SigninConfig.operator_host?`,
    #   true for :canonical/:subdomain only. Everything else fails closed with
    #   the custom domains, including nil.
    # - IDENTITY / presentation decisions test `== :custom`, so :invalid and
    #   nil take the operator/generic branch. That is correct for branding and
    #   routing: a genuinely unplaceable host has no tenant.
    #
    # `call` always sets the env key, so nil reaches a consumer only outside a
    # served request (internal callers, code invoked off the Rack path). Both
    # groups already answer it correctly: fail-closed for auth, generic for
    # presentation. One exception to know about — the view layer substitutes its
    # own `:default` sentinel when the key is absent
    # (InitializeViewVars: `req.env.fetch('onetime.domain_strategy', :default)`),
    # which is not a classification this middleware can produce; it is neither
    # :custom nor an operator host, so it lands on the same safe branches.
    #
    # This table is pinned by
    # spec/unit/domain_strategy_classification_contract_spec.rb — a new
    # consumer that disagrees with it fails there, not in review. The same
    # spec drives :unverified through every row. No consumer below sees it
    # on a served request (the middleware answers it), and each answers it
    # like nil: false for the positive operator test, false for `== :custom`,
    # no session surface (Onetime::Session::Surface.descriptor maps it to nil), no
    # organization scope from the classification.
    #
    #   Consumer                                         :invalid resolves to
    #   ------------------------------------------------ --------------------
    #   -- positive operator_host? test (auth) --
    #   SigninConfig.operator_host?                       FAIL CLOSED (503)
    #     (via resolve_lookup_failure; read-failure path only)
    #   SigninConfig.resolve_signin_enabled_for_request   tenant-safe (OFF)
    #   SignupConfig.resolve_signup_enabled_for_request   tenant-safe (OFF)
    #   Base#signin_enabled? (via the request resolver)   tenant-safe (OFF)
    #   Base#signup_enabled? (via the request resolver)   tenant-safe (OFF)
    #   ConfigSerializer#operator_domain?                 false
    #   ConfigSerializer#resolve_signin (via that helper) tenant-safe (OFF,
    #                                                     SSO carve-out only)
    #   HttpOriginOptions.classified_display_domain?      false (Origin refused)
    #                                                     unless the published
    #                                                     lookup is read_failed
    #                                                     for the display domain,
    #                                                     which is admitted so the
    #                                                     sign-in gates' 503 is
    #                                                     reached
    #   -- `== :custom` identity test (branding, routing, narrowing) --
    #   Core::Controllers::Base#custom_domain_request?    false
    #   Auth::RestrictTo `custom_host:`                   false (no narrowing)
    #   Auth::RestrictTo host pin                         no 'sso' pin
    #   ConfigSerializer#tenant_domain?                   false
    #   DomainSerializer                                  no branding applied
    #   InitializeViewVars / GetFavicon                   default favicon
    #   API v1 Logic::Base#custom_domain?                 false
    #   -- re-classified (session surface binding) --
    #   Onetime::Session::Surface.for_env                            nil when the published
    #                                                     lookup is absent or
    #                                                     read_failed; with none
    #                                                     published, the healthy
    #                                                     answer (classify! again)
    #                                                     or nil if that read fails
    #   Onetime::Session::Surface.match_status                       :unavailable when the
    #                                                     read failed, so the
    #                                                     session is kept
    #   Onetime::Session::CustomerSessionEvaluator / Auth::SessionRecheck   :customer_unavailable
    #                                                     (refused, session kept)
    #   Onetime::Session::RecentReauth, ReauthOffer / Onetime::Session::ReauthPolicy,         the descriptor above;
    #   WebAuthn surface_scope, OmniAuth Connect          nil refuses, as before
    #   -- organization scope (reads the published lookup) --
    #   OrganizationLoader#request_scope_domains          UNREGISTERED_HOST (every
    #                                                     organization withheld)
    #                                                     when the published
    #                                                     lookup is absent; raises
    #                                                     when it read_failed; []
    #                                                     (no scope, as :canonical)
    #                                                     with none published
    #                                                     (#4678, ADR-050)
    #
    # The surface binding cannot use either rule. Reading :invalid as "no
    # surface" destroyed every custom-domain and subdomain session on a
    # datastore blip. It classifies the host again instead, and reports an
    # outage as an outage.
    #
    # The auth rows used to read "operator polarity": they chose their branch
    # on `== :custom`, so a case-2 :invalid INVERTED the default — custom
    # domains are default-OFF for sign-in and sign-up while canonical follows
    # the operator's global setting. They now require positive evidence, and
    # the display gate (ConfigSerializer) moves with the runtime gates so the
    # /signin page cannot advertise what the POST will reject. The identity
    # predicates were deliberately left alone.
    # ADR-024#identity-predicates-are-not-auth-gates
    class DomainStrategy
      include Onetime::LoggerMethods

      @canonical_domain         = nil
      @domains_enabled          = nil
      @canonical_domains        = nil
      @canonical_domains_parsed = nil
      @anchor_domains_parsed    = nil
      @link_domains             = nil

      unless defined?(MAX_SUBDOMAIN_DEPTH)
        MAX_SUBDOMAIN_DEPTH = 10 # e.g., a.b.c.d.e.f.g.h.i.j.example.com
        MAX_TOTAL_LENGTH    = 253 # RFC 1034 section 3.1
      end

      # Initializes the DomainStrategy middleware instance.
      #
      # Each Rack application in the monolith gets its own DomainStrategy instance.
      # Multiple instances share CLASS-LEVEL state for efficiency (see ClassMethods below).
      #
      # ## Instance vs. Class State
      #
      # Instance-level state (per app):
      #   - @app: The next Rack application in the middleware chain
      #   - @application_context: Metadata about which app this middleware serves
      #
      # Class-level state (shared by all instances):
      #   - @canonical_domain: The primary display host (default || site.host)
      #   - @domains_enabled: Whether custom domain feature is active
      #   - @canonical_domains / @canonical_domains_parsed: Full canonical set
      #     (site.host, features.domains.default AND features.domains.link_domains)
      #     used for classification
      #   - @anchor_domains_parsed: The ANCHOR subset of the parsed canonical
      #     set (site.host + features.domains.default only, never a link-pool
      #     member). Only the anchors get the peer/parent/subdomain sweeps —
      #     see Chooserator#choose_strategy.
      #   - @link_domains: The resolved link-picker pool (#4063). A SUBSET of the
      #     canonical set, and a different question: the canonical set is what we
      #     will SERVE, the pool is what we OFFER. An internal canonical host can
      #     serve while being absent from the pool.
      #
      # The initialize call to `initialize_from_config()` is idempotent across instances.
      # Subsequent calls overwrite class variables, but this is safe because configuration
      # is static at boot time and identical for all instances.
      #
      # @param app [Object] The Rack application to wrap
      # @param application_context [Hash] Optional context about the application
      #   (e.g., { name: 'Core::Application', prefix: '/' })
      def initialize(app, application_context: nil)
        @app                 = app
        @application_context = application_context

        self.class.initialize_from_config

        boot_logger.debug 'DomainStrategy initialized',
          {
            app_context: @application_context,
            canonical_domain: canonical_domain,
          }
      end

      # Processes the incoming request and classifies the domain.
      #
      # This method is called for EVERY REQUEST routed to this middleware instance.
      # In a modular monolith with multiple apps, different instances handle different
      # URL prefixes, but all share the same domain classification logic via class state.
      #
      # ## Request Flow
      #
      # 1. Reads detected host from env (set by Rack::DetectHost middleware)
      # 2. Uses class-level state (@canonical_domain) to classify the domain
      # 3. Stores classification results in env (request-specific)
      # 4. Passes env to next middleware via @app.call(env)
      #
      # ## Rack Environment Variables
      #
      # - env['onetime.display_domain']: Normalized domain for rendering/logging
      # - env['onetime.domain_strategy']: Classification (:canonical, :subdomain, :custom, :invalid)
      #
      # @param env [Hash] The Rack environment hash
      # @return [Array] Standard Rack response array [status, headers, body]
      def call(env)
        display_domain  = canonical_domain
        domain_strategy = :canonical

        custom_domain = nil
        lookup        = nil
        if domains_enabled?
          display_domain  = env[Rack::DetectHost.result_field_name] || configured_host_header(env)
          # OT.ld "[middleware] DomainStrategy: detected_host=#{display_domain.inspect} result_field_name=#{Rack::DetectHost.result_field_name}"
          classification  = Chooserator.classify(
            display_domain,
            canonical_domains_parsed,
            anchor_domains: anchor_domains_parsed,
          )
          domain_strategy = classification.strategy
          custom_domain   = classification.custom_domain
          lookup          = classification.lookup
        end

        resolved_domain_strategy = domain_strategy || :invalid # make sure never nil

        # A registered host that is not served: answered here, before any env
        # key is written and without calling the application. See
        # "## :unverified" above. The request logger sits below this
        # middleware and never sees the request, so the answer is logged
        # here: the host and the reason only, nothing from the record.
        if resolved_domain_strategy == :unverified
          http_logger.info '[DomainStrategy] custom domain not served',
            {
              host: display_domain,
              reason: lookup&.record&.unserved_reason || :unverified,
            }
          return unverified_domain_response
        end

        # Sanitize display_domain for use in response headers (defense in depth).
        # The DetectHost result should already be a valid hostname, but we
        # guard here to prevent header injection.
        unless Onetime::Utils::DomainParser.basically_valid?(display_domain)
          display_domain = canonical_domain
          # The lookup, if any, was for the host that was just replaced.
          lookup         = nil
        end

        env['onetime.display_domain']  = display_domain
        env['onetime.domain_strategy'] = resolved_domain_strategy

        # Publish the lookup made during classification, keyed on the display
        # domain as written above, so downstream code shares this one read
        # (found, absent or read_failed). When classification needed no read
        # the key is cleared and Onetime::CustomDomain::Lookup.for(env)
        # performs it on first use.
        if lookup
          env[Onetime::CustomDomain::Lookup::ENV_KEY] = lookup.with_host(display_domain)
        else
          env.delete(Onetime::CustomDomain::Lookup::ENV_KEY)
        end

        # For :custom, resolve the CustomDomain#identifier once and stash it in
        # env so downstream code (surface-bound sessions, tenant SSO hooks) can
        # read the stable tenant id without repeating the display_domain lookup.
        # The identifier is what sessions record and enforcement compares, so
        # exposing it here is the single source of truth for tenant identity in
        # the request.
        if resolved_domain_strategy == :custom
          env['onetime.custom_domain']    = custom_domain
          env['onetime.custom_domain_id'] = custom_domain&.identifier
        end

        http_logger.debug '[DomainStrategy] determined',
          {
            host: display_domain,
            strategy: resolved_domain_strategy,
          }

        status, headers, body        = @app.call(env)
        headers['O-Domain-Strategy'] = resolved_domain_strategy.to_s
        headers['O-Display-Domain']  = display_domain.to_s
        [status, headers, body]
      end

      # The Host header, when Rack::DetectHost found no host and the Host
      # header names a configured host exactly.
      #
      # Rack::DetectHost never detects `localhost` or an IP literal
      # (INVALID_HOSTS, valid_ip?), so a deployment whose configured host is
      # one of those reached classification with no host and answered
      # :invalid. Only an exact match against a configured ConfiguredHost is
      # read here, so the answer is :canonical for the operator's own host and
      # nil for every other host DetectHost rejected (ADR-054). A doubled Host
      # (#4517) is not read: Rack cannot parse that authority, and this
      # fallback takes no host from it.
      #
      # Nor is Host read when Rack::DetectHost refused the forwarded host (a
      # trusted X-Forwarded-Host with userinfo in it). DetectHost stops
      # there without continuing to Host, and reading Host here would undo
      # that: the request would classify :canonical on the operator's own
      # host where DetectHost left it with no host at all.
      #
      # @param env [Hash]
      # @return [String, nil] the normalized host, or nil
      def configured_host_header(env)
        return nil if env[Rack::DetectHost.forwarded_host_refused_field_name]

        named = Chooserator.configured_hosts(canonical_domains_parsed)
        return nil if named.empty?

        raw = env['HTTP_HOST'].to_s
        return nil if raw.include?(',')

        host = Onetime::Utils::DomainParser.extract_hostname(raw)
        host if named.any? { |configured| configured.name == host }
      end

      # The answer for a registered custom domain that is not served
      # (:unverified). The same fixed body for every such host and path, so it
      # carries nothing from the record. no-store, so the host starts working
      # as soon as it is served.
      #
      # @return [Array] Rack response
      def unverified_domain_response
        body = 'This domain is not configured'
        [
          404,
          {
            'content-type' => 'text/plain; charset=utf-8',
            'content-length' => body.bytesize.to_s,
            'cache-control' => 'no-store',
          },
          [body],
        ]
      end

      # True when host matches one of the configured canonical hosts
      # (features.domains.default, site.host, or a features.domains.link_domains
      # member), normalized comparison.
      def canonical_host?(host)
        self.class.canonical_host?(host)
      end

      def canonical_domain
        self.class.canonical_domain # string or nil if not configured
      end

      # Resolved link-picker pool (#4063): the hosts offered in the
      # domain-context dropdown. Always at least [canonical_domain].
      def link_domains
        self.class.link_domains || []
      end

      def domains_enabled?
        Onetime::Runtime.features.domains?
      end

      # Full canonical set for classification. Empty when domains are
      # disabled or the configured hosts could not be parsed.
      def canonical_domains_parsed
        self.class.canonical_domains_parsed || []
      end

      # The anchor subset of the parsed canonical set: site.host and
      # features.domains.default only. This is what the peer/parent and
      # subdomain sweeps iterate — a link-pool member participates by exact
      # match only (#4063). See Chooserator#choose_strategy.
      def anchor_domains_parsed
        self.class.anchor_domains_parsed || []
      end

      # A configured host that the Public Suffix List cannot parse: a
      # special-use name such as `localhost` or `onetime.test`, or an IP
      # literal (Parser.parse_configured). It lives in the parsed canonical
      # and anchor sets beside PublicSuffix::Domain entries and is matched by
      # name only (ADR-054). It answers false to #domain? and #subdomain?, so
      # the PSL predicates in Chooserator (exact_host?, equal_to?, peer_of?,
      # parent_of?, subdomain_of?) never match it.
      ConfiguredHost = Data.define(:name) do
        def domain? = false

        def subdomain? = false

        # An IP literal is matched exactly; it has no subdomains.
        def ip?
          Parser.ip_literal?(name)
        end

        # Whether a normalized request host is this host or, for a name, a
        # subdomain of it.
        #
        # @param host [String] normalized host name
        # @return [Symbol, nil] :canonical, :subdomain or nil
        def match(host)
          return :canonical if host == name
          return nil if ip?

          :subdomain if host.end_with?(".#{name}") && Parser.basically_valid?(host)
        end
      end

      module Chooserator
        # strategy      - :canonical, :subdomain, :custom, :unverified, or nil
        # custom_domain - the record loaded while deciding :custom, else nil
        #                 (nil for :unverified too)
        # lookup        - Onetime::CustomDomain::Lookup for the read made, or
        #                 nil when classification did not need to read
        Classification = Data.define(:strategy, :custom_domain, :lookup) do
          def initialize(strategy:, custom_domain:, lookup: nil)
            super
          end
        end

        class << self
          # Determines the domain strategy for a request domain.
          #
          # Accepts one or more canonical hosts. In a split deployment,
          # site.host and features.domains.default are BOTH canonical anchors:
          # an exact match against ANY host is :canonical.
          #
          # Precedence (#3841): an exact canonical-set match always wins,
          # then a REGISTERED custom domain, then the subdomain/peer sweeps
          # across the ANCHOR hosts. The registration lookup must run before the
          # sweeps: a registered custom domain under a canonical host's base
          # domain (e.g. secrets.acme.io when site.host=acme.io) must keep
          # :custom — per-domain brand/signin config is gated on that
          # classification — while an exact canonical match still beats a
          # (misconfigured) identical registration.
          #
          # ## Exact-match set vs. sweep set (#4063)
          #
          # `canonical_domains` is the EXACT-match set: every canonical host,
          # including features.domains.link_domains members. Matched with
          # `exact_host?` (name equality), NOT `equal_to?` — the latter also
          # accepts the `www.` variant of a host's registrable domain, which
          # over a pool member silently widens the grant to a host the
          # operator never blessed. With link_domains=['go.acme.com'], an
          # `equal_to?` match here classified `www.acme.com` :canonical ahead
          # of the known_custom_domain? lookup below, dropping that tenant's
          # brand/signin config. The www tolerance is retained, scoped to the
          # ANCHORS, by the second half of the same arm.
          #
          # `anchor_domains` is the set the www-variant tolerance and the
          # peer/parent and subdomain SWEEPS iterate, and it is deliberately
          # narrower — the two ANCHOR hosts (site.host,
          # features.domains.default). It defaults to `canonical_domains`,
          # which is the pre-#4063 identity for any caller that has no pool
          # (the two sets are then equal).
          #
          # DO NOT "fix" the sweeps back onto the full set for consistency.
          # An operator blesses one specific link host, not its base domain.
          # With link_domains=['go.acme.com'], sweeping the full set makes an
          # UNREGISTERED other.acme.com classify :canonical via peer_of? —
          # a wide grant on a shared public suffix, and a reintroduction of
          # the Shlink-style host passthrough #4063 explicitly declines.
          # CustomDomain.overlaps_canonical_domain? draws the same line (its
          # base-domain arm is anchor-only, its exact arm covers the pool);
          # these two must keep agreeing.
          #
          # @param request_domain [String] The domain from the current request
          # @param canonical_domains [PublicSuffix::Domain, String, Array] The
          #   configured canonical host(s), pool members included
          # @param anchor_domains [PublicSuffix::Domain, String, Array, nil]
          #   The anchor subset to sweep; nil means "same as canonical_domains"
          # @return [Symbol, nil] Domain strategy (:canonical, :subdomain, :custom,
          #   :unverified) or nil if invalid
          def choose_strategy(request_domain, canonical_domains, anchor_domains: nil)
            classify(request_domain, canonical_domains, anchor_domains: anchor_domains).strategy
          end

          # Classifies a request host and retains the CustomDomain loaded while
          # deciding :custom, so middleware callers do not perform a second
          # datastore read outside this method's fail-closed rescue boundary.
          #
          # A failed custom-domain read classifies the host nil (→ :invalid),
          # as before, and the returned Classification carries a read_failed
          # lookup so callers can tell that apart from a host that is
          # simply not registered (an absent lookup).
          #
          # @return [Classification]
          def classify(request_domain, canonical_domains, anchor_domains: nil)
            classification = classify_host(request_domain, canonical_domains, anchor_domains: anchor_domains)
            if classification.lookup&.read_failed?
              log_classification_error(classification.lookup.error, request_domain, canonical_domains)
            end
            classification
          rescue StandardError => ex
            log_classification_error(ex, request_domain, canonical_domains)
            Classification.new(strategy: nil, custom_domain: nil)
          end

          # {classify} without its fail-closed rescue: a failed datastore read
          # raises instead of classifying the host nil (→ :invalid). An
          # unparseable host still answers nil, since that is a property of
          # the host and not a failure.
          #
          # For a caller that must tell the two kinds of :invalid apart and
          # has no published lookup to read (Onetime::Session::Surface off
          # the middleware path). The middleware keeps {classify}.
          #
          # @return [Classification]
          # @raise [StandardError] when the custom-domain lookup fails
          def classify!(request_domain, canonical_domains, anchor_domains: nil)
            classification = classify_host(request_domain, canonical_domains, anchor_domains: anchor_domains)
            raise classification.lookup.error if classification.lookup&.read_failed?

            classification
          end

          # The classification itself. The custom-domain read is captured as
          # an Onetime::CustomDomain::Lookup rather than raised, so {classify}
          # and {classify!} can each react to a failed read in their own way.
          #
          # @return [Classification]
          def classify_host(request_domain, canonical_domains, anchor_domains: nil)
            canonical_domains = [canonical_domains] unless canonical_domains.is_a?(Array)
            canonical_domains = canonical_domains.compact
            # Guard against empty canonical set (can happen if class init ran before Runtime.features was set)
            return Classification.new(strategy: nil, custom_domain: nil) if canonical_domains.empty?
            if request_domain.nil? || request_domain.to_s.strip.empty?
              return Classification.new(strategy: nil, custom_domain: nil)
            end

            canonical_domains = parse_host_set(canonical_domains)
            return Classification.new(strategy: nil, custom_domain: nil) if canonical_domains.empty?

            # An empty anchor set means no sweeps at all, never a fallback to
            # the full set: with no anchors there is nothing whose base domain
            # the deployment owns.
            sweep_domains = anchor_domains.nil? ? canonical_domains : parse_host_set(anchor_domains)

            # Configured hosts the PSL cannot parse are matched by name, before
            # the request host is parsed: `localhost` and `onetime.test` never
            # parse, and that was the QA Garden case-domains-on-localhost
            # :invalid. Exact match over the full set, subdomains over anchors
            # only, the same split as the PSL arms below. No custom-domain
            # read: CustomDomain.valid? requires a PSL name, so no record can
            # carry one of these names (ADR-054).
            named = configured_host_strategy(request_domain, canonical_domains, sweep_domains)
            return Classification.new(strategy: named, custom_domain: nil) if named

            request_domain = Parser.parse(request_domain)

            # Exact match against the FULL canonical set (pool included), plus
            # the `www.` variant tolerance against the ANCHORS only. Splitting
            # the arm this way keeps the pre-#4063 behavior identical whenever
            # the two sets are equal, while a pool member participates by exact
            # match alone. This arm runs before the custom-domain read, so it
            # carries no lookup.
            if canonical_without_lookup?(request_domain, canonical_domains, anchor_domains: sweep_domains)
              return Classification.new(strategy: :canonical, custom_domain: nil)
            end

            lookup = Onetime::CustomDomain::Lookup.capture(request_domain.name) do
              custom_domain_for(request_domain.name)
            end

            # A failed read stops here, as the raise it replaces did: the
            # sweeps below never run, so the host classifies nil. A found
            # record never reaches the sweeps either: it is :custom when it is
            # served and :unverified otherwise (CustomDomain#served_as_tenant?,
            # which also reads features.domains.serve_unverified, so every
            # caller of this method agrees).
            strategy = if lookup.read_failed?
                         nil
                       elsif lookup.found?
                         lookup.record.served_as_tenant? ? :custom : :unverified
                       elsif sweep_domains.any? { |host| canonical?(request_domain, host) }
                         :canonical
                       elsif sweep_domains.any? { |host| subdomain_of?(request_domain, host) }
                         :subdomain
                       end

            # The record is handed on only for :custom; an :unverified host
            # carries none.
            custom_domain = strategy == :custom ? lookup.record : nil
            Classification.new(strategy: strategy, custom_domain: custom_domain, lookup: lookup)
          rescue PublicSuffix::DomainInvalid => ex
            Onetime.http_logger.debug 'Invalid domain in strategy selection',
              {
                exception: ex,
                request_domain: host_label(request_domain),
              }
            Classification.new(strategy: nil, custom_domain: nil)
          end

          def log_classification_error(exception, request_domain, canonical_domains)
            # Names, not objects: a PublicSuffix::Domain inspects to its ivars
            # and reads as noise in the log line.
            hosts = canonical_domains.is_a?(Array) ? canonical_domains : [canonical_domains]
            Onetime.http_logger.error 'Unhandled error in domain strategy',
              {
                exception: exception,
                request_domain: host_label(request_domain),
                canonical_domains: hosts.compact.map { |host| host_label(host) },
              }
          end

          # @param host [PublicSuffix::Domain, String, nil]
          # @return [String, nil] the bare host name for a log line
          def host_label(host)
            return nil if host.nil?

            host.respond_to?(:name) ? host.name : host.to_s
          end

          # The early canonical arm, shared with consumers that must not make
          # canonical requests depend on the custom-domain datastore. Includes
          # exact hosts and anchor www variants only, never the later sweeps.
          # Accepts raw hosts or already-parsed PublicSuffix::Domain objects.
          def canonical_without_lookup?(request_domain, canonical_domains, anchor_domains: nil)
            canonical_domains = parse_host_set(canonical_domains)
            name              = Onetime::Utils::DomainParser.extract_hostname(host_label(request_domain))
            return true if configured_hosts(canonical_domains).any? { |host| host.name == name }

            request_domain    = Parser.parse(request_domain) unless request_domain.is_a?(PublicSuffix::Domain)
            anchors           = anchor_domains.nil? ? canonical_domains : parse_host_set(anchor_domains)

            canonical_domains.any? { |host| exact_host?(request_domain, host) } ||
              anchors.any? { |host| equal_to?(request_domain, host) }
          rescue PublicSuffix::DomainInvalid
            false
          end

          # Parses a host set per-element, skipping unparseable hosts (e.g. an
          # IP literal site.host in dev) so one bad entry cannot poison the
          # whole set — mirrors ClassMethods#parse_canonical_set. Elements that
          # are already parsed pass through untouched, which is the normal case
          # for the middleware (both sets arrive pre-parsed from class state).
          #
          # @param hosts [PublicSuffix::Domain, String, Array]
          # @return [Array<PublicSuffix::Domain>]
          def parse_host_set(hosts)
            hosts = [hosts] unless hosts.is_a?(Array)
            hosts.compact.filter_map do |host|
              next host if host.is_a?(PublicSuffix::Domain) || host.is_a?(ConfiguredHost)

              Parser.parse_configured(host)
            rescue PublicSuffix::DomainInvalid => ex
              Onetime.http_logger.debug 'Skipping unparseable canonical host in strategy selection',
                {
                  host: host,
                  error: ex.message,
                }
              nil
            end
          end

          # The name arm of {classify_host}: exact match against every
          # ConfiguredHost in the canonical set, subdomain match against the
          # ConfiguredHost anchors.
          #
          # @return [Symbol, nil] :canonical, :subdomain or nil
          def configured_host_strategy(request_domain, canonical_domains, anchors)
            named = configured_hosts(canonical_domains)
            return nil if named.empty? # anchors are a subset of the canonical set

            name = Onetime::Utils::DomainParser.extract_hostname(host_label(request_domain))
            return nil if name.nil?
            return :canonical if named.any? { |host| host.name == name }
            return :subdomain if configured_hosts(anchors).any? { |host| host.match(name) == :subdomain }

            nil
          end

          # @param hosts [Array]
          # @return [Array<ConfiguredHost>]
          def configured_hosts(hosts)
            Array(hosts).grep(ConfiguredHost)
          end

          # Checks if domain matches canonical domain or its standard variants.
          #
          # @param d [PublicSuffix::Domain] Domain to check
          # @param canonical_domain [PublicSuffix::Domain] Canonical domain
          # @return [Boolean] true if domain is canonical or a canonical variant
          def canonical?(d, canonical_domain)
            (
              equal_to?(d, canonical_domain) ||
              peer_of?(d, canonical_domain) ||
              parent_of?(d, canonical_domain)
            )
          end

          # Strict host equality: the same name, nothing else. This is the ONLY
          # predicate safe to run over the full canonical set, because that set
          # includes features.domains.link_domains members (#4063) and an
          # operator blesses one specific link host — never a sibling of it.
          #
          # @param left [PublicSuffix::Domain]
          # @param right [PublicSuffix::Domain]
          # @return [Boolean]
          def exact_host?(left, right)
            return false unless left.domain? && right.domain?

            left.name.eql?(right.name)
          end
          # exact_host?('example.com', 'example.com')     # => true
          # exact_host?('www.example.com', 'example.com') # => false (see equal_to?)

          # Host equality WITH the `www.` variant tolerance. Only ever applied
          # to ANCHOR hosts: over a pool member the second arm matches any
          # `www.<registrable-domain>` sibling, which is a grant the operator
          # did not make.
          def equal_to?(left, right)
            return false unless left.domain? && right.domain?

            left.name.eql?(right.name) || (left.domain.eql?(right.domain) && left.trd.eql?('www'))
          end
          # equal_to?('Example.com', 'example.com') # => true
          # equal_to?('sub.EXAMPLE.COM', 'sub.example.com') # => true
          # equal_to?('example.com', 'different.com') # => false
          # equal_to?('', 'example.com') # => false
          # equal_to?(nil, 'example.com') # => false

          def peer_of?(left, right)
            return false unless left.subdomain? && right.subdomain?

            # NOTE: We do not re-check if the domains are the same
            left.domain.eql?(right.domain)
          end
          # peer_of?('blog.example.com', 'shop.example.com') # => true
          # peer_of?('sub.blog.example.com', 'sub.shop.example.com') # => true
          # peer_of?('blog.example.com', 'example.com') # => false
          # peer_of?('blog.example.com', 'blog.other.com') # => false
          # peer_of?('example.com', 'example.com') # => false

          def parent_of?(left, right)
            return false unless !left.subdomain? && right.subdomain?

            left.name.eql?(right.domain)
          end
          # subdomain_of?('sub.example.com', 'example.com') # => true
          # subdomain_of?('other.com', 'example.com') # => false
          # subdomain_of?('deep.sub.example.com', 'example.com') # => true
          # subdomain_of?('eu.onetimesecret.com', 'onetimesecret.com') # => false
          # subdomain_of?('.onetimesecret.com', 'eu.onetimesecret.com') # => false

          def subdomain_of?(left, right)
            return false unless left.subdomain? && !right.subdomain?

            left.domain.eql?(right.name)
          end
          # subdomain_of?('sub.example.com', 'example.com') # => true
          # subdomain_of?('other.com', 'example.com') # => false
          # subdomain_of?('deep.sub.example.com', 'example.com') # => true
          # subdomain_of?('example.com', 'example.com') # => false

          # Checks if domain is registered as a custom domain in the database.
          #
          # @param potential_custom_domain [String] Domain to check
          # @return [Boolean] true if domain exists in CustomDomain table
          def known_custom_domain?(potential_custom_domain)
            !custom_domain_for(potential_custom_domain).nil?
          end

          # Loads the CustomDomain instance for a host, or nil if unknown.
          # Exposed so the middleware can stash the resolved identifier in env
          # without a caller-visible re-lookup.
          #
          # @param potential_custom_domain [String] Domain to load
          # @return [Onetime::CustomDomain, nil]
          def custom_domain_for(potential_custom_domain)
            # This will load the model if it hasn't been loaded yet
            # and avoid circular references between lib and v2.
            Onetime::CustomDomain.from_display_domain(potential_custom_domain)
          end
        end
      end

      # Domain parsing utilities with validation.
      #
      # Delegates to Onetime::Utils::DomainParser for hostname extraction and
      # validation to maintain a single source of truth for domain parsing logic.
      module Parser
        # Suffixes of the special-use names a configured host may carry
        # without a Public Suffix List entry. See .special_use?.
        SPECIAL_USE_SUFFIXES = %w[localhost test example local home.arpa internal].freeze

        class << self
          # Parses and validates a host string into a domain object.
          #
          # @param host [String] The host to parse (port will be stripped)
          # @return [PublicSuffix::Domain] Parsed domain object
          # @raise [PublicSuffix::DomainInvalid] When domain is invalid or malformed
          def parse(host)
            # Delegate hostname extraction (port stripping, normalization) to DomainParser
            host = Onetime::Utils::DomainParser.extract_hostname(host)
            raise PublicSuffix::DomainInvalid.new('Cannot parse host') unless basically_valid?(host)

            PublicSuffix.parse(host, default_rule: nil, ignore_private: false) # calls normalize
          end

          # Parses a host the operator CONFIGURED (site.host,
          # features.domains.default, features.domains.link_domains).
          #
          # A configured host is matched by name, so it does not need a
          # Public Suffix List entry. A name the PSL knows comes back as a
          # PublicSuffix::Domain, exactly as #parse returns it. A special-use
          # name or an IP literal comes back as a ConfiguredHost, matched by
          # name only. Anything else still raises, so a typo such as
          # `go.acme.cmo` fails; Onetime::Config.validate_domain_anchors!
          # uses this method to stop the boot on one (ADR-054).
          #
          # @param host [String]
          # @return [PublicSuffix::Domain, ConfiguredHost]
          # @raise [PublicSuffix::DomainInvalid] for a malformed or unknown name
          def parse_configured(host)
            parse(host)
          rescue PublicSuffix::DomainInvalid
            name = Onetime::Utils::DomainParser.extract_hostname(host)
            raise unless special_use?(name)

            ConfiguredHost.new(name: name)
          end

          # Whether a normalized host name is an IP literal or a special-use
          # name that no public registry delegates: `localhost` and
          # `*.localhost` (RFC 6761), `*.test` and `*.example` (RFC 2606),
          # `*.local` (RFC 6762), `*.home.arpa` (RFC 8375) and `*.internal`
          # (ICANN, reserved for private use).
          #
          # @param name [String, nil] a host name from DomainParser.extract_hostname
          # @return [Boolean]
          def special_use?(name)
            return false if name.nil? || name.empty?
            return true if ip_literal?(name)
            return false unless basically_valid?(name)

            name == 'localhost' || SPECIAL_USE_SUFFIXES.any? { |suffix| name.end_with?(".#{suffix}") }
          end

          # @param name [String]
          # @return [Boolean]
          def ip_literal?(name)
            IPAddr.new(name)
            true
          rescue IPAddr::InvalidAddressError, IPAddr::AddressFamilyError
            false
          end

          # Performs basic validation checks before parsing.
          #
          # @param input [String] The input string to validate
          # @return [Boolean] true if input passes basic validation
          #
          # Delegates to Onetime::Utils::DomainParser.basically_valid? for
          # consistent validation logic across the codebase.
          def basically_valid?(input)
            Onetime::Utils::DomainParser.basically_valid?(input)
          end
        end
      end

      # Shared Configuration State
      #
      # This module extends the DomainStrategy class to provide shared configuration
      # across all middleware instances.
      #
      # ## Why Class-Level State?
      #
      # DomainStrategy instances are created multiple times (once per Rack app), but
      # the configuration (canonical domain, feature flags) is the same for all instances.
      # Class variables avoid redundant parsing and initialization.
      #
      #
      # @note If dynamic reconfiguration is needed, consider using a thread-safe
      #   configuration store (e.g., monitor pattern) instead of class variables.
      module ClassMethods
        attr_reader :canonical_domain,
          :domains_enabled,
          :canonical_domains,
          :canonical_domains_parsed,
          :anchor_domains_parsed,
          :link_domains

        alias domains_enabled? domains_enabled

        # Sets class instance variables from features.domains and site.host.
        def initialize_from_config
          configure(
            enabled: OT.conf.get('features.domains.enabled', false),
            default: OT.conf.get('features.domains.default', nil),
            link_domains: OT.conf.get('features.domains.link_domains', nil),
          )
        end

        # Sets class instance variables from the given features.domains
        # values; site.host is read from the config. initialize_from_config
        # passes the configured values, and specs pass their own.
        #
        # @param enabled [Boolean] features.domains.enabled
        # @param default [String, nil] features.domains.default
        # @param link_domains [Array<String>, String, nil] features.domains.link_domains
        # @param site_host [String, nil] site.host; read from the config when omitted
        def configure(enabled:, default: nil, link_domains: nil, site_host: OT.conf.get('site.host'))
          Onetime.http_logger.debug 'DomainStrategy initializing from config',
            {
              domains_enabled_before: domains_enabled,
            }

          @domains_enabled = enabled

          default_host = domains_enabled ? default : nil
          # Gated exactly like default_host. CanonicalHosts.link_hosts:
          # DEFAULTS to reading features.domains.link_domains, so this call
          # site MUST pass the kwarg explicitly — omitting it would let the
          # link pool join the canonical set even with domains disabled.
          link_hosts   = domains_enabled ? link_domains : nil

          # Canonical SET, derived through Utils::CanonicalHosts (the single
          # derivation point shared with CustomDomain). Primary host first:
          # features.domains.default when the feature is enabled, else
          # site.host. In a split deployment (site.host serves the app,
          # default anchors generated links) a request to either host must
          # classify :canonical, never :invalid.
          #
          # #4063: features.domains.link_domains joins the set too, appended
          # after both anchors so the primary is unchanged. That membership is
          # what makes an operator link domain hit the exact-match arm in
          # Chooserator (:canonical) rather than falling through to nil
          # (:invalid). It does NOT make it a link anchor — see
          # CanonicalHosts.anchor_hosts.
          @canonical_domains        = Onetime::Utils::CanonicalHosts.hosts(
            default_host: default_host, site_host: site_host, link_hosts: link_hosts,
          )
          @canonical_domain         = @canonical_domains.first
          @canonical_domains_parsed = []
          @anchor_domains_parsed    = []
          # Provisional pool: correct for the domains-disabled and
          # unparseable-primary paths, both of which return/raise before the
          # parsed set exists. Recomputed from the parsed set below.
          @link_domains             = [@canonical_domain].compact

          Onetime.http_logger.debug 'DomainStrategy config loaded',
            {
              domains_enabled: domains_enabled,
              canonical_domain: canonical_domain,
              canonical_domains: canonical_domains,
              link_domains: @link_domains,
            }

          # We don't need to get into any domain parsing if domains are disabled
          return unless domains_enabled?

          # The primary host must parse, by the PSL or as a special-use name
          # or IP literal (Parser.parse_configured, ADR-054). A booted config
          # cannot reach the rescue below: Onetime::Config
          # .validate_domain_anchors! stops the boot first. The rescue stays
          # for callers that pass configure their own values, such as specs;
          # it leaves no canonical set, so every request classifies :invalid.
          Parser.parse_configured(canonical_domain)
          @canonical_domains_parsed = parse_canonical_set(
            canonical_domains,
            anchors: Onetime::Utils::CanonicalHosts.normalized_anchor_hosts(
              default_host: default_host, site_host: site_host,
            ),
          )
          @anchor_domains_parsed    = select_anchor_domains(default_host: default_host, site_host: site_host)
          @link_domains             = resolve_link_domains(link_hosts)
        rescue PublicSuffix::DomainInvalid => ex
          OT.le "[middleware] DomainStrategy: Invalid canonical domain: #{canonical_domain.inspect} error=#{ex.message}"
          @domains_enabled = false
        end

        # Set-backed membership test for the canonical host set, normalized
        # on both sides (case, port). Public API for callers outside the
        # middleware (auth hooks, logic classes) so they agree with request
        # classification about which hosts are canonical.
        #
        # Answers against the PARSED set whenever it is populated, because
        # that is the set `Chooserator#choose_strategy` classifies against.
        # Reading the raw @canonical_domains strings instead used to let an
        # unparseable entry (a typo'd features.domains.link_domains member,
        # now an everyday occurrence) pass admission in
        # Account::UpdateDomainContext and then classify :invalid on the very
        # next request — an accepted context the middleware rejects.
        #
        # The raw set remains the fallback for the pre-parse / domains-disabled
        # window, where the parsed set is legitimately empty.
        #
        # @param host [String, nil] Host to test (port/case-insensitive)
        # @return [Boolean] true when host is one of the canonical hosts
        def canonical_host?(host)
          normalized = Onetime::Utils::DomainParser.extract_hostname(host)
          return false if normalized.nil?

          parsed = canonical_domains_parsed
          unless parsed.nil? || parsed.empty?
            return parsed.any? { |candidate| Onetime::Utils::DomainParser.extract_hostname(candidate.name) == normalized }
          end

          hosts = canonical_domains
          hosts = [canonical_domain].compact if hosts.nil? || hosts.empty?
          hosts.any? { |candidate| Onetime::Utils::DomainParser.extract_hostname(candidate) == normalized }
        end

        # Parses each canonical host, skipping unparseable entries. Anchors
        # parse as configured hosts (ADR-054), and a booted config has
        # already rejected an unparseable anchor
        # (Onetime::Config.validate_domain_anchors!), so a skip here is a
        # link-pool member or a value passed to configure directly.
        #
        # A skip is a per-host config defect, never a feature-level one: the
        # remaining hosts keep serving and domains_enabled? stays true. Logged
        # at error level (naming the host) because reaching here means the
        # PRIMARY parsed while a sibling did not, which is always operator
        # error.
        #
        # An ANCHOR (site.host, features.domains.default) may be a special-use
        # name or an IP literal (Parser.parse_configured, ADR-054). A
        # features.domains.link_domains member may not: it is a host for links
        # sent to other people, so it must be a public name, and
        # Onetime::Config.validate_link_domains! judges it the same way.
        #
        # @param hosts [Array<String>] the canonical set, primary first
        # @param anchors [Array<String>] normalized anchor names
        def parse_canonical_set(hosts, anchors: [])
          hosts.filter_map do |host|
            if anchors.include?(Onetime::Utils::DomainParser.extract_hostname(host))
              Parser.parse_configured(host)
            else
              Parser.parse(host)
            end
          rescue PublicSuffix::DomainInvalid => ex
            OT.le "[middleware] DomainStrategy: skipping unparseable canonical host: #{host.inspect} " \
                  "error=#{ex.message} (remaining canonical hosts unaffected)"
            nil
          end
        end

        # Selects the ANCHOR subset out of the already-parsed canonical set:
        # site.host and features.domains.default, never a
        # features.domains.link_domains member (#4063).
        #
        # This is the set `Chooserator#choose_strategy` runs its peer/parent
        # and subdomain sweeps over. A pool member participates in
        # classification by EXACT match only: the operator blessed one host,
        # not everything sharing its base domain, which on a shared public
        # suffix would be a very wide grant. `canonical_host?` (exact) and
        # `CustomDomain.overlaps_canonical_domain?` (exact arm over the full
        # set, base-domain arm over anchors only) draw the same line.
        #
        # Selecting from @canonical_domains_parsed rather than re-parsing
        # keeps this free of a second round of parse failures — and of a
        # second "skipping unparseable canonical host" log line for the same
        # host, which the boot-log assertions in
        # try/integration/middleware/domain_strategy/multiple_canonical_try.rb
        # would see. Anchors are a subset of the canonical set by
        # construction, so nothing can be missed here.
        #
        # @return [Array<PublicSuffix::Domain>] possibly empty (both anchors
        #   unparseable or unset), which correctly disables the sweeps
        def select_anchor_domains(default_host:, site_host:)
          anchors = Onetime::Utils::CanonicalHosts.normalized_anchor_hosts(
            default_host: default_host, site_host: site_host,
          )
          return [] if anchors.empty?

          Array(canonical_domains_parsed).select do |parsed|
            anchors.include?(Onetime::Utils::DomainParser.extract_hostname(parsed.name))
          end
        end

        # Resolves the link-picker pool (#4063) from the PARSED canonical set,
        # ordered by the configured pool.
        #
        # Deriving from the parsed set is what keeps the pool and
        # classification in agreement: a pool entry we could not parse is not
        # served as :canonical, so it must not be offered either.
        #
        # Entries come back NORMALIZED (lowercased, port-stripped) because they
        # are taken from the parsed set, so the picker can compare them
        # directly against CustomDomain display_domain values.
        #
        # An UNSET pool (link_hosts nil) resolves to [canonical_domain] — the
        # pre-#4063 behavior, and the only case that may fall back. A pool the
        # operator DID configure never falls back to the canonical host: doing
        # so re-exposes the internal platform address in the picker, which is
        # the precise outcome LINK_DOMAINS exists to prevent. A configured pool
        # where nothing resolves is operator error, and
        # Onetime::Config.validate_link_domains! already fails boot on it — the
        # empty return here only covers callers that drive
        # initialize_from_config directly (specs, console) and so never passed
        # through that gate.
        #
        # @param link_hosts [Array<String>, nil] features.domains.link_domains,
        #   already gated on domains_enabled by the caller
        # @return [Array<String>] [canonical_domain] when unset; otherwise the
        #   resolved subset of the configured pool, possibly empty
        def resolve_link_domains(link_hosts)
          return [canonical_domain].compact if link_hosts.nil?

          parsed_names = Array(canonical_domains_parsed).map(&:name)
          configured   = Onetime::Utils::CanonicalHosts.link_pool(link_hosts: link_hosts)

          resolved = configured.filter_map do |host|
            normalized = Onetime::Utils::DomainParser.extract_hostname(host)
            parsed_names.find { |name| name == normalized }
          end
          resolved.uniq!

          if resolved.empty?
            OT.le '[middleware] DomainStrategy: features.domains.link_domains ' \
                  "#{configured.inspect} named no parseable host; the link picker pool is empty. " \
                  'Fix LINK_DOMAINS or unset it to offer the canonical domain.'
          end

          resolved
        end

        # Whether a host is a member of the resolved operator link pool
        # (#4063), and therefore admissible as a share_domain.
        #
        # Single authority for that question, so the secret-creation logic
        # (apps/api/v{1,2}/logic/secrets/base_secret_action.rb#link_pool_host?)
        # can never admit a host the middleware would classify :invalid.
        # Reading features.domains.link_domains out of config directly is what
        # let that drift happen: it skipped BOTH gates applied here — the
        # features.domains.enabled check, and membership in the PARSED
        # canonical set — so with domains disabled, or with a typo'd entry,
        # guests could anchor secrets on hosts the middleware never serves as
        # canonical and the picker never offers.
        #
        # @param host [String, nil] Host to test (port/case-insensitive)
        # @return [Boolean]
        def link_pool_host?(host)
          return false unless domains_enabled?

          pool = link_domains
          return false if pool.nil? || pool.empty?

          normalized = Onetime::Utils::DomainParser.extract_hostname(host)
          return false if normalized.nil?

          pool.any? { |candidate| Onetime::Utils::DomainParser.extract_hostname(candidate) == normalized }
        end

        def reset!
          @canonical_domain         = nil
          @domains_enabled          = nil
          @canonical_domains        = nil
          @canonical_domains_parsed = nil
          @anchor_domains_parsed    = nil
          @link_domains             = nil
        end
      end

      extend ClassMethods
    end
  end
end
