# lib/onetime/models/custom_domain/certificate_issuance.rb
#
# frozen_string_literal: true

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
    # The record lives in its own hash (the `certificate_issuance` hashkey),
    # not in fields of the domain hash. A full #save writes every field of
    # the copy in hand, and verification and the scheduled refresh hold a
    # copy for seconds before saving; an event that lands in between would
    # be undone. Familia deletes the hash with the record (destroy!).
    #
    # Fields, all strings in the hash:
    #   failed_at    epoch seconds of the last failed attempt (Caddy's event
    #                time when it sent one, else when the app received it)
    #   error        the error Caddy reported, one line (see below)
    #   issuers      the issuers Caddy tried, as Caddy printed the list
    #   seen_not_before  notBefore of the certificate the probe showed when
    #                the failure was recorded (it cannot clear the failure)
    #   renewal      'true' when the failed attempt was a renewal
    #   failures     failed attempts since the last success
    #   obtained_at  epoch seconds of the last successful issuance
    #
    # A success removes the failure fields. A failure is also no longer
    # current once the TLS probe has seen a valid certificate issued after
    # it (#certificate_issuance_failure), so a lost `cert_obtained` event
    # does not leave a stale failure on the dashboard. "Issued after" goes
    # by the certificate's notBefore, not by when the probe ran: during a
    # failing renewal the old certificate is still valid, and the failure
    # must stay visible.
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

      FAILURE_FIELDS = %w[failed_at error issuers renewal failures seen_not_before].freeze

      # CAs may set notBefore somewhat before issuance (Let's Encrypt
      # backdates by an hour). A certificate whose notBefore is within this
      # much before a failure still counts as issued after it.
      NOT_BEFORE_ALLOWANCE = 3_600

      # Reason categories shown to the domain owner, matched in order
      # against the error text. ACME problem types first
      # (urn:ietf:params:acme:error:<type>, RFC 8555 section 6.7).
      FAILURE_REASONS = [
        ['caa', /acme:error:caa\b|\bCAA\b/i],
        ['rate_limited', /acme:error:rateLimited|rate ?limit|too many (certificates|failed|requests|new orders)/i],
        ['rejected', /acme:error:rejectedIdentifier|policy forbids/i],
        ['dns', /acme:error:dns|NXDOMAIN|SERVFAIL|no valid A records|DNS problem/i],
        ['validation', /acme:error:(connection|unauthorized|tls|incorrectResponse)|Timeout during connect|Invalid response|Connection refused/i],
      ].freeze

      # Several web hosts can report on the same domain at once, so each
      # write compares and sets in one script rather than reading first.
      #
      # KEYS[1] the hash; ARGV: at, error, issuers, renewal,
      # seen_not_before. A failure no
      # newer than the last success is ignored. One older than the failure
      # already recorded only counts; it does not replace the newer one.
      RECORD_FAILURE_LUA = <<~LUA
        local at = tonumber(ARGV[1])
        local obtained = tonumber(redis.call('HGET', KEYS[1], 'obtained_at') or '0') or 0
        if at <= obtained then return 0 end
        local current = tonumber(redis.call('HGET', KEYS[1], 'failed_at') or '0') or 0
        if at >= current then
          redis.call('HSET', KEYS[1], 'failed_at', ARGV[1], 'error', ARGV[2],
                     'issuers', ARGV[3], 'renewal', ARGV[4], 'seen_not_before', ARGV[5])
        end
        redis.call('HINCRBY', KEYS[1], 'failures', 1)
        return 1
      LUA

      # KEYS[1] the hash; ARGV: at, then the failure fields. obtained_at
      # only moves forward; the failure is cleared unless it is newer.
      RECORD_OBTAINED_LUA = <<~LUA
        local at = tonumber(ARGV[1])
        local obtained = tonumber(redis.call('HGET', KEYS[1], 'obtained_at') or '0') or 0
        if at > obtained then redis.call('HSET', KEYS[1], 'obtained_at', ARGV[1]) end
        local failed = tonumber(redis.call('HGET', KEYS[1], 'failed_at') or '0') or 0
        if failed <= at then redis.call('HDEL', KEYS[1], unpack(ARGV, 2)) end
        return 1
      LUA

      # Records a failed issuance or renewal attempt (see RECORD_FAILURE_LUA
      # for how it orders against other events).
      #
      # @param error [String, nil] the error Caddy reported
      # @param renewal [Boolean] whether the attempt was a renewal
      # @param issuers [String, nil] the issuers Caddy tried
      # @param at [Integer] epoch seconds of the attempt
      # @return [void]
      def record_certificate_failure!(error:, renewal: false, issuers: nil, at: Familia.now.to_i)
        key = certificate_issuance
        key.dbclient.eval(
          RECORD_FAILURE_LUA,
          keys: [key.dbkey],
          argv: [
            at.to_i.to_s,
            self.class.normalize_certificate_error(error),
            self.class.normalize_certificate_error(issuers),
            (renewal == true).to_s,
            probed_not_before.to_s,
          ],
        )
        nil
      end

      # Records a successful issuance or renewal. Clears the failure unless
      # it is newer than this success (events can arrive out of order).
      # Within the same second the success wins.
      #
      # @param at [Integer] epoch seconds of the issuance
      # @return [void]
      def record_certificate_obtained!(at: Familia.now.to_i)
        key = certificate_issuance
        key.dbclient.eval(RECORD_OBTAINED_LUA, keys: [key.dbkey], argv: [at.to_i.to_s, *FAILURE_FIELDS])
        nil
      end

      # Forgets everything recorded, e.g. when an orphaned record is adopted
      # by a new organization.
      #
      # @return [void]
      def clear_certificate_issuance!
        certificate_issuance.delete!
        nil
      end

      # The current issuance failure, or nil when there is none.
      #
      # A failure is current while no success has been recorded at or after
      # it and the TLS probe has not seen a certificate issued after it.
      #
      # @param detail [Boolean] include the raw error and issuers (colonel
      #   console only; never for the domain owner)
      # @return [Hash, nil] { failed_at:, reason:, renewal:, failures: },
      #   plus error: and issuers: with detail
      def certificate_issuance_failure(detail: false)
        # Raw read: the writers store plain strings with HSET, so Familia's
        # value deserialization (JSON) is not wanted here.
        key       = certificate_issuance
        data      = key.dbclient.hgetall(key.dbkey) || {}
        failed_at = data['failed_at'].to_i
        return nil unless failed_at.positive?
        return nil if data['obtained_at'].to_i >= failed_at
        return nil if certificate_issued_since?(failed_at, data['seen_not_before'])

        failure = {
          failed_at: failed_at,
          reason: self.class.certificate_failure_reason(data['error']),
          renewal: data['renewal'] == 'true',
          failures: [data['failures'].to_i, 1].max,
        }
        return failure unless detail

        failure.merge(error: data['error'].to_s, issuers: data['issuers'].to_s)
      rescue StandardError => ex
        OT.le "[CustomDomain#certificate_issuance_failure] #{display_domain}: #{ex.message}"
        nil
      end

      def self.included(base)
        base.extend(ClassMethods)
      end

      private

      # Whether the stored probe result shows a valid certificate whose
      # notBefore is after the given time (less NOT_BEFORE_ALLOWANCE) and
      # that is not the certificate the probe already showed when the
      # failure was recorded. Without that second check, a certificate
      # issued less than the allowance before a failure (another web host,
      # or a CA that does not backdate) would hide it. Reads the loaded
      # vhost blob only.
      def certificate_issued_since?(time, seen_not_before)
        not_before = probed_not_before
        return false if not_before.nil? || not_before == seen_not_before.to_s

        Time.iso8601(not_before).to_i + NOT_BEFORE_ALLOWANCE > time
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

        # The reason category for an error text: caa, rate_limited,
        # rejected, dns, validation or other.
        #
        # @param error [String, nil]
        # @return [String]
        def certificate_failure_reason(error)
          text = error.to_s
          FAILURE_REASONS.each { |name, pattern| return name if text.match?(pattern) }
          'other'
        end
      end
    end
  end
end
