# lib/onetime/middleware/cookie_tossing.rb
#
# frozen_string_literal: true

require 'rack/protection'

require_relative '../../middleware/detect_host'

module Onetime
  module Middleware
    # Bind Rack::Protection::CookieTossing to the application's session cookie
    # and clear rejected cookies for the browser-facing host and parent domains
    # (#4466, RISK-2026-08-14-COOKIE-TOSSING).
    #
    # What the gem does (rack-protection 4.2.2, cookie_tossing.rb): `bad_cookies`
    # parses the raw Cookie header with `Rack::Utils.parse_query(header, ';,')`
    # and refuses the request when the session cookie NAME appears more than
    # once, or appears percent-encoded (`Rack::Utils.unescape(k) ==
    # session_key`). The reaction is `deny`: a 403 with a text/plain
    # "Forbidden" body, and the response carries a Set-Cookie clearing the
    # offending name for every prefix of the request path, with the request
    # host as the cookie domain (`empty_cookie`: value '', domain, path,
    # expires Time.at(0)). The downstream app never runs. A request with one
    # session cookie passes through unchanged.
    #
    # That clear alone is host-scoped, and a tossed cookie is by nature set
    # with a parent `Domain=` attribute (the sibling host can set nothing
    # else that this host would receive), so the gem's clear would leave the
    # planted cookie in place and the browser blocked with 403 until it
    # expired. #remove_bad_cookies below therefore also emits the same empty
    # cookie for every parent domain of the request host that has at least
    # two labels (`eu.example.com` clears `example.com` too; `a.b.example.com`
    # clears `b.example.com` and `example.com`), for the same path prefixes.
    # One refused request clears both the planted cookie and the legitimate
    # host cookie; the next request carries no session cookie, gets a fresh
    # session, and the user signs in again. That is the recovery path. It is
    # not public-suffix aware on purpose: a browser ignores a Set-Cookie whose
    # Domain is a public suffix, so emitting one is harmless, and a suffix
    # list is not worth carrying for it. IP-literal and single-label hosts
    # get the host clear only. Nothing is widened: cookies are cleared only
    # on a response that already refuses the request.
    #
    # The request host here is the one Rack::DetectHost resolved, the host
    # the browser addressed, and Rack's own host only when nothing was
    # detected (localhost, an IP literal). Behind a proxy that rewrites
    # `Host` to its origin target, Rack's host is that target, and a clear
    # scoped to it never reaches the browser's cookies.
    #
    # The gem asks for the names twice: before the application runs, and for
    # the clears after it. Rack::UTF8Sanitizer, which runs below, rewrites the
    # Cookie header and makes a `;` of each comma, so the second answer could
    # name a cookie that the browser does not have, and a request that passed
    # would get the clears. #bad_cookies decides once per request, from the
    # header as it arrived, and keeps the answer in the request environment.
    #
    # The clears are one Set-Cookie per name, domain and path, and the request
    # supplies all three: the session name has thousands of percent-encoded
    # spellings, and a Host header or a path can have thousands of labels or
    # segments. So one refusal has at most MAX_CLEARS of them. The paths and
    # the domains have limits of their own, and the names share what is left:
    # a browser with one path and two domains gets the clears for 256 names in
    # one response, more than it keeps for a site. With more names than that,
    # each refusal clears some, until the request passes. The refusal itself
    # has no limit: every repeated or encoded name gets the 403.
    #
    # A cookie on a path or a domain past its limit is not cleared, and a URL
    # that the browser sends it to stays refused until it expires. No route
    # of the application is that deep.
    #
    # Cookie detection has three application-specific details:
    #
    # 1. The cookie name. The gem's `session_key` option shares its name with
    #    Base's env-key option and defaults to 'rack.session', but here it
    #    means the COOKIE name. Ours is `site.session.key`, the value
    #    MiddlewareStack hands Onetime::Session::RackStore, so it is read from the same
    #    accessor (Onetime.session_config) and the two cannot disagree.
    #
    # 2. Malformed cookie names. The gem compares every OTHER cookie's name
    #    percent-decoded (`Rack::Utils.unescape(k) == session_key`), and
    #    `Rack::Utils.unescape` raises ArgumentError on an invalid escape such
    #    as a bare `%`. A stray `%=x` cookie from some other application on
    #    the host would turn every request into a 500. Here a name that
    #    cannot be decoded is simply not the session key: the request is
    #    neither refused nor failed, the same as any other unrelated cookie.
    #
    # 3. Cookie boundaries. The gem splits the header at `;` and at `,`. A
    #    browser separates cookies with `;` only and sends a comma as part of
    #    the value, and Rack::Utils.parse_cookies_header, the reader behind
    #    the session's Rack::Request#cookies, splits the same way. Text after
    #    a comma is therefore a cookie that neither the browser nor the
    #    session has: some other application's `theme=,onetime%2Esession=1`
    #    would be refused on every request, with clears for a name the
    #    browser does not store. The gem's parse is also Rack's query parser,
    #    which raises past 4,096 pieces, and nothing above this middleware
    #    handles an error (the client gets an empty 500). Here cookies are
    #    separated at `;` only, by a split with no limit that reads the
    #    header as bytes, so every header is checked and none raises. Names
    #    and repeats are counted as the gem counts them.
    #
    #    One comma does separate cookies: a request with several Cookie lines
    #    reaches Rack as one header, joined with a comma by the web server.
    #    A browser sends one line, but another client or a front end may not.
    #    `onetime.session=A; x=1` and `onetime.session=B` then read as the
    #    session A and a cookie x, and the repeat is lost. The two readings
    #    of such a header cannot be told apart, so a session cookie beside a
    #    comma that is followed by the session name with a session id is a
    #    repeat too. Only a session id counts there: the values of other
    #    applications do not have one, unless a site on the same parent
    #    domain puts it there to get the request refused, as it could while
    #    every comma separated cookies.
    #
    # In rack-protection 4.2.1, the middleware instance retained rejected names
    # between requests. Version 4.2.2 passes the request environment to
    # `bad_cookies(env)`, so this class no longer duplicates the middleware
    # instance to isolate requests.
    #
    # Where it runs: in the universal stack directly above Onetime::Session::RackStore
    # (lib/onetime/application/middleware_stack.rb), so a refused request
    # never loads or commits a session. Mounted below the session middleware
    # (inside Onetime::Middleware::Security, until the #4223 review), the
    # refusal ran after Rack had picked the first of the repeated values and
    # the session it named was loaded; the commit on the way back out then
    # set that session's cookie again, after the clears. A browser applies
    # Set-Cookie in order, so it kept the first cookie's session as its host
    # cookie: a planted cookie sent first (a longer Path sorts it ahead)
    # survived the refusal meant to remove it.
    class CookieTossing < Rack::Protection::CookieTossing
      # The cookie name when Onetime.session_config cannot be asked (a
      # standalone unit context). Same literal as Onetime::Session::RackStore's default
      # and boot.rb's SESSION_DEFAULTS.
      DEFAULT_SESSION_KEY = 'onetime.session'

      # The most clears that one refusal sends, and the most paths and domains
      # (the request host included) among them. The product of the last two is
      # not above the first, so there is always room for one name. See the
      # class comment.
      MAX_CLEARS          = 512
      MAX_CLEARED_PATHS   = 16
      MAX_CLEARED_DOMAINS = 32

      # A browser ignores a Path attribute above 1,024 bytes (RFC 6265bis).
      # Only a cookie that was set without one, from a URL as long as that,
      # has a longer path, and it counts as past the limit.
      MAX_CLEARED_PATH_BYTES = 1024

      # The longest DNS name, without its final dot. A browser cannot have
      # addressed a longer host, so there is no cookie to clear for it.
      MAX_HOST_BYTES = 253

      # The start of a path, up to its last segment that gets a clear. The
      # root is one of the paths, so the segments are one fewer. A trailing
      # slash stays only when the whole path is within the limit.
      CLEARED_PATH_HEAD = %r{\A/*[^/]*(?:/+[^/]+){0,#{MAX_CLEARED_PATHS - 2}}(?:/+\z)?}n
      private_constant :CLEARED_PATH_HEAD

      # A cookie name with a session id (Onetime::Session::Sidecar::SID_FORMAT)
      # after a comma. Read from the header as bytes.
      JOINED_SESSION_COOKIE = /,[ \t]*([^=;,\s]+)=[a-f0-9]{64}/n
      private_constant :JOINED_SESSION_COOKIE

      # Where #bad_cookies keeps its answer for the request.
      BAD_COOKIES_KEY = 'onetime.cookie_tossing.bad_cookies'
      private_constant :BAD_COOKIES_KEY

      def initialize(app, options = {})
        options                 = options.dup
        options[:session_key] ||= configured_session_key
        super
      end

      # The names to refuse, decided once per request; see the class comment.
      def bad_cookies(env)
        env[BAD_COOKIES_KEY] ||= find_bad_cookies(env['HTTP_COOKIE'].to_s.b)
      end

      # The gem's clear (host-scoped, one per path prefix) plus the same clear
      # for each parent domain of the request host, within the limits; see the
      # class comment.
      def remove_bad_cookies(request, response)
        names = bad_cookies(request.env)
        return if names.empty?

        paths   = cookie_paths(request.path)
        domains = clear_domains(clear_host(request))
        return if paths.empty? || domains.empty?

        names = names.first(MAX_CLEARS / (paths.size * domains.size))
        domains.each do |domain|
          names.each do |name|
            paths.each { |path| response.set_cookie(name, empty_cookie(domain, path)) }
          end
        end
      end

      # The gem's path prefixes, shortest first, within the limits. The path is
      # cut before the gem walks it: the prefixes of a long path take the
      # square of its length.
      #
      # @param path [String, nil]
      # @return [Array<String>]
      def cookie_paths(path)
        super(path.to_s.b[CLEARED_PATH_HEAD]).select { |prefix| prefix.bytesize <= MAX_CLEARED_PATH_BYTES }
      end

      # The host and its parent domains, within the limits. Of too many
      # parents the shortest stay: any site below the registered domain can
      # plant a cookie there.
      #
      # @param host [String, nil]
      # @return [Array<String, nil>]
      def clear_domains(host)
        return [] if host.to_s.delete_suffix('.').bytesize > MAX_HOST_BYTES

        [host, *parent_domains(host).last(MAX_CLEARED_DOMAINS - 1)]
      end

      # The host Rack::DetectHost resolved, or Rack's host when it resolved
      # none; see the class comment.
      #
      # @param request [Rack::Request]
      # @return [String, nil]
      def clear_host(request)
        detected = request.get_header(Rack::DetectHost.result_field_name).to_s
        detected.empty? ? request.host : detected
      end

      # Every proper suffix of `host` with at least two labels, longest first.
      # Empty for an IP literal (v4 or v6) and for a single-label host.
      #
      # @param host [String, nil]
      # @return [Array<String>]
      def parent_domains(host)
        name = host.to_s.downcase.delete_suffix('.')
        return [] if name.empty? || name.include?(':') || name.match?(/\A[0-9.]+\z/)

        labels = name.split('.')
        return [] if labels.size < 3 || labels.any?(&:empty?)

        (1..(labels.size - 2)).map { |i| labels[i..].join('.') }
      end

      private

      # The gem's check, with cookies separated at `;` only, malformed names
      # tolerated and joined Cookie lines read.
      #
      # @param header [String] the raw Cookie header, as bytes
      # @return [Array<String>]
      def find_bad_cookies(header)
        cookies = cookie_values(header)
        names   = cookies.filter_map do |name, value|
          name if (name == session_key && Array(value).size > 1) ||
                  (name != session_key && decoded_name(name) == session_key)
        end
        cookies.key?(session_key) ? names | joined_session_names(header) : names
      end

      # Each cookie name with its value, or with an Array of values when the
      # name repeats: the Hash the gem's parse builds, from cookies separated
      # at `;` only. The spaces after a separator are not part of the name.
      # See the class comment.
      #
      # @param header [String] the raw Cookie header, as bytes
      # @return [Hash{String => String, Array, nil}]
      def cookie_values(header)
        header.split(';').each_with_object({}) do |cookie, cookies|
          cookie = cookie.sub(/\A +/, '')
          next if cookie.empty?

          name, value   = cookie.split('=', 2)
          seen          = cookies[name]
          cookies[name] = if seen.is_a?(Array)
                            seen << value
                          elsif seen
                            [seen, value]
                          else
                            value
                          end
        end
      end

      # The spellings of the session cookie name that follow a comma with a
      # session id: the start of a second Cookie line. See the class comment.
      #
      # @param header [String] the raw Cookie header, as bytes
      # @return [Array<String>]
      def joined_session_names(header)
        header.scan(JOINED_SESSION_COOKIE).flatten.uniq.select do |name|
          name == session_key || decoded_name(name) == session_key
        end
      end

      # nil for a name that is not valid percent-encoding: never the session key.
      def decoded_name(name)
        Rack::Utils.unescape(name)
      rescue ArgumentError
        nil
      end

      def configured_session_key
        key = Onetime.session_config['key'] if Onetime.respond_to?(:session_config)
        key.to_s.empty? ? DEFAULT_SESSION_KEY : key
      rescue StandardError
        DEFAULT_SESSION_KEY
      end
    end
  end
end
