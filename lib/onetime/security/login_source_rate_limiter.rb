# lib/onetime/security/login_source_rate_limiter.rb
#
# frozen_string_literal: true

require 'ipaddr'
require 'onetime/security/no_client_ip'
require 'onetime/models/colonel_audit_event'

module Onetime
  module Security
    # LoginSourceRateLimiter - per-source cap on failed full-mode sign-ins
    #
    # In full mode, Rodauth's lockout feature bounds guesses per ACCOUNT
    # (max_invalid_logins). Nothing bounded one source spraying a few guesses
    # at each of many accounts, or probing which logins exist. This limiter
    # counts failed sign-ins per masked client IP across every account:
    #
    #   - a password that does not match (after_login_failure);
    #   - a login that matches no account (after_no_matching_login);
    #   - a failed WebAuthn assertion (after_webauthn_auth_failure).
    #
    # Once a source reaches the cap, POST /auth/login and the WebAuthn login
    # routes answer 429 until the lockout expires (before_login_route,
    # before_webauthn_login_route). A successful sign-in does not reset the
    # counter: an attacker with an account of their own could otherwise
    # launder failures with it.
    #
    # Two subjects are never throttled, because the bucket would be shared by
    # every visitor and the cap would become a sign-in outage anyone can
    # trigger:
    #
    #   - the shared no-client-IP bucket ({NoClientIp::BUCKET});
    #   - a private, loopback or link-local address. Behind a reverse proxy
    #     that is not declared trusted, the resolved client IP is the proxy's
    #     own (usually private) address for every request. Direct-connect and
    #     correctly configured installs resolve public client addresses.
    #
    # The per-account lockout still applies to both.
    #
    # Redis keys (Customer shard, like the other auth limiters):
    #   - login_source:attempts:ip:{ip}  - failure counter
    #   - login_source:locked:ip:{ip}    - lockout flag
    #
    # Config (site.authentication.login_source_rate_limit): enabled,
    # max_failures_per_ip, window, lockout. Absent config -> enabled with the
    # defaults below; the test config disables it.
    module LoginSourceRateLimiter
      # Failed sign-ins permitted per window from one masked client IP (/24).
      # Loose on purpose: the bucket is a whole office or campus NAT.
      DEFAULT_MAX_FAILURES_PER_IP = 100

      # Window in seconds over which failures are counted (15 minutes).
      DEFAULT_WINDOW = 900

      # Lockout in seconds once the cap is reached (15 minutes).
      DEFAULT_LOCKOUT = 900

      AUDIT_VERB = 'auth.login_source_throttled'

      # Returns the lockout TTL in seconds, or 0 when the source is not locked.
      CHECK_SCRIPT = <<~LUA
        if redis.call('EXISTS', KEYS[1]) == 1 then
          return redis.call('TTL', KEYS[1])
        end
        return 0
      LUA

      # Records one failure. The failure that reaches the cap sets the lockout
      # and clears the counter. Returns the count after this failure.
      RECORD_SCRIPT = <<~LUA
        local attempts_key = KEYS[1]
        local lockout_key = KEYS[2]
        local window = tonumber(ARGV[1])
        local max_failures = tonumber(ARGV[2])
        local lockout = tonumber(ARGV[3])

        local current = redis.call('INCR', attempts_key)
        if current == 1 then
          redis.call('EXPIRE', attempts_key, window)
        end
        if current >= max_failures then
          redis.call('SETEX', lockout_key, lockout, '1')
          redis.call('DEL', attempts_key)
        end
        return current
      LUA

      PRIVATE_RANGES = %w[
        10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 127.0.0.0/8 169.254.0.0/16 100.64.0.0/10
        ::1/128 fc00::/7 fe80::/10
      ].map { |cidr| IPAddr.new(cidr) }.freeze

      module_function

      # Raise LimitExceeded when the source is locked out. Does not record.
      #
      # @param client_ip [String, nil] the edge-masked client IP
      # @raise [Onetime::LimitExceeded]
      def check_login_source_rate_limit!(client_ip)
        subject = throttled_subject(client_ip)
        return unless subject

        ttl = login_source_redis.eval(CHECK_SCRIPT, keys: [keys_for(subject)[:lockout]]).to_i
        return unless ttl.positive? || ttl == -1

        raise Onetime::LimitExceeded.new(
          'Too many failed sign-in attempts. Please try again later.',
          retry_after: ttl.positive? ? ttl : lockout,
          max_attempts: max_failures_per_ip,
        )
      end

      # Count one failed sign-in from this source.
      #
      # @param client_ip [String, nil]
      # @return [Integer] the count after this failure (0 when not tracked)
      def record_login_source_failure!(client_ip)
        subject = throttled_subject(client_ip)
        return 0 unless subject

        keys  = keys_for(subject)
        count = login_source_redis.eval(
          RECORD_SCRIPT,
          keys: [keys[:attempts], keys[:lockout]],
          argv: [window, max_failures_per_ip, lockout],
        ).to_i

        if count >= max_failures_per_ip
          OT.le "[LoginSourceRateLimiter] ip #{obscure(subject)} hit cap " \
                "(#{count}/#{max_failures_per_ip} failures); locked for #{lockout}s"
          record_throttle_audit(subject, count)
        end
        count
      rescue Redis::BaseError => ex
        # The failure is already a refusal; counting it must not turn it into
        # a 500. The check side stays fail-closed.
        OT.le('[LoginSourceRateLimiter] record failed', exception: ex)
        0
      end

      # The subject to count against, or nil when this source is not throttled
      # (disabled, the shared no-client-IP bucket, or a non-public address).
      def throttled_subject(client_ip)
        return nil unless enabled?

        subject = Onetime::Security::NoClientIp.subject_for(client_ip)
        return nil if Onetime::Security::NoClientIp.bucket?(subject)
        return nil if non_public?(subject)

        subject
      end

      def non_public?(subject)
        address = IPAddr.new(subject)
        address = address.native if address.ipv4_mapped?
        PRIVATE_RANGES.any? { |range| range.family == address.family && range.include?(address) }
      rescue IPAddr::Error
        true
      end

      def keys_for(subject)
        {
          attempts: "login_source:attempts:ip:#{subject}",
          lockout: "login_source:locked:ip:#{subject}",
        }
      end

      def record_throttle_audit(subject, count)
        Onetime::ColonelAuditEvent.record_security(
          actor: 'anonymous',
          verb: AUDIT_VERB,
          target: "ip:#{obscure(subject)}",
          result: :failure,
          detail: { tier: 'ip', count: count, max_attempts: max_failures_per_ip, window: window, lockout: lockout },
        )
      rescue StandardError => ex
        OT.le('[LoginSourceRateLimiter] audit record failed', exception: ex)
      end

      def obscure(subject)
        parts = subject.split('.')
        return "#{parts[0]}.#{parts[1]}.x.x" if parts.length == 4

        subject[0..8]
      end

      def enabled?
        setting('enabled', true) != false
      end

      def max_failures_per_ip
        positive_setting('max_failures_per_ip', DEFAULT_MAX_FAILURES_PER_IP)
      end

      def window
        positive_setting('window', DEFAULT_WINDOW)
      end

      def lockout
        positive_setting('lockout', DEFAULT_LOCKOUT)
      end

      def setting(name, default)
        OT.conf.get(['site', 'authentication', 'login_source_rate_limit', name], default)
      end

      def positive_setting(name, default)
        value = Integer(setting(name, nil).to_s, 10, exception: false)
        value&.positive? ? value : default
      end

      def login_source_redis
        Onetime::Customer.dbclient
      end
    end
  end
end
