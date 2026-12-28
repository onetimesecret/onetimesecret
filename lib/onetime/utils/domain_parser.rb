# lib/onetime/utils/domain_parser.rb
#
# frozen_string_literal: true

require 'concurrent/map'
require 'ipaddr'
require 'public_suffix'
require 'uri'

module Onetime
  module Utils
    # Centralized hostname parsing and comparison utilities.
    #
    # Provides secure hostname validation methods that properly respect
    # domain boundaries using the PublicSuffix gem. This prevents security
    # issues like matching `attacker-example.com` when checking for `example.com`.
    #
    # Uses a thread-safe Concurrent::Map cache for PublicSuffix parsing results
    # to avoid repeated parsing of the same domains (typical production load:
    # 1000+ custom domains, ~350KB cache memory).
    #
    # @example Exact hostname comparison
    #   DomainParser.hostname_matches?('example.com', 'example.com')     # => true
    #   DomainParser.hostname_matches?('EXAMPLE.COM:443', 'example.com') # => true
    #   DomainParser.hostname_matches?('sub.example.com', 'example.com') # => false
    #
    # @example Subdomain checking
    #   DomainParser.hostname_within_domain?('sub.example.com', 'example.com')      # => true
    #   DomainParser.hostname_within_domain?('attacker-example.com', 'example.com') # => false
    #
    module DomainParser
      # Maximum allowed hostname length (per RFC 1035)
      MAX_HOSTNAME_LENGTH = 253

      # Maximum allowed subdomain depth to prevent abuse
      MAX_SUBDOMAIN_DEPTH = 10

      # Maximum cache entries before eviction (memory budget: ~1.5MB at 1500 bytes/entry)
      MAX_CACHE_SIZE = 1000

      # Thread-safe cache for PublicSuffix::Domain objects.
      # Lock-free reads, safe concurrent writes via Concurrent::Map.
      @parse_cache = Concurrent::Map.new

      # Non-network URI schemes that should not be parsed as hostnames.
      # These use "scheme:data" format without "://" and could be mistaken
      # for "hostname:port" if not explicitly blocked.
      NON_NETWORK_SCHEMES = %w[
        data javascript mailto tel sms geo magnet bitcoin
        callto facetime skype slack spotify steam
      ].freeze

      class << self
        # Extracts and normalizes a hostname from various input formats.
        #
        # Handles URI objects, URL strings, and plain hostnames. Strips ports
        # and normalizes to lowercase.
        #
        # @param input [String, URI, nil] The input to extract hostname from
        # @return [String, nil] Normalized hostname or nil if extraction fails
        #
        # @example
        #   extract_hostname('https://Example.COM:443/path') # => 'example.com'
        #   extract_hostname('Example.COM:8080')            # => 'example.com'
        #   extract_hostname('[2001:db8::1]:8080')          # => '2001:db8::1'
        #   extract_hostname('user:pw@example.com')         # => nil
        #   extract_hostname(URI('https://foo.bar'))        # => 'foo.bar'
        #   extract_hostname(nil)                           # => nil
        #
        def extract_hostname(input)
          return nil if input.nil?

          host = case input
                 when URI
                   # #hostname (not #host) so bracketed IPv6 literals come back
                   # as the bare address ("::1" rather than "[::1]")
                   input.hostname
                 when String
                   extract_from_string(input)
                 else
                   input.to_s
                 end

          normalize_hostname(host)
        end

        # Compares two hostnames for exact equality.
        #
        # Comparison is case-insensitive and ignores ports. Does NOT match
        # subdomains - use {#hostname_within_domain?} for that.
        #
        # @param left [String, URI, nil] First hostname to compare
        # @param right [String, URI, nil] Second hostname to compare
        # @return [Boolean] true if hostnames match exactly
        #
        # @example
        #   hostname_matches?('example.com', 'example.com')           # => true
        #   hostname_matches?('EXAMPLE.COM', 'example.com')           # => true
        #   hostname_matches?('example.com:443', 'example.com')       # => true
        #   hostname_matches?('sub.example.com', 'example.com')       # => false
        #   hostname_matches?('attacker-example.com', 'example.com')  # => false
        #
        def hostname_matches?(left, right)
          left_host  = extract_hostname(left)
          right_host = extract_hostname(right)

          return false if left_host.nil? || right_host.nil?

          left_host == right_host
        end

        # Checks if a hostname equals or is a subdomain of a domain.
        #
        # Uses PublicSuffix for proper domain boundary detection. This ensures
        # that `attacker-example.com` is NOT considered within `example.com`.
        #
        # @param hostname [String, URI, nil] The hostname to check
        # @param domain [String, URI, nil] The domain to check against
        # @return [Boolean] true if hostname equals or is subdomain of domain
        #
        # @example
        #   hostname_within_domain?('example.com', 'example.com')              # => true
        #   hostname_within_domain?('sub.example.com', 'example.com')          # => true
        #   hostname_within_domain?('deep.sub.example.com', 'example.com')     # => true
        #   hostname_within_domain?('attacker-example.com', 'example.com')     # => false
        #   hostname_within_domain?('example.com.attacker.com', 'example.com') # => false
        #
        # @security This method is designed for SSRF prevention in webhook validation.
        #   When PublicSuffix cannot parse a domain (unknown TLDs like .local, .corp),
        #   it falls back to a strict anchored regex that blocks all known attack vectors:
        #   - Suffix attacks: "attacker-example.com" (no dot before target)
        #   - Prefix attacks: "example.com.evil.com" (doesn't end with target)
        #   - Empty subdomain: ".example.com" (regex requires ≥1 char before dot)
        #   - Injection attacks: newlines, null bytes (blocked by \A \z anchors)
        #
        def hostname_within_domain?(hostname, domain)
          host   = extract_hostname(hostname)
          target = extract_hostname(domain)

          return false if host.nil? || target.nil?
          return true if host == target

          # Parse both using cached PublicSuffix to get proper domain boundaries
          begin
            host_parsed   = cached_parse(host)
            target_parsed = cached_parse(target)

            # Check if registrable domains match (e.g., both are "example.com")
            return false unless host_parsed.domain == target_parsed.domain

            # If domains match, host is either equal or a subdomain
            # The host must end with the target (as a proper suffix with dot boundary)
            host == target || host.end_with?(".#{target}")
          rescue PublicSuffix::Error
            # Fallback for unknown TLDs (.local, .corp, .internal) or malformed domains.
            # Regex is secure: \A (true start) and \z (true end) prevent injection,
            # .+ requires ≥1 char before dot, Regexp.escape prevents regex injection.
            # Only theoretical gap: TLD boundaries (e.g., example.co.uk vs co.uk),
            # but that requires attacker to control the TARGET, not the input.
            host.match?(/\A.+\.#{Regexp.escape(target)}\z/)
          end
        end

        # Parses a hostname with caching for performance.
        #
        # Uses a thread-safe Concurrent::Map to cache PublicSuffix::Domain objects.
        # Cache is bounded to MAX_CACHE_SIZE entries with random eviction when full.
        #
        # A name longer than MAX_HOSTNAME_LENGTH is refused before the parse: the
        # time that PublicSuffix takes grows with the square of the number of
        # labels.
        #
        # @param host [String] Normalized hostname to parse
        # @return [PublicSuffix::Domain] Parsed domain object
        # @raise [PublicSuffix::Error] If domain cannot be parsed
        #
        def cached_parse(host)
          # Fast path: check cache first (lock-free read)
          cached = @parse_cache[host]
          return cached if cached

          if host.to_s.length > MAX_HOSTNAME_LENGTH
            raise PublicSuffix::DomainInvalid, "Name is longer than #{MAX_HOSTNAME_LENGTH} characters"
          end

          # Parse and cache the result
          parsed = PublicSuffix.parse(host, default_rule: nil)

          # Evict random entries if cache is full (simple but effective)
          evict_cache_entries if @parse_cache.size >= MAX_CACHE_SIZE

          @parse_cache[host] = parsed
          parsed
        end

        # Returns cache statistics for monitoring.
        #
        # @return [Hash] Cache size and hit information
        #
        def cache_stats
          { size: @parse_cache.size, max_size: MAX_CACHE_SIZE }
        end

        # Clears the parse cache. Useful for testing or memory pressure.
        #
        def clear_cache
          @parse_cache.clear
        end

        # Validates basic hostname format.
        #
        # Checks for valid characters, length limits, and structure without
        # requiring DNS resolution or TLD validation.
        #
        # @param input [String, nil] The hostname to validate
        # @return [Boolean] true if hostname has valid format
        #
        # @example
        #   basically_valid?('example.com')     # => true
        #   basically_valid?('sub.example.com') # => true
        #   basically_valid?('localhost')       # => true
        #   basically_valid?('')                # => false
        #   basically_valid?('exam ple.com')    # => false (space)
        #   basically_valid?('a' * 300)         # => false (too long)
        #
        def basically_valid?(input)
          return false if input.nil?

          host = input.to_s.strip
          return false if host.empty?
          return false if host.length > MAX_HOSTNAME_LENGTH

          # Only alphanumeric, dots, and hyphens are valid in hostnames
          return false unless host.match?(/\A[a-zA-Z0-9.-]+\z/)

          # Check segment constraints
          segments = host.split('.').reject(&:empty?)
          return false if segments.empty?
          return false if segments.length > MAX_SUBDOMAIN_DEPTH

          # Each segment must not start or end with hyphen
          segments.all? do |segment|
            !segment.start_with?('-') && !segment.end_with?('-') && segment.length <= 63
          end
        end

        private

        # Extracts hostname from a string (URL or plain hostname).
        #
        # @param str [String] Input string
        # @return [String, nil] Extracted hostname
        def extract_from_string(str)
          str = str.to_s.strip
          return nil if str.empty?

          # Bracketed IP literal per RFC 3986 §3.2.2, optionally with a
          # port (e.g. "[2001:db8::1]:8080"). Splitting these on ':' like a
          # hostname:port pair would mangle them into garbage like "[2001",
          # so extract the address inside the brackets. Brackets are
          # reserved for IPv6 literals, so the content must parse as one —
          # anything else ("[dead.beef]", "[1.2.3.4]", unbalanced brackets)
          # yields nil rather than a counterfeit hostname.
          if str.start_with?('[')
            match = str.match(/\A\[([^\]]+)\](?::\d+)?\z/)
            return nil unless match

            begin
              return IPAddr.new(match[1]).ipv6? ? match[1] : nil
            rescue IPAddr::InvalidAddressError
              return nil
            end
          end

          # If it looks like a URL, only extract via URI parsing - don't guess
          if str.include?('://')
            begin
              uri  = URI.parse(str)
              host = uri.hostname

              # For file:// URLs, treat "localhost" (any case) as local machine
              # Ruby's URI::File is case-sensitive but RFC 8089 treats localhost specially
              if uri.scheme&.downcase == 'file' && host&.downcase == 'localhost'
                return nil
              end

              return host # Returns host or nil if no host component
            rescue URI::InvalidURIError
              return nil # Malformed URL, do not attempt to guess
            end
          end

          # Check for non-network URI schemes (e.g., "javascript:alert(1)")
          # These use "scheme:data" format and should not be treated as hostname:port
          if str.include?(':')
            potential_scheme = str.split(':').first.downcase
            return nil if NON_NETWORK_SCHEMES.include?(potential_scheme)
          end

          # A plain authority with userinfo ("user:pw@example.com") is not
          # host:port. Splitting it on ':' would return the user name as
          # the hostname. URL forms are handled above, where URI separates
          # the userinfo itself.
          return nil if str.include?('@')

          # Treat as plain hostname, strip port if present
          str.split(':').first
        end

        # Normalizes a hostname (lowercase, strip whitespace).
        #
        # @param host [String, nil] Hostname to normalize
        # @return [String, nil] Normalized hostname
        def normalize_hostname(host)
          return nil if host.nil?

          normalized = host.to_s.strip.downcase
          normalized.empty? ? nil : normalized
        end

        # Evicts entries from cache when it reaches capacity.
        # Uses random eviction for simplicity and O(1) performance.
        #
        def evict_cache_entries
          # Evict ~10% of entries to avoid frequent evictions
          evict_count = [MAX_CACHE_SIZE / 10, 1].max
          keys        = @parse_cache.keys.sample(evict_count)
          keys.each { |key| @parse_cache.delete(key) }
        end
      end
    end
  end
end
