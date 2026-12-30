# lib/onetime/application/middleware_stack.rb
#
# frozen_string_literal: true

require 'rack/content_length'
require 'rack/contrib'
require 'rack/parser'
require 'rack/protection'
require 'rack/utf8_sanitizer'

require_relative '../json_request_body'
require_relative '../session/rack_store'
require_relative '../middleware/assume_https'
require_relative '../middleware/public_host_rewrite'
require_relative '../middleware/strip_forwarded_host'
require_relative '../middleware/health_access_control'
require_relative '../middleware/admin_network_isolation'
require_relative '../middleware/admin_session_reach'
require_relative '../middleware/registry'
require_relative '../middleware/csrf_response_header'
require_relative '../middleware/normalize_content_type'
require_relative '../middleware/retry_after_header'
require_relative '../middleware/session_failure_code'
require_relative '../middleware/api_cache_policy'
require_relative '../middleware/validate_multipart'
require_relative '../middleware/entitlement_preview_context'
require_relative '../middleware/impersonation_context'
require_relative '../middleware/json_number_range'
require_relative '../middleware/membership_snapshot_context'
require_relative '../middleware/session_skip'
require_relative '../middleware/saml_callback_transport'
require_relative '../middleware/request_body_limit'
require 'otto'

module Onetime
  module Application
    # MiddlewareStack - Universal Rack Middleware Configuration
    #
    # Provides common middleware configuration shared across ALL Rack applications
    # in the Onetime ecosystem, regardless of routing framework.
    #
    # ## Architecture Principles
    #
    # This module contains ONLY middleware that is:
    # - Framework-agnostic (works with Otto, Roda, or any Rack app)
    # - Security-critical (CSRF, sessions, IP privacy)
    # - Infrastructure-level (logging, monitoring, error tracking)
    #
    # ## What Does NOT Belong Here
    #
    # Router-specific configuration (Otto hooks, Roda plugins) belongs in
    # the individual application classes:
    # - `apps/web/core/application.rb` - Otto-based web app
    # - `apps/api/v2/application.rb` - Otto-based API
    # - `apps/web/auth/application.rb` - Roda-based authentication
    #
    # For Otto-specific hooks, see `Onetime::Application::OttoHooks`
    #
    # ## Application Initialization Flow
    #
    # 1. Application class inherits from `Onetime::Application::Base`
    # 2. `Base#initialize` calls `build_rack_app`
    # 3. `build_rack_app` calls `MiddlewareStack.configure` (universal middleware)
    # 4. Application-specific middleware added via class-level `use` calls
    # 5. `build_router` creates router instance (Otto/Roda/etc)
    # 6. Router-specific configuration happens in `build_router`
    #
    module MiddlewareStack
      @parsers = {
        'application/json' => proc { |body| Onetime::JsonRequestBody.parse(body) },
        'application/x-www-form-urlencoded' => proc { |body| Rack::Utils.parse_nested_query(body) },
      }.freeze

      # IP ranges that are always treated as proxy hops, never as the client.
      # IPv4: RFC1918 (10/8, 172.16/12, 192.168/16), loopback (127/8) and
      # link-local (169.254/16). IPv6: loopback (::1), ULA (fc00::/7, the
      # f[cd] branch) and link-local (fe80::/10, the fe[89ab] branch). Otto's
      # IPPrivacyMiddleware walks X-Forwarded-For from the RIGHT (otto 2.13,
      # delano/otto#292), skips every entry that matches a trusted proxy and
      # returns the first that does not, so trusting these private ranges is
      # what lets the real public visitor IP surface in deployments where
      # every proxy hop has an internal address (Kubernetes ingress, cloud
      # load balancers). A hop with a PUBLIC address (CDN edge, cloud load
      # balancer) must be listed in site.network.trusted_proxy.cidrs, or that
      # hop is the client for every request through it.
      #
      # Consumed only by ip_privacy_security_config below, which feeds it to
      # Otto::Security::Config#add_trusted_proxy as the default trusted-proxy
      # set (operator-configured site.network.trusted_proxy.cidrs are appended).
      # Kept at module scope so it stays lexically visible to the singleton
      # methods in `class << self` below.
      # otto's default forwarding family (Otto::Security::Config::DEFAULT_TRUSTED_PROXY_HEADER).
      # Pinned on every path through .ip_privacy_security_config so Rack never
      # reads RFC 7239 Forwarded unless depth mode names it.
      DEFAULT_TRUSTED_PROXY_HEADER = 'X-Forwarded-For'

      PRIVATE_PROXY_RANGES = /
        \A(?:
          10\.|
          127\.|
          192\.168\.|
          169\.254\.|
          172\.(?:1[6-9]|2\d|3[01])\.|
          ::1\z|
          f[cd]|
          fe[89ab]
        )
      /ix

      # The closed set of client-IP resolution strategies accepted in
      # site.network.trusted_proxy.mode. Anything else is an operator typo:
      # .trusted_proxy_mode canonicalizes case, then falls back to 'filter' with
      # a warning rather than defaulting through the unknown value silently
      # (#4087). Module scope for the same two reasons as the regex above — it
      # stays lexically visible to the singleton methods in `class << self`, and
      # specs can assert against the set rather than restating it.
      TRUSTED_PROXY_MODES = %w[filter depth].freeze

      class << self
        # Build locale map for Otto::Locale::Middleware
        #
        # Creates a hash mapping locale codes to language names for all
        # supported locales. Uses English locale file names as the source.
        #
        # @return [Hash<String, String>] Locale code to language name mapping
        def build_available_locales
          # Map of locale codes to language names
          # This could be loaded from locale files in the future
          locale_names = {
            'ar' => 'العربية',
            'bg' => 'Български',
            'ca_ES' => 'Català',
            'cs' => 'Čeština',
            'da_DK' => 'Dansk',
            'de' => 'Deutsch',
            'de_AT' => 'Deutsch (Österreich)',
            'el_GR' => 'Ελληνικά',
            'en' => 'English',
            'eo' => 'Esperanto',
            'es' => 'Español',
            'fr_CA' => 'Français (Canada)',
            'fr_FR' => 'Français (France)',
            'he' => 'עברית',
            'hu' => 'Magyar',
            'it_IT' => 'Italiano',
            'ja' => '日本語',
            'ko' => '한국어',
            'mi_NZ' => 'Te Reo Māori',
            'nl' => 'Nederlands',
            'pl' => 'Polski',
            'pt_BR' => 'Português (Brasil)',
            'pt_PT' => 'Português (Portugal)',
            'ru' => 'Русский',
            'sl_SI' => 'Slovenščina',
            'sv_SE' => 'Svenska',
            'tr' => 'Türkçe',
            'uk' => 'Українська',
            'vi' => 'Tiếng Việt',
            'zh' => '中文',
          }

          # Build locale map from supported locales, adding primary
          # language code entries for regional variants. This ensures
          # that when Otto::Locale::Middleware extracts "it" from
          # Accept-Language "it-IT", it finds a valid locale even
          # though the canonical code is "it_IT".
          locales = {}
          OT.supported_locales.each do |locale|
            locales[locale] = locale_names.fetch(locale, locale)

            # Add primary language code fallback (e.g. "it" for "it_IT")
            # only if no locale with that primary code is already present
            primary            = locale.split('_').first
            locales[primary] ||= locales[locale] unless locales.key?(primary)
          end
          locales
        end

        # Normalize fallback_locale config keys from BCP 47 hyphens (fr-CA)
        # to POSIX underscores (fr_CA) that Otto expects. Values are already
        # in underscore format.
        def normalize_fallback_keys(raw)
          return nil unless raw.is_a?(Hash) && !raw.empty?

          raw.each_with_object({}) do |(key, chain), normalized|
            normalized[key.to_s.tr('-', '_')] = chain
          end
        end

        # Build the Otto security config handed to IPPrivacyMiddleware.
        #
        # This is the SINGLE source of truth that translates the YAML
        # site.network.trusted_proxy block into an Otto::Security::Config. Otto
        # 2.3.0 hosts all client-IP / trusted-proxy resolution (CIDR-walk and
        # count-based depth), so Onetime no longer carries a parallel
        # ConfigureTrustedProxy Rack monkeypatch or a ClientIpHelpers depth
        # walker — this method is the whole of the translation.
        #
        # When trusted proxy support is disabled the config carries an empty
        # trust list, which leaves the middleware in its default
        # direct-connection mode (REMOTE_ADDR is the client) — correct for
        # deployments not behind a proxy.
        #
        # The returned config also enables full IP masking (mask_private_ips)
        # so the single universal IPPrivacyMiddleware mount masks private/
        # localhost addresses too — the behavior the per-router
        # enable_full_ip_privacy! calls used to provide before they were
        # removed in favor of one mount.
        #
        # Modes (site.network.trusted_proxy.mode):
        #   - filter (default): CIDR-walk. Trusts the RFC1918/loopback/link-local
        #     PRIVATE_PROXY_RANGES regex PLUS every entry in `cidrs` (real IPAddr
        #     CIDR containment via add_trusted_proxy). Otto::Utils.resolve_client_ip
        #     walks the forwarded chain from the right (nearest proxy first),
        #     skips trusted hops and returns the first non-proxy entry; entries
        #     left of it are never selected. A client whose own address is in a
        #     trusted range is skipped as a hop too, so for private clients the
        #     edge must overwrite X-Forwarded-For rather than append (otto 2.13,
        #     delano/otto#292). An entry that is not an address (`unknown`, an
        #     empty field) ends the walk with NO client IP: otto.client_ip stays
        #     absent and otto.ip_match denies every range.
        #   - depth: count-based. Trusts the last N hops, counting the
        #     connecting peer as hop 1: Onetime depth N maps DIRECTLY to otto
        #     trusted_proxy_depth = N (otto's chain[-(N+1)] index already
        #     accounts for the appended REMOTE_ADDR — see delano/otto#228's
        #     migration-guide correction; the former `+ 1` here reproduced the
        #     deleted walker's off-by-one). Mutually exclusive with
        #     add_trusted_proxy.
        #
        # The mode itself is read through .trusted_proxy_mode, which owns the
        # 'filter' default, canonicalizes case, and warns on an unrecognized
        # value instead of letting it fall through the `else` branch below
        # unannounced (#4087).
        #
        # Header (site.network.trusted_proxy.header): in depth mode otto 2.3.1
        # counts hops from the configured forwarded header — 'X-Forwarded-For'
        # (default), RFC 7239 'Forwarded', or 'Both' — wired straight through to
        # Otto::Security::Config#trusted_proxy_header (otto#150). The setter
        # validates the value and raises on a typo, so a bad header fails the
        # boot loudly rather than silently resolving from the wrong source.
        #
        # Since otto 2.10 the header also pins Rack::Request.forwarded_priority
        # process-wide (otto#252): 'X-Forwarded-For' => [:x_forwarded],
        # 'Forwarded' => [:forwarded], 'Both' => both. That keeps Rack's
        # host/port/proto resolution on the same family otto resolves client
        # IPs from, so a client-supplied RFC 7239 `Forwarded` header (which
        # Caddy passes through unmanaged) cannot outrank the proxy-managed
        # X-Forwarded-* family in request.host. The header is therefore set on
        # EVERY path through this method, including trust disabled, where it is
        # forced to the X-Forwarded-For default. Filter/CIDR-walk mode reads
        # the X-Forwarded-For family only, so otto 2.10 rejects 'Forwarded' or
        # 'Both' there at configuration time; the check below reports that
        # against the site.network.trusted_proxy keys before otto's own
        # message would.
        #
        # Always returns a config (never nil): when no proxy is declared it
        # carries mask_private_ips with an empty trust list, so private/localhost
        # masking still applies to direct-connect deployments.
        #
        # @return [Otto::Security::Config]
        def ip_privacy_security_config
          config = Otto::Security::Config.new

          # Mask private/localhost IPs too, always. With one universal mount this
          # is what the removed router-level enable_full_ip_privacy! calls
          # provided — and those ran unconditionally, so masking must hold even
          # for direct-connect deployments that declare no reverse proxy.
          # Otherwise RFC1918/localhost client addresses would leak unmasked into
          # session metadata, rate-limit keys, and logs.
          config.ip_privacy_config.mask_private_ips = true

          # Country-level geo resolution. Otto::Privacy::Config#geo_enabled
          # already defaults true, but set it explicitly so this can't silently
          # regress if that default changes. Enabling geo trusts nothing on its
          # own: CDN provider headers (CF-IPCountry et al.) are only READ when
          # geo_headers_trusted? passes — filter mode with a matched trusted-proxy
          # CIDR — and otherwise the country resolves to Otto's '**' unknown.
          config.ip_privacy_config.geo_enabled = true

          # Optional local MaxMind country DB for deployments without a
          # geo-tagging CDN (direct-connect, or trusted_proxy depth mode where
          # header geo is never honored). Works in ALL modes. geo_db_path= does
          # not build the reader itself (that is configure_ip_privacy's job, and
          # a bare Otto::Security::Config has no access to it), so build it here —
          # a bad path / missing maxmind-db gem then fails at boot, not per
          # request. Requires the optional 'maxmind-db' gem; inert by default
          # (site.network.geo.db_path is unset).
          geo_db_path = OT.conf.get('site.network.geo.db_path', nil).to_s.strip
          unless geo_db_path.empty?
            config.ip_privacy_config.geo_db_path = geo_db_path
            config.ip_privacy_config.load_geo_database!
          end

          # No declared reverse proxy means no hop to trust: leave the proxy list
          # empty so the middleware resolves the client from REMOTE_ADDR (and
          # still masks it per the flag above). The forwarding family is still
          # pinned: with no trust configured otto leaves the forwarded carriers
          # in the env for Rack to read, and Rack's own default prefers RFC
          # 7239 `Forwarded` over X-Forwarded-*. Forcing the X-Forwarded-For
          # family here (ignoring any stale `header` value, which the config
          # documents as inert while `enabled` is false) means request.host
          # can only ever resolve from Host: or the proxy-managed
          # X-Forwarded-Host, and StripForwardedHost deletes the latter.
          unless trusted_proxy_enabled?
            config.trusted_proxy_header = DEFAULT_TRUSTED_PROXY_HEADER
            return config
          end

          # Mode comes from the shared reader — it is the one
          # key in this block that a second consumer (the admin-isolation
          # posture line) also reads, and it is the one that gets defaulted and
          # validated. See .trusted_proxy_mode.
          mode = trusted_proxy_mode

          header = OT.conf.get('site.network.trusted_proxy.header', nil).to_s.strip
          header = DEFAULT_TRUSTED_PROXY_HEADER if header.empty?

          # otto 2.10 raises on this combination too, but names its own
          # setters; report it against the keys the operator actually edits.
          #
          # `mode` here is the RESOLVED value, so an unrecognized spelling has
          # already fallen back to 'filter' (see .trusted_proxy_mode). Name the
          # value the operator actually wrote when it is not the one in force —
          # otherwise the message tells someone who typed `mode: dept` to "set
          # mode to 'depth'", which is what they believe they did, and the typo
          # never appears.
          if mode != 'depth' && !header.casecmp?(DEFAULT_TRUSTED_PROXY_HEADER)
            configured_mode = OT.conf.get('site.network.trusted_proxy.mode', nil).to_s.strip
            mode_note       = if configured_mode.empty? || configured_mode.downcase == mode
                                "mode=#{mode}"
                              else
                                "mode #{configured_mode.inspect} is not a recognized " \
                                  "value and resolved to #{mode.inspect}"
                              end

            raise ArgumentError,
              "[MiddlewareStack] site.network.trusted_proxy.header #{header.inspect} " \
              "requires mode=depth (#{mode_note}): filter mode resolves client IPs " \
              'from the X-Forwarded-For family only and never reads RFC 7239 ' \
              "Forwarded. Set trusted_proxy.mode to 'depth' or remove the header " \
              'setting.'
          end

          # Read here rather than in the filter branch: depth mode needs it to
          # tell the operator their setting is inert (below).
          geo_header = OT.conf.get('site.network.geo.header', nil).to_s.strip

          # Which forwarded header depth mode counts hops from (otto#150), and
          # since otto 2.10 which family Rack::Request.forwarded_priority is
          # pinned to; the setter canonicalizes and raises on an unrecognized
          # value, so a typo fails the boot rather than silently mis-resolving.
          config.trusted_proxy_header = header

          if mode == 'depth'
            ots_depth                  = OT.conf.get('site.network.trusted_proxy.depth', nil).to_i.clamp(1, 10)
            # Direct mapping — no +1. Otto's chain is XFF + [REMOTE_ADDR] with
            # the client at chain[-(N+1)], so depth N already means "N proxy
            # hops counting the connecting peer as hop 1" — exactly what the
            # operator-facing `depth: N` documents (1 = single reverse proxy).
            # The former otto#151 `+ 1` remap reproduced an off-by-one of the
            # deleted ClientIpHelpers walker: honest documented-topology
            # requests hit otto's short-chain fallback and resolved the PROXY
            # address, and one forged leftmost XFF entry got selected as the
            # client. Mutually exclusive with add_trusted_proxy — do NOT also
            # register CIDRs (otto raises).
            config.trusted_proxy_depth = ots_depth

            # Depth mode never satisfies otto's geo_headers_trusted?, so NO geo
            # header is honored here — not the operator's, not the built-in
            # vendor ones (CF-IPCountry et al.). Country resolves to otto's '**'
            # unknown for every request unless a local MaxMind DB is configured.
            # Warn, don't raise: an inert setting is not a deploy blocker, and
            # passing geo_header through to otto would not be a fix — otto 2.8
            # raises on depth + geo_header, turning this into a boot failure.
            #
            # warn_once: every Application subclass builds its own Rack stack
            # and calls through here, so an unguarded warning repeats once per
            # app (seven at present) and reads like seven distinct problems.
            if !geo_header.empty?
              warn_once :geo_header_under_depth,
                "[MiddlewareStack] site.network.geo.header #{geo_header.inspect} " \
                '(GEO_HEADER) is IGNORED under trusted_proxy.mode=depth — geo headers ' \
                'are only trusted in filter mode, where a matched trusted-proxy CIDR ' \
                'proves the header came from the edge. Use site.network.geo.db_path ' \
                '(GEO_DB_PATH, a local MaxMind .mmdb — works in all modes) for ' \
                'depth-mode country data, or switch to filter mode.'
            elsif geo_db_path.empty?
              warn_once :geo_inert_under_depth,
                '[MiddlewareStack] trusted_proxy.mode=depth resolves country to ' \
                "'**' for all requests: geo headers are never trusted under depth. " \
                'Set site.network.geo.db_path (GEO_DB_PATH) for country data, or ' \
                'ignore this if you do not use geo.'
            end
          else
            # filter / CIDR-walk: trust the private proxy ranges plus any
            # operator-configured public CIDRs (e.g. a CDN's egress ranges).
            config.add_trusted_proxy(PRIVATE_PROXY_RANGES)
            Array(OT.conf.get('site.network.trusted_proxy.cidrs', nil)).each do |cidr|
              next if cidr.to_s.strip.empty?

              config.add_trusted_proxy(cidr.to_s.strip)
            end

            # Optional operator-configured geo header, checked BEFORE the built-in
            # CDN provider headers. Filter mode ONLY: geo headers are honored just
            # when geo_headers_trusted? passes (trusted_proxies configured — never
            # true in depth mode), and setting geo_header under depth would trip
            # Otto's depth/geo_header boot conflict. Depth-mode geo uses geo.db_path
            # and warns about this setting above.
            config.ip_privacy_config.geo_header = geo_header unless geo_header.empty?
          end

          config
        end

        # Emit an operator warning at most once per process, keyed by +tag+.
        # Boot-time config warnings are per-deployment facts, not per-app ones,
        # but the stack is built once per Application subclass — without this
        # the operator reads the same sentence seven times and learns to skip
        # it. Reset with .reset_warn_once! in specs.
        #
        # @param tag [Symbol] dedupe key
        # @param message [String] the warning
        # @return [void]
        def warn_once(tag, message)
          @warned_once ||= {}
          return if @warned_once[tag]

          @warned_once[tag] = true
          OT.lw message
        end

        # Clear the warn_once ledger. Specs only — a process that has booted
        # has no reason to re-announce its config.
        #
        # @return [void]
        def reset_warn_once!
          @warned_once = {}
        end

        # Whether the deployment has declared a trusted reverse proxy in front
        # of the app (site.network.trusted_proxy.enabled). Gate for the single
        # IP-resolution path: the universal IPPrivacyMiddleware mount, configured
        # from ip_privacy_security_config (above). There is no longer a separate
        # Otto-router trust list or Rack monkeypatch to keep in agreement —
        # otto 2.3.0 resolves the client IP once into env['otto.client_ip'].
        #
        # @return [Boolean]
        def trusted_proxy_enabled?
          OT.conf.get('site.network.trusted_proxy.enabled', nil) == true
        end

        # How the client IP is resolved when a trusted proxy IS declared
        # (site.network.trusted_proxy.mode). The SINGLE Ruby reader for this
        # setting: ip_privacy_security_config branches on it to configure otto,
        # and AdminNetworkIsolation#trusted_proxy_posture reports it on the boot
        # line operators are told to read. Those two used to dig the config
        # independently with different expressions, which is how a deployment
        # could run filter while its boot log announced `mode=Depth` (#4087).
        #
        # The 'filter' default lives HERE and nowhere else in Ruby. The ERB
        # default in etc/defaults/config.defaults.yaml stays as operator
        # documentation, but nothing depends on it having been applied — OT.conf
        # is also assembled programmatically (specs, embedders) and a modeless
        # trusted_proxy block must still resolve to a defined mode.
        #
        # DOWNCASE FIRST, THEN VALIDATE. `Depth` is an operator writing the same
        # setting in a different case, not a typo, and the sibling
        # trusted_proxy.header setting is already documented as "matched
        # case-insensitively and canonicalized" — canonicalizing case here keeps
        # the two halves of the same config block consistent. The unknown-value
        # WARN is reserved for values that are still unrecognized after
        # canonicalization (`dept`, `cidr`, garbage).
        #
        # BUT CANONICALIZING IS NOT SILENT. A second, distinct warning fires when
        # canonicalization CHANGED the operator's value while still landing on a
        # valid mode (`Depth`, `DEPTH`, ` depth `). Honouring those
        # is a genuine RUNTIME CHANGE on upgrade: before this reader existed the
        # branch was an exact `== 'depth'` test, so a mixed-case value ran FILTER.
        # Such a deployment now switches client-IP resolution to depth, which
        # counts hops from the right of the forwarded chain instead of walking
        # it against the trusted-proxy CIDRs — a different address, and a wrong
        # one if TRUSTED_PROXY_DEPTH does not match the real proxy topology.
        # (Forwarded-host trust is NOT a concern here: otto 2.8 records
        # env['otto.via_trusted_proxy'] in depth mode too, delano/otto#226,
        # pinned in try/integration/middleware/detect_host_ip_privacy_stack_try.rb.)
        # The operator must be TOLD their value was reinterpreted, not merely
        # obeyed. Exact-lowercase valid values stay silent — nothing changed for
        # them, and a warning on the correct spelling is noise. A rewritten
        # spelling that lands on the mode it already ran (`FILTER`, ` filter `)
        # gets a THIRD, milder warning that does not claim a behaviour change.
        #
        # WARN, DO NOT RAISE. The fallback is the SAFER mode: filter authenticates
        # each hop against a CIDR set, where depth trusts a hop count. Refusing
        # the boot would take a deployment offline over a log-adjacent setting
        # whose misreading already fails closed — the same reasoning #4062 applied
        # to the admin host allowlist, where a boot log line must never be the
        # thing that fails a boot. Silence is the only unacceptable option, since
        # the operator asked for something the app is not doing.
        #
        # warn_once: every Application subclass builds its own Rack stack and
        # reaches this reader, so an unguarded warning repeats once per app and
        # reads like several distinct problems.
        #
        # The .strip is belt-and-braces: YAML plain-scalar parsing already strips
        # whitespace out of the ERB interpolation, but OT.conf is also set
        # directly in specs and by embedders.
        #
        # @return [String] 'filter' or 'depth' — never any other value
        def trusted_proxy_mode
          default    = 'filter'
          configured = OT.conf.get('site.network.trusted_proxy.mode', nil).to_s
          raw        = configured.strip.downcase

          return default if raw.empty?

          unless TRUSTED_PROXY_MODES.include?(raw)
            warn_once :trusted_proxy_mode_unknown,
              "[MiddlewareStack] site.network.trusted_proxy.mode #{raw.inspect} " \
              '(TRUSTED_PROXY_MODE) is not a recognized mode — valid values are ' \
              "#{TRUSTED_PROXY_MODES.join(', ')}. Running mode=#{default}: the client IP " \
              'is resolved by walking the forwarded chain against the trusted-proxy ' \
              'CIDRs. Fix the value or unset it to silence this.'

            return default
          end

          # Valid, but not written the way the app stores it — say so. See the
          # CANONICALIZING IS NOT SILENT note above.
          #
          # TWO DISTINCT CASES, TWO DISTINCT TAGS. The old branch was an exact
          # `== 'depth'` test, so the ONLY spelling whose runtime behaviour moves
          # on upgrade is one that canonicalizes TO depth without having been
          # exactly `depth` already (`Depth`, `DEPTH`, `  depth  `). Every other
          # rewritten spelling (`FILTER`, `  filter  `) ran filter before and
          # runs filter now — telling that operator their client-IP resolution
          # CHANGED is false, and sharing a warn_once tag with the real case
          # would let a cosmetic rewrite in one Application subclass swallow the
          # behaviour-change warning for the next one.
          #
          # Compare against `configured`, not `configured.strip`: whitespace was
          # significant to the old exact match, so `  depth  ` ran filter then
          # and runs depth now — a behaviour change like any other misspelling.
          if raw == 'depth' && configured != 'depth'
            warn_once :trusted_proxy_mode_canonicalized,
              "[MiddlewareStack] site.network.trusted_proxy.mode #{configured.inspect} " \
              "(TRUSTED_PROXY_MODE) was canonicalized to #{raw.inspect}: running mode=#{raw}. " \
              'Earlier releases matched this setting literally and ran ' \
              "mode=#{default} for any other spelling, so upgrading with this value CHANGES " \
              'how the client IP is resolved. Write it as ' \
              "#{raw.inspect} exactly — lower case, no surrounding whitespace — to silence " \
              "this, or set it to #{default} to keep the previous behaviour."
          elsif raw != configured
            warn_once :trusted_proxy_mode_respelled,
              "[MiddlewareStack] site.network.trusted_proxy.mode #{configured.inspect} " \
              "(TRUSTED_PROXY_MODE) was canonicalized to #{raw.inspect}: running mode=#{raw}, " \
              'the same mode earlier releases ran for this value — client IP resolution is ' \
              "unchanged. Write it as #{raw.inspect} exactly — lower case, no surrounding " \
              'whitespace — to silence this.'
          end

          raw
        end

        def configure(builder, application_context: nil)
          logger = Onetime.get_logger('App')
          logger.debug 'Configuring common middleware',
            {
              application: application_context&.[](:name),
            }

          # Assume-HTTPS FIRST - normalizes the request scheme before any
          # downstream consumer reads it. Behind a TLS-terminating proxy that
          # does not forward X-Forwarded-Proto (e.g. Cloudflare Tunnel), this
          # marks the request as HTTPS so the Secure session cookie, the
          # mounted auth app's HttpOrigin check, CSRF, HSTS, and scheme
          # redirects all see a consistent scheme. Opt-in via
          # site.network.assume_https; strict no-op (and upgrade-only) when
          # off, so native Rack X-Forwarded-Proto handling is unaffected.
          builder.use Onetime::Middleware::AssumeHttps

          # IP Privacy - masks public IPs before logging/monitoring
          # Private/localhost IPs are automatically exempted for development
          # Uses Otto's privacy middleware as a standalone Rack component.
          #
          # The middleware needs a security config that knows which proxies to
          # trust; without one it treats REMOTE_ADDR (the ingress/proxy hop) as
          # the client and overwrites X-Forwarded-For with it, hiding the real
          # visitor IP from every downstream consumer (sessions,
          # identity resolution, the Colonel "current IP" panel). See
          # ip_privacy_security_config.
          ip_privacy_config = ip_privacy_security_config
          logger.debug 'Setting up IP Privacy middleware',
            {
              note: 'masks public and private IPs',
              trusted_proxy: trusted_proxy_enabled?,
            }
          builder.use Otto::Security::Middleware::IPPrivacyMiddleware, ip_privacy_config

          # Health endpoint access control - restrict to localhost/private networks
          logger.debug 'Setting up Health Access Control middleware'
          builder.use Onetime::Middleware::HealthAccessControl

          builder.use Rack::ContentLength
          builder.use Onetime::Middleware::StartupReadiness

          # Host detection and identity resolution (common to all apps)
          builder.use Rack::DetectHost, logger: Onetime.http_logger

          # Admin surface isolation - host allowlist (site.admin.allowed_hosts,
          # active by default, canonical anchors when unset) plus the optional
          # CIDR allowlist (site.admin.allowed_cidrs) for the Colonel surfaces
          # (/colonel + /api/colonel). Failing either ACTIVE gate returns a 404
          # (indistinguishable-from-absent); a strict no-op when both are
          # inactive.
          #
          # POSITION IS LOAD-BEARING — it sits between two upstream dependencies
          # and one downstream cost:
          #
          #   - BELOW IPPrivacyMiddleware, which installs the true-IP verdict
          #     matcher env['otto.ip_match'] (and the masked env['otto.client_ip']
          #     it falls back to): the CIDR gate must judge the
          #     trusted-proxy-resolved client IP, never a raw forwarding header.
          #   - BELOW Rack::DetectHost, which sets
          #     env[Rack::DetectHost.result_field_name]: the host gate reads the
          #     already-validated detected host. Mounted above DetectHost (where
          #     this was until #4062) the key is unset and the gate would deny
          #     every request it is asked to judge.
          #   - ABOVE Onetime::Session::RackStore (and CSRF/Security below it), so a denied
          #     admin request costs no session write or CSRF work.
          #
          # One consequence of running below StartupReadiness: during boot
          # /colonel now returns 503 rather than 404.
          logger.debug 'Setting up Admin Network Isolation middleware'
          builder.use Onetime::Middleware::AdminNetworkIsolation

          # Strip client-settable forwarded-authority headers (finding G-01,
          # defense in depth). Runs AFTER Rack::DetectHost — which has already
          # consumed X-Forwarded-Host / Forwarded under its own proxy-trust
          # gate and published the resolved host into the env — and AFTER
          # AdminNetworkIsolation, whose forwarded-host PROVENANCE rule keys on
          # the PRESENCE of these headers (host_provenance_trusted? rule (b)):
          # deleting them any earlier destroys the evidence that a detected
          # host was forwarded by an untrusted peer, and the admin gate would
          # admit exactly the spoof it exists to deny. From here down, every
          # LATER reader of Rack::Request#host (Rodauth's base_url, the
          # WebAuthn origin, any gem) sees the edge's real Host authority —
          # never a host the client forged. Nothing between DetectHost and
          # here reads request.host directly. Complemented at the Rack layer
          # by otto 2.10, which pins Rack::Request.forwarded_priority to the
          # family set in .ip_privacy_security_config ([:x_forwarded] unless
          # depth mode names RFC 7239 Forwarded) so a raw `Forwarded` header
          # (which Caddy passes through unmanaged) can never outrank the
          # proxy-managed X-Forwarded-* family in request.host, and by otto's
          # IPPrivacyMiddleware, which deletes every forwarded authority
          # carrier from an untrusted peer once proxy trust is configured.
          builder.use Onetime::Middleware::StripForwardedHost

          # Adds env['HTTP_X_REQUEST_ID']
          require 'middleware/request_id'
          builder.use Rack::RequestId, generator: -> { Familia.generate_trace_id }

          # Recover a parseable Content-Type for clients that send malformed
          # or duplicate Content-Type headers (e.g. legacy PHP clients that
          # set text/html before application/x-www-form-urlencoded). See
          # Onetime::Middleware::NormalizeContentType for the rationale.
          builder.use Onetime::Middleware::NormalizeContentType

          # Reject malformed multipart bodies with a 400 before ANYTHING
          # reads request params (#4283). Downstream, Otto's locale
          # middleware calls req.params on every request; a broken
          # multipart body raised from there surfaced as a 500 blamed on
          # an unrelated in-app frame, and a boundary-less or empty one
          # quietly produced no params at all. Valid multipart bodies are
          # parsed and memoized here so no later consumer re-reads the
          # stream. Must stay after NormalizeContentType (Content-Type
          # repair) and before Rack::Parser/session/locale.
          # Bound SAML bodies before any parser and isolate POST from cookies.
          builder.use Onetime::Middleware::SamlCallbackTransport::Boundary

          # Refuse an oversized request body before any parser buffers it, in
          # BYTES of the raw request body (request headers and the URL are
          # separate; SAML callbacks are emptied by the Boundary above and not
          # seen here). The default ceiling scales with the configured secret
          # size on a floor that clears the largest legitimate upload: a 2 MiB
          # custom domain image plus multipart overhead (update_domain_image.rb
          # MAX_IMAGE_BYTES). The x6 factor covers JSON's worst-case six-byte
          # \uXXXX escapes, so a maximum-length secret is never refused on the
          # wire. site.middleware.max_request_bytes overrides the ceiling and
          # must be a positive integer byte count: a non-positive value disables
          # the check, and a malformed value (e.g. "4MiB") is ignored for the
          # default so a typo cannot shrink the ceiling to a few bytes.
          secret_max        = OT.conf.get(%w[site secret_options content maximum_length], 10_000).to_i
          configured_cap    = OT.conf.get(%w[site middleware max_request_bytes], nil)
          max_request_bytes = Onetime::Middleware::RequestBodyLimit.resolve_max_bytes(configured_cap, secret_max)
          unless configured_cap.nil? || configured_cap.is_a?(Integer) || configured_cap.to_s.match?(/\A-?\d+\z/)
            warn_once :invalid_max_request_bytes,
              "[Security] Ignoring invalid site.middleware.max_request_bytes=#{configured_cap.inspect}; using #{max_request_bytes}"
          end
          builder.use Onetime::Middleware::RequestBodyLimit, max_bytes: max_request_bytes

          builder.use Onetime::Middleware::ValidateMultipart
          builder.use Rack::Parser, parsers: @parsers

          # Refuse a JSON number that no parameter can use, before the locale
          # middleware and the applications convert it. Directly below
          # Rack::Parser: it reads the values that one parsed.
          builder.use Onetime::Middleware::JsonNumberRange

          # Request store for the customer's organization memberships
          # (Onetime::MembershipSnapshot): the auth-phase organization load,
          # the bootstrap serializer and the session commit read them once.
          # Above Onetime::Session::RackStore so the store is still open when the
          # session commits on the way out, and above CookieTossing so that
          # one stays directly above the session.
          builder.use Onetime::Middleware::MembershipSnapshotContext

          # Cookie tossing (#4466, RISK-2026-08-14-COOKIE-TOSSING): refuses a
          # request that carries the session cookie more than once. Directly
          # above Onetime::Session::RackStore, so the refusal loads no session and its
          # 403 carries only the clears; below it, the session commit on the
          # way out set the first cookie's session again after them. Below
          # Rack::DetectHost (the clears are scoped to the host it resolved)
          # and SamlCallbackTransport::Boundary (which empties the Cookie
          # header of a SAML POST callback). Toggled by
          # site.middleware.cookie_tossing, like the Security components.
          cookie_tossing = Onetime::Middleware::Registry.fetch('CookieTossing')
          if OT.conf.get(['site', 'middleware', cookie_tossing[:key].to_s], nil)
            builder.use cookie_tossing[:klass]
          else
            warn_once :cookie_tossing_disabled,
              "[Security] CookieTossing protection DISABLED (site.middleware.#{cookie_tossing[:key]}=false)"
          end

          # Add session middleware early in the stack (before other middleware)
          session_config = Onetime.session_config

          builder.use Onetime::Session::RackStore,
            {
              secret: session_config['secret'],
              expire_after: session_config['expire_after'],
              key: session_config['key'],
              secure: session_config['secure'],
              same_site: session_config['same_site'].to_sym,
            }

          # Suppress session persistence for anonymous probe endpoints (#3997).
          # Must come after Onetime::Session::RackStore so env['rack.session.options']
          # already exists to be mutated. Exact, mount-aware path matching —
          # see Onetime::Middleware::SessionSkip.
          builder.use Onetime::Middleware::SessionSkip,
            skip_paths: session_config['skip_paths']

          # Serves a request outside the admin surfaces with the system roles
          # not in force when its sign-in is older than an admin session may
          # be. Below the session it reads, and above every reader of
          # Onetime::AdminReach.
          builder.use Onetime::Middleware::AdminSessionReach

          # Identity resolution middleware (after session)
          builder.use Onetime::Middleware::IdentityResolution

          # Entitlement preview context (after session): stashes the session's
          # preview keys in a Fiber-local consulted by the entitlement/limit
          # chokepoints (ADR-020)
          builder.use Onetime::Middleware::EntitlementPreviewContext

          # Impersonation context + read-only guard (after session): publishes
          # the colonel-impersonation marker as a Fiber-local for the bootstrap
          # serializer, expires it when past its own TTL, and enforces the
          # read-only positive list for the duration. Mounted next to the
          # entitlement-preview context because both are session-derived
          # request-scoped overlays with the same ensure-clear discipline.
          builder.use Onetime::Middleware::ImpersonationContext

          # Locale detection middleware (after session, before domain strategy)
          # Sets env['otto.locale'] based on URL param, session, Accept-Language header.
          # Otto 2.0 handles exact region matching (fr-FR → fr_FR) and fallback
          # chains natively via the fallback_locale option.
          logger.debug 'Setting up Locale detection middleware'
          available_locales = build_available_locales
          fallback_locale   = normalize_fallback_keys(OT.fallback_locale)
          builder.use Otto::Locale::Middleware,
            available_locales: available_locales,
            default_locale: OT.default_locale,
            fallback_locale: fallback_locale,
            debug: OT.debug?

          # I18n locale middleware (after Otto locale detection)
          # Resolves env['otto.locale'] to a locale I18n has (a primary code
          # such as "fr" becomes "fr_FR") and sets I18n.locale from it
          require 'middleware/i18n_locale'
          builder.use ::Middleware::I18nLocale, fallback_locale: fallback_locale

          # Domain strategy middleware (after identity)
          builder.use Onetime::Middleware::DomainStrategy, application_context: application_context

          # Public host rewrite (#4223). Opt-in via
          # site.network.public_host_rewrite; a pass-through when off. When
          # on, a request DomainStrategy classified :canonical, :subdomain or
          # :custom gets HTTP_HOST and SERVER_NAME set to the host
          # Rack::DetectHost resolved, so Rack::Request#host agrees with
          # env['onetime.display_domain'] for everything mounted below. Must
          # stay directly below DomainStrategy (it reads the classification)
          # and below StripForwardedHost (Rack reads X-Forwarded-Host ahead
          # of Host).
          builder.use Onetime::Middleware::PublicHostRewrite

          # Load the logger early so it's ready to log request errors
          # Only add middleware if HTTP logging config exists and is enabled
          http_logging_conf = Onetime.logging_conf&.dig('http')
          if http_logging_conf && http_logging_conf['enabled'] != false
            logger.debug 'Setting up RequestLogger middleware'
            builder.use Onetime::Application::RequestLogger, http_logging_conf
          end

          # Error Monitoring Integration — Sentry exception tracking.
          #
          # Config intent (Onetime.d9s_enabled, set from diagnostics config in
          # Config.after_load) is the ONLY mount condition. Stack composition
          # must stay a pure function of config — the contract
          # middleware_manifest_spec.rb enforces — so no build-time reads of
          # SDK runtime state (defined? / Sentry.initialized?): those made the
          # stack shape depend on whether SetupDiagnostics had run yet, i.e.
          # on boot order in production and suite order under test. Runtime
          # uncertainty belongs at request time, and the SDK already handles
          # it: CaptureExceptions#call passes straight through while
          # Sentry.initialized? is false, so mounting before (or without)
          # SetupDiagnostics is harmless. The require is idempotent and fails
          # loudly here if diagnostics is enabled but the gem is missing.
          Onetime.with_diagnostics do |diagnostics_conf|
            logger.debug 'Sentry enabled',
              {
                config: diagnostics_conf,
              }
            require 'sentry-ruby'
            builder.use ::Sentry::Rack::CaptureExceptions
          end

          # Retry-After header for throttled (429) responses. Both routing
          # stacks stash the delay in env via ErrorCorrelation; neither can set
          # a response header from where it builds the error body. Mounted here
          # so Otto apps and the Roda /auth app get identical back-off headers.
          logger.debug 'Setting up Retry-After header middleware'
          builder.use Onetime::Middleware::RetryAfterHeader

          # Stable `code` / `code_scope` on session-authentication 401s. Otto
          # renders that body inside the gem from the failure string alone, so
          # the typed evaluator reason is carried across here (#4462). The same
          # pass adds the `WWW-Authenticate` challenge to every coded 401 and
          # rewrites a `verification_unavailable` refusal to 503 with its own
          # `Retry-After` (#4469), so it does not depend on RetryAfterHeader's
          # stash. Mounted beside RetryAfterHeader for the same reason it
          # exists.
          logger.debug 'Setting up session failure code middleware'
          builder.use Onetime::Middleware::SessionFailureCode

          # `Cache-Control: private, no-store` on every /api response that set
          # no policy of its own (RISK-2026-09-19-03). Here, inside the two
          # above, so the 401 they annotate and the 429/503 they stamp get it
          # too; a no-op for every mount that is not under /api.
          logger.debug 'Setting up API cache policy middleware'
          builder.use Onetime::Middleware::ApiCachePolicy

          # CSRF Response Header - MUST be before Security middleware so that
          # 403 responses from AuthenticityToken also get a fresh masked token.
          logger.debug 'Setting up CSRF Response Header middleware'
          builder.use Onetime::Middleware::CsrfResponseHeader

          # Security Middleware Configuration
          # Configures security-related middleware components based on application settings
          logger.debug 'Setting up Security middleware'
          builder.use Onetime::Middleware::Security
        end
      end
    end
  end
end
