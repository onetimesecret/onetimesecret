# lib/onetime/models/custom_domain/certificate_issuance.rb
#
# frozen_string_literal: true

require 'digest'
require 'uri'

module Onetime
  class CustomDomain < Familia::Horreum
    # What Caddy last reported about certificate issuance for this domain.
    #
    # Caddy emits `cert_failed` when an on-demand order or a renewal fails
    # and `cert_obtained` when one succeeds. The edge forwards both to the
    # internal ACME app (POST /api/internal/acme/events), which records them
    # here. Until then the only certificate signal was the scheduled TLS
    # probe, which says that a name has no certificate but not why, and
    # reaches each domain only every few hours.
    #
    # Two keys of their own, not fields of the domain hash: a full #save
    # writes every field of the copy in hand, and verification and the
    # scheduled refresh hold a copy for seconds before saving, so an event
    # landing in between would be undone. Familia deletes both with the
    # record (destroy!).
    #
    # `certificate_issuance` (hash, plain strings):
    #   failed_at        event time of the last failed attempt, epoch ms
    #                    (Caddy's time when plausible, else the app's)
    #   error            the error Caddy reported, one line (see below)
    #   issuers          the issuers Caddy tried, as Caddy printed the list
    #   renewal          'true' when the failed attempt was a renewal
    #   seen_not_before  notBefore (ISO 8601) of the certificate the probe
    #                    showed when the failure was recorded; that
    #                    certificate cannot clear the failure
    #   obtained_at      epoch ms of the last success, or of the failure a
    #                    probe-observed certificate superseded; only grows
    #
    # `certificate_failure_attempts` (sorted set): one member per failed
    # attempt, scored by its event time. The member is the event's identity
    # (time and content), so a redelivered event counts once. The attempt
    # count shown is the number of members after obtained_at, so attempts
    # that a late-arriving success came after drop out of it.
    #
    # Ordering. Several web hosts report on the same domain, and events can
    # arrive late or twice. Every write is one Lua script that compares and
    # sets, and checks that the domain record still exists so an event in
    # flight cannot recreate the keys after destroy!. A failure at or
    # before obtained_at is ignored; one older than the recorded failure
    # only counts. A success clears the failure unless the failure is newer.
    #
    # A lost `cert_obtained` is covered by the TLS probe: once it sees a
    # valid certificate that was not the one seen at the failure and whose
    # notBefore (less NOT_BEFORE_ALLOWANCE) is after the failure, the
    # recovery is recorded against that failure (#note_certificate_seen!),
    # so a later refused handshake does not bring it back, while a newer
    # failure recorded meanwhile stays. "After" goes by notBefore, not by
    # when the probe ran: during a failing renewal the old certificate is
    # still valid, and the failure must stay visible.
    #
    # Two views. The domain owner sees a reason category derived from the
    # ACME problem type (#certificate_issuance_failure). The raw error text
    # can name CA account URLs, internal storage addresses, or quote a third
    # party's HTTP response, so only the colonel console and the app log get
    # it (detail: true).
    module CertificateIssuance
      # Upper bound on the stored error text. ACME problem documents are
      # short; this only stops an odd error from growing the record.
      MAX_ERROR_LENGTH = 1_000

      # Attempts kept per domain; older ones are dropped from the count.
      MAX_ATTEMPTS = 1_000

      FAILURE_FIELDS = %w[failed_at error issuers renewal seen_not_before].freeze

      # CAs may set notBefore somewhat before issuance (Let's Encrypt
      # backdates by an hour). A certificate whose notBefore is within this
      # much before a failure still counts as issued after it.
      NOT_BEFORE_ALLOWANCE = 3_600

      # The ACME problem type decides the category when the error names one
      # (urn:ietf:params:acme:error:<type>, RFC 8555 section 6.7). Free-text
      # keywords are only a fallback: they can match a hostname inside the
      # message ("NXDOMAIN looking up A for caa.example.com").
      PROBLEM_TYPE_REASONS = {
        'caa' => 'caa',
        'rateLimited' => 'rate_limited',
        'rejectedIdentifier' => 'rejected',
        'dns' => 'dns',
        'connection' => 'validation',
        'unauthorized' => 'validation',
        'tls' => 'validation',
        'incorrectResponse' => 'validation',
      }.freeze
      PROBLEM_TYPE         = /urn:ietf:params:acme:error:([A-Za-z]+)/

      # CertMagic ends an ACME issuance error with the directory of the CA it
      # used: "... (ca=https://acme-v02.api.letsencrypt.org/directory)".
      CA_DIRECTORY    = %r{\(ca=(https?://[^\s)]+)\)}
      # The host and port of a URL, without user info (Go's url.URL#Host).
      URL_AUTHORITY   = %r{\A[a-z][a-z0-9+.-]*://(?:[^@/?#]*@)?([^/?#]*)}i
      KEYWORD_REASONS = [
        ['rate_limited', /rate ?limit|too many (certificates|failed|requests|new orders)/i],
        ['rejected', /policy forbids/i],
        ['dns', /NXDOMAIN|SERVFAIL|no valid A records|DNS problem/i],
        ['validation', /Timeout during connect|Invalid response|Connection refused/i],
        ['caa', /\bCAA\b/], # case-sensitive: hostnames are lowercase
      ].freeze

      # KEYS: hash, attempts, domain record. ARGV: at, error, issuers,
      # renewal, seen_not_before, attempt id, max attempts.
      RECORD_FAILURE_LUA = <<~LUA
        if redis.call('EXISTS', KEYS[3]) == 0 then return -1 end
        local at = tonumber(ARGV[1])
        local obtained = tonumber(redis.call('HGET', KEYS[1], 'obtained_at') or '0') or 0
        if at <= obtained then return 0 end
        local current = tonumber(redis.call('HGET', KEYS[1], 'failed_at') or '0') or 0
        if at >= current then
          redis.call('HSET', KEYS[1], 'failed_at', ARGV[1], 'error', ARGV[2],
                     'issuers', ARGV[3], 'renewal', ARGV[4], 'seen_not_before', ARGV[5])
        end
        redis.call('ZADD', KEYS[2], at, ARGV[6])
        redis.call('ZREMRANGEBYRANK', KEYS[2], 0, -(tonumber(ARGV[7]) + 1))
        return 1
      LUA

      # KEYS: hash, attempts, domain record. ARGV: at, then FAILURE_FIELDS.
      RECORD_OBTAINED_LUA = <<~LUA
        if redis.call('EXISTS', KEYS[3]) == 0 then return -1 end
        local at = tonumber(ARGV[1])
        local obtained = tonumber(redis.call('HGET', KEYS[1], 'obtained_at') or '0') or 0
        if at > obtained then redis.call('HSET', KEYS[1], 'obtained_at', ARGV[1]) end
        redis.call('ZREMRANGEBYSCORE', KEYS[2], '-inf', at)
        local failed = tonumber(redis.call('HGET', KEYS[1], 'failed_at') or '0') or 0
        if failed <= at then redis.call('HDEL', KEYS[1], unpack(ARGV, 2)) end
        return 1
      LUA

      # A probe saw a newer certificate than the failure. Recorded only
      # against that failure: a newer one written meanwhile stays.
      # KEYS: hash, attempts, domain record. ARGV: failed_at, then
      # FAILURE_FIELDS.
      RECORD_RECOVERED_LUA = <<~LUA
        if redis.call('EXISTS', KEYS[3]) == 0 then return -1 end
        if redis.call('HGET', KEYS[1], 'failed_at') ~= ARGV[1] then return 0 end
        local at = tonumber(ARGV[1])
        local obtained = tonumber(redis.call('HGET', KEYS[1], 'obtained_at') or '0') or 0
        if at > obtained then redis.call('HSET', KEYS[1], 'obtained_at', ARGV[1]) end
        redis.call('ZREMRANGEBYSCORE', KEYS[2], '-inf', at)
        redis.call('HDEL', KEYS[1], unpack(ARGV, 2))
        return 1
      LUA

      # Records a failed issuance or renewal attempt (see RECORD_FAILURE_LUA
      # for how it orders against other events).
      #
      # @param error [String, nil] the error Caddy reported
      # @param renewal [Boolean] whether the attempt was a renewal
      # @param issuers [String, nil] the issuers Caddy tried
      # @param at_ms [Integer] epoch milliseconds of the attempt
      # @return [void]
      def record_certificate_failure!(error:, at_ms:, renewal: false, issuers: nil)
        error    = self.class.normalize_certificate_error(error)
        issuers  = self.class.normalize_certificate_error(issuers)
        renewal  = (renewal == true).to_s
        identity = Digest::SHA256.hexdigest([at_ms.to_i, error, issuers, renewal].join("\0"))[0, 32]
        run_certificate_script(
          RECORD_FAILURE_LUA,
          [at_ms.to_i.to_s, error, issuers, renewal, probed_not_before.to_s, identity, MAX_ATTEMPTS.to_s],
        )
      end

      # Records a successful issuance or renewal. Clears the failure unless
      # it is newer than this success (events can arrive out of order).
      # Within the same millisecond the success wins.
      #
      # @param at_ms [Integer] epoch milliseconds of the issuance
      # @return [void]
      def record_certificate_obtained!(at_ms:)
        run_certificate_script(RECORD_OBTAINED_LUA, [at_ms.to_i.to_s, *FAILURE_FIELDS])
      end

      # Called with each TLS probe result: when the certificate it saw
      # supersedes the recorded failure, records the recovery so it outlives
      # the probe result.
      #
      # @param not_before [Time, String, nil] the certificate's notBefore
      # @return [Boolean] whether a recovery was recorded
      def note_certificate_seen!(not_before)
        data = certificate_issuance_data
        return false unless data['failed_at'].to_i.positive?

        seen = not_before.respond_to?(:utc) ? not_before.utc.iso8601 : not_before.to_s
        return false unless certificate_supersedes?(seen, data)

        run_certificate_script(RECORD_RECOVERED_LUA, [data['failed_at'], *FAILURE_FIELDS])
        true
      end

      # Forgets everything recorded. Outside a transaction it deletes now;
      # inside one (adoption, CustomDomain.watch_and_assign_orphan) it is
      # queued with the ownership change.
      #
      # @return [void]
      def clear_certificate_issuance!
        certificate_issuance.delete!
        certificate_failure_attempts.delete!
        nil
      end

      # An issuance success newer than the cached status check. A later
      # failure or probe takes precedence over this interim signal.
      def certificate_obtained_since_probe?
        data     = certificate_issuance_data
        obtained = data['obtained_at'].to_i
        checked  = parse_vhost['last_monitored_unix'].to_i * 1000
        obtained.positive? && obtained > checked && obtained >= data['failed_at'].to_i
      rescue StandardError => ex
        OT.le "[CustomDomain#certificate_obtained_since_probe?] #{display_domain}: #{ex.message}"
        false
      end

      # Decide whether to skip the TLS handshake without reading attempt
      # counts. A read error must reach the caller so it can avoid probing.
      #
      # @return [Hash, nil] { reason:, failed_at: (epoch seconds) } of the
      #   current failure of a first issuance; nil when there is none or the
      #   failed attempt was a renewal
      # @raise [StandardError] when the datastore read fails
      def initial_certificate_failure
        data = current_certificate_failure_data
        return nil if data.nil? || data['renewal'] == 'true'

        {
          reason: self.class.certificate_failure_reason(data['error']),
          failed_at: data['failed_at'].to_i / 1000,
        }
      end

      # The current issuance failure, or nil when there is none. A read
      # error is logged and reads as nil, so callers that show the failure
      # to the domain owner never fail on it; operator tools that must tell
      # "none" from "could not read" use #certificate_issuance_failure!.
      #
      # @param detail [Boolean] include the raw error and issuers (colonel
      #   console only; never for the domain owner)
      # @return [Hash, nil] { failed_at: (epoch seconds), reason:, renewal:,
      #   failures: }, plus error: and issuers: with detail
      def certificate_issuance_failure(detail: false)
        certificate_issuance_failure!(detail: detail)
      rescue StandardError => ex
        OT.le "[CustomDomain#certificate_issuance_failure] #{display_domain}: #{ex.message}"
        nil
      end

      # As #certificate_issuance_failure, but a read error raises.
      #
      # @param detail [Boolean]
      # @return [Hash, nil]
      # @raise [StandardError] when the datastore read fails
      def certificate_issuance_failure!(detail: false)
        data = current_certificate_failure_data
        return nil unless data

        failure = {
          failed_at: data['failed_at'].to_i / 1000,
          reason: self.class.certificate_failure_reason(data['error']),
          renewal: data['renewal'] == 'true',
          failures: [failure_attempts_since(data['obtained_at'].to_i), 1].max,
        }
        return failure unless detail

        failure.merge(error: data['error'].to_s, issuers: data['issuers'].to_s)
      end

      def self.included(base)
        base.extend(ClassMethods)
      end

      private

      # Raw read: the scripts store plain strings, so Familia's value
      # deserialization (JSON) is not wanted here.
      def certificate_issuance_data
        key = certificate_issuance
        key.dbclient.hgetall(key.dbkey) || {}
      end

      def current_certificate_failure_data
        data      = certificate_issuance_data
        failed_at = data['failed_at'].to_i
        return nil unless failed_at.positive?
        return nil if data['obtained_at'].to_i >= failed_at
        return nil if certificate_supersedes?(probed_not_before, data)

        data
      end

      def failure_attempts_since(obtained_ms)
        key = certificate_failure_attempts
        key.dbclient.zcount(key.dbkey, "(#{obtained_ms}", '+inf').to_i
      end

      # @return [Integer] the script's result; -1 when the domain record no
      #   longer exists and nothing was written
      def run_certificate_script(script, argv)
        keys = [certificate_issuance.dbkey, certificate_failure_attempts.dbkey, dbkey]
        certificate_issuance.dbclient.eval(script, keys: keys, argv: argv)
      end

      # Whether a valid certificate with this notBefore supersedes the
      # recorded failure: it is not the certificate the probe showed when
      # the failure was recorded (another web host may have issued it just
      # before, or the CA may not backdate), and its notBefore, less
      # NOT_BEFORE_ALLOWANCE, is after the failure.
      def certificate_supersedes?(not_before, data)
        return false if not_before.to_s.empty? || not_before.to_s == data['seen_not_before'].to_s

        (Time.iso8601(not_before.to_s).to_i + NOT_BEFORE_ALLOWANCE) * 1000 > data['failed_at'].to_i
      rescue ArgumentError
        false
      end

      # notBefore of the valid certificate the probe last saw, as stored
      # (ISO 8601), or nil.
      def probed_not_before
        blob = parse_vhost
        return nil unless blob.is_a?(Hash) && blob['has_ssl'] == true

        value = blob['ssl_active_from'].to_s
        value.empty? ? nil : value
      end

      module ClassMethods
        # Error text as stored: one line, printable, bounded. Control and
        # format characters (bidi overrides, zero-width) become spaces.
        #
        # @param error [Object]
        # @return [String]
        def normalize_certificate_error(error)
          text = error.to_s.encode('UTF-8', invalid: :replace, undef: :replace, replace: '?')
          text = text.gsub(/[[:cntrl:]\p{Cf}]+/, ' ').squeeze(' ').strip
          text.length > MAX_ERROR_LENGTH ? "#{text[0, MAX_ERROR_LENGTH - 1]}…" : text
        end

        # Whether a failed attempt went to the test CA CertMagic falls back to
        # on retry, not to an issuer the site is configured with.
        #
        # An ACME issuer whose CA is Let's Encrypt production retries a
        # failed order against Let's Encrypt staging (CertMagic's TestCA),
        # and goes back to production only once staging succeeds; the point
        # is to spend staging's looser rate limits on a name that keeps
        # failing. Caddy reports that retry as a cert_failed event like any
        # other, with the configured issuer in `issuers`, so counted as is it
        # doubles the failures for every production validation. The error
        # names the CA it was sent to (CA_DIRECTORY); when that CA is not
        # among the issuers, the attempt is the test CA retry.
        #
        # An install whose configured CA is the staging CA itself lists it in
        # `issuers`, so its failures still count. When in doubt the failure
        # counts: an error that names no CA, an event with no issuers, or a
        # CA URL no issuer key can be derived from.
        #
        # With several issuers Caddy reports only the last one's error. When
        # the issuer that falls back to the test CA is last (ZeroSSL, then
        # Let's Encrypt), a retry in which the earlier issuer failed too is
        # skipped with it: the attempt count runs low, but the failure from
        # the first attempt, which named the production CA, stays recorded.
        #
        # @param error [String, nil] the error Caddy reported
        # @param issuers [String, nil] the issuers Caddy tried, as printed
        # @return [Boolean]
        def certificate_test_ca_retry?(error, issuers)
          directory = error.to_s[CA_DIRECTORY, 1]
          # Caddy prints an empty issuer list as []. No key means no evidence of a retry.
          return false if directory.nil? || issuers.to_s.delete('[]').strip.empty?

          key = acme_issuer_key(directory)
          return false if key.nil?

          !issuers.to_s.include?(key)
        end

        # CertMagic's issuer key for an ACME directory URL (ACMEIssuer
        # #IssuerKey): the host as Go's url.URL#Host has it, port included
        # when the URL names one (Pebble's https://127.0.0.1:14000/dir is
        # 127.0.0.1:14000-dir), then the path with slashes made hyphens.
        # Ruby's URI#host drops the port, so the host comes from the URL text.
        #
        # @param directory [String]
        # @return [String, nil] nil when the URL has no host or cannot be
        #   parsed
        def acme_issuer_key(directory)
          uri  = URI.parse(directory.to_s)
          host = directory.to_s[URL_AUTHORITY, 1].to_s
          return nil if host.empty?

          path = uri.path.to_s.tr('/\\', '--').gsub(/\A-+|-+\z/, '')
          path.empty? ? host : "#{host}-#{path}"
        rescue URI::InvalidURIError
          nil
        end

        # The reason category for an error text: caa, rate_limited,
        # rejected, dns, validation or other.
        #
        # @param error [String, nil]
        # @return [String]
        def certificate_failure_reason(error)
          text     = error.to_s
          if (type = text[PROBLEM_TYPE, 1])
            return PROBLEM_TYPE_REASONS.fetch(type, 'other')
          end

          KEYWORD_REASONS.each { |name, pattern| return name if text.match?(pattern) }
          'other'
        end
      end
    end
  end
end
