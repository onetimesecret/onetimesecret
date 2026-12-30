# lib/onetime/session/rack_store.rb
#
# frozen_string_literal: true

require 'rack/session/abstract/id'
require 'securerandom'

require 'base64'
require 'openssl'
require 'familia'

require_relative '../session'
require_relative '../logger_methods'
require_relative 'codec'
require_relative 'sidecar'
require_relative 'impersonation'
require_relative 'active_session_gate'
require_relative 'ended'
require_relative 'surface'
require_relative 'recent_reauth'
require_relative 'reauth_policy'
require_relative 'remember_me'
require_relative 'rotation'
require_relative '../operations/sessions/track_metadata'

module Onetime
  # Onetime::Session::RackStore - A secure Rack session store using Familia's StringKey DataType
  #
  # This implementation provides secure session storage with AES-256-GCM encryption
  # and HMAC verification using Familia's Redis-backed StringKey data type.
  #
  # SECURITY MODEL:
  # ===============
  # - Session ID: Plain 64-char hex string (visible in cookie and Redis key)
  #   Example: "c9803eb969a503006ddcca0b3460b47b9c0f9fafe6a4bb100de20efa1d7d3655"
  #
  # - Session Data: JSON serialized, AES-256-GCM encrypted, Base64 encoded, HMAC signed
  #   Format: "base64(iv:auth_tag:ciphertext)--hmac"
  #   Example: "eyJhY2NvdW50X2lkIjoxMjN9...--a3f5e8d9c2b1..."
  #
  # - Secret: Used to derive two keys:
  #   * HMAC key: Signs session data to prevent tampering
  #   * Encryption key: AES-256-GCM key for session data confidentiality
  #
  # WHAT THE SECRET PROTECTS:
  # =========================
  # ✅ Session data integrity - Can't modify contents without detection
  # ✅ Prevents tampering - Can't change account_id from 123 to 456
  # ✅ Session data confidentiality - Encrypted at rest in Redis
  # ❌ Does NOT hide session ID - The ID itself is visible in cookie
  #
  # STORAGE LAYOUT:
  # ==============
  # Browser Cookie: onetime.session=c9803eb969a503006ddcca0b3460b47b9c0f9fafe6a4bb100de20efa1d7d3655
  # Redis Key:      session:c9803eb969a503006ddcca0b3460b47b9c0f9fafe6a4bb100de20efa1d7d3655
  # Redis Value:    base64(iv:auth_tag:ciphertext)--hmac_signature
  #                 ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^  ^^^^^^^^^^^^^
  #                 Base64(AES-GCM(JSON(session_data))) HMAC signature
  #
  # Usage:
  #   use Onetime::Session::RackStore,
  #     key: 'onetime.session',
  #     secret: ENV.fetch('SESSION_SECRET') { raise "SESSION_SECRET not set" },
  #     expire_after: 3600*24,  # 24 hours
  #     secure: true,  # HTTPS only
  #
  # @see https://raw.githubusercontent.com/rack/rack-session/dadcfe60f193e8/lib/rack/session/abstract/id.rb
  # @see https://raw.githubusercontent.com/rack/rack-session/dadcfe60f193e8/lib/rack/session/encryptor.rb
  class Session::RackStore < Rack::Session::Abstract::PersistedSecure
    include Onetime::LoggerMethods

    unless defined?(DEFAULT_OPTIONS)
      DEFAULT_OPTIONS = {
        key: 'onetime.session',
        expire_after: 86_400, # 24 hours default
        namespace: 'session',
        sidbits: 256,  # Required by Rack::Session::Abstract::Persisted
        dbclient: nil,
      }.freeze
    end

    # Request env key: the id in the request's cookie when it was not loaded,
    # because it was ended or has no blob.
    NOT_LOADED = 'onetime.session.not_loaded'

    # The blob TTL for a write that found its session already past an
    # absolute deadline (see #absolute_remaining): the smallest Redis takes.
    LAPSED_TTL = 1 unless defined?(LAPSED_TTL)

    attr_reader :dbclient

    # Throttle interval (seconds) between "secure cookie silently dropped"
    # warnings. Every request over a mis-forwarded TLS-terminating proxy trips
    # the same condition, so we rate-limit to avoid flooding the log. See #3837.
    unless defined?(SECURE_COOKIE_WARN_INTERVAL)
      SECURE_COOKIE_WARN_INTERVAL = 300 # ~5 minutes
    end

    # Env key Onetime::Middleware::StripForwardedHost leaves the names of the
    # forwarded carriers it deleted in (see #scheme_evidence). A literal
    # rather than the middleware's constant so this file does not load it;
    # the colonel auth_strategies spec asserts the two agree.
    STRIPPED_FORWARDED_HEADERS = 'onetime.stripped_forwarded_headers' unless defined?(STRIPPED_FORWARDED_HEADERS)

    # Env names of the forwarded scheme carriers that middleware deletes from
    # a peer that is not a trusted proxy. Literals for the same reason; the
    # colonel auth_strategies spec asserts they match the middleware's list.
    unless defined?(FORWARDED_SCHEME_HEADERS)
      FORWARDED_SCHEME_HEADERS = %w[
        HTTP_X_FORWARDED_PROTO HTTP_X_FORWARDED_SCHEME HTTP_X_FORWARDED_SSL
      ].freeze
    end

    # Class-level, process-wide guard for the throttled warning below. Holds the
    # monotonic timestamp (Process::CLOCK_MONOTONIC) of the last emission, nil
    # until the first. The Mutex keeps concurrent Puma threads from racing on it.
    # `||=` keeps this idempotent across code reloads.
    @secure_cookie_warn_mutex ||= Mutex.new
    @secure_cookie_warned_at  ||= nil

    class << self
      attr_accessor :secure_cookie_warned_at
      attr_reader :secure_cookie_warn_mutex
    end

    def initialize(app, options = {})
      # Require a secret for security - fall back to site secret if not set
      is_valid_string = options[:secret].is_a?(String) && !options[:secret].empty?
      unless is_valid_string
        site_secret = OT.conf.get('site.secret')
        raise ArgumentError, 'SESSION_SECRET is not set and no site secret available' unless site_secret.is_a?(String) && !site_secret.empty?

        options[:secret] = site_secret
        logger.debug '[Session] SESSION_SECRET not set, using site secret for session signing'

      end

      # Merge options with defaults
      # Note: :key sets the cookie name (defaults to 'onetime.session' instead of
      # Rack's default 'rack.session' to prevent session fixation attacks), while
      # the Rack environment key for session data is always env['rack.session'].
      options = DEFAULT_OPTIONS.merge(options)

      # Configure Familia connection if redis_uri provided
      @dbclient = options[:dbclient] || Familia.dbclient # TODO: options.delete(:dbclient)?

      # Call parent to set @app, @default_options, @key, etc. Must happen after
      # we prepare options but before we read from them to derive the keys. Otherwise
      # it's an, "Ow, I fell on my keys" type situation.
      super

      @secret       = options[:secret]
      @expire_after = options[:expire_after]
      @namespace    = options[:namespace] || 'session'

      # All crypto (HKDF subkey derivation, AES-256-GCM, HMAC, the at-rest
      # `base64(...)--hmac` format) lives in the canonical Codec, shared with the
      # session admin read verbs so encoder and decoder can never drift. The ivar
      # is kept for parity with callers/tests that read the raw AES key directly.
      @codec              = Session::Codec.new(@secret)
      @encryption_key_raw = @codec.encryption_key_raw
    end

    # The epoch second at which a session's absolute deadline falls, or nil
    # when none applies.
    #
    # Two deadlines, both fixed at sign-in and never moved by activity, and
    # the earlier one wins:
    #
    # - the remember-me deadline, `remember_until` (Onetime::Session::RememberMe), an
    #   integer epoch stamped at a sign-in with the box ticked;
    # - the lifetime deadline, {Onetime::Session::ActiveSessionGate.lifetime_deadline}
    #   (`site.session.absolute_timeout`, 30 days unless configured, 0 for
    #   none) after `authenticated_at`, the integer epoch every sign-in
    #   writes. The same bound the full-mode active-session row is held to,
    #   applied to the blob itself so simple mode, which has no row, has an
    #   absolute bound too, and full mode has it from the read as well as
    #   from the gate.
    #
    # A value that is not an integer epoch does not count: it is not a
    # deadline this store wrote, and the session falls back to the default
    # rolling lifetime (the failure posture for malformed data, as for the
    # TTL read in #expiration_for_write).
    #
    # Public because it is the one definition of "when this session ends,
    # whatever it does": the store applies it on the read (#find_session)
    # and the write (#absolute_remaining), and IdentityResolution reports
    # it as the identity's `expires_at`.
    #
    # @param session_data [Hash, #[], nil] the Rack session or its data hash
    # @return [Integer, nil]
    def self.absolute_deadline(session_data)
      return nil unless session_data.respond_to?(:[])

      deadlines = []
      remember  = session_data[Onetime::Session::RememberMe::SESSION_KEY]
      deadlines << remember if remember.is_a?(Integer)
      signed_in = session_data['authenticated_at']
      lifetime  = Onetime::Session::ActiveSessionGate.lifetime_deadline
      deadlines << (signed_in + lifetime) if signed_in.is_a?(Integer) && lifetime
      deadlines.min
    end

    private

    # The nonce for the marker when #delete_session moves a signed-in session
    # to a new id; nil when it ends one.
    #
    # Onetime::Session::Rotation notes its nonce in the options before it calls
    # SessionHash#destroy. Otherwise Rack calls this at commit, with :renew (or
    # :drop, which it handles the same way). A logout and Rodauth's
    # clear_session clear the hash first, so they carry nobody over. Nor does a
    # session that was not loaded: Rack loads it after the delete.
    #
    # @return [String, nil]
    def renewal_of(request, sid, options)
      return nil unless options

      noted = options[Onetime::Session::Rotation::RENEWED_FROM]
      return noted[sid] if noted&.key?(sid)
      return nil unless (options[:renew] || options[:drop]) && request.respond_to?(:get_header)

      session = request.get_header(Rack::RACK_SESSION)
      return nil if session.nil? || (session.respond_to?(:loaded?) && !session.loaded?)
      return nil unless Onetime::Session::Rotation.signs_in?(session.to_hash)

      nonce                                                = Onetime::Session::Ended.renewal_nonce
      (options[Onetime::Session::Rotation::RENEWED_FROM] ||= {})[sid] = nonce
      nonce
    end

    # A request that ends its session (a logout, a new sign-in) also ends the
    # one its cookie named when #find_session did not load it: another request
    # may have renewed that id a moment ago and not have written the new one.
    # What this request renewed before no longer matters: nothing is carried
    # over from it.
    def end_presented_session(request, options)
      options&.delete(Onetime::Session::Rotation::RENEWED_FROM)
      presented = request.env[NOT_LOADED] if request.respond_to?(:env)
      Onetime::Session::Ended.end_renewal(presented, dbclient: @dbclient) if presented
    end

    # The old ids this request renewed ({Onetime::Session::Rotation::RENEWED_FROM}).
    def renewed_from(options)
      (options && options[Onetime::Session::Rotation::RENEWED_FROM]) || {}
    end

    # Create a StringKey instance for a session ID
    #
    # This creates a Familia::StringKey that maps to:
    # Redis Key: session:c9803eb969a503006ddcca0b3460b47b9c0f9fafe6a4bb100de20efa1d7d3655
    #
    # The session ID is NOT encrypted - it's the same value in the cookie
    def get_stringkey(sid)
      return nil unless sid

      key = Familia.join(@namespace, sid)
      Familia::StringKey.new(
        key,
        default_expiration: @expire_after,
        default: nil,
      )
    end

    def delete_session(request, sid, options)
      # Extract string ID from SessionId object if needed
      sid_string = sid.respond_to?(:public_id) ? sid.public_id : sid
      handle     = log_handle(sid_string)

      session_logger.info 'Session deletion initiated',
        {
          session_handle: handle,
          operation: 'delete',
        }

      # The marker BEFORE the blob (Onetime::Session::Ended): a request that
      # loaded this session earlier and commits later finds it after its own
      # SET and takes its copy back out. Set-then-delete here and
      # set-then-check there is what leaves no order in which the copy stays.
      #
      # REFUSE the blob delete when the marker could not be written: the two
      # operations are one atomic step in the RISK-2026-09-19-01 invariant.
      # Deleting the blob without a live marker would leave an in-flight
      # writer's copy behind as a working session — a much worse outcome than
      # a transient logout failure the caller can retry.
      #
      # A renewal moves the data of this request to the id returned here. If
      # the data signs somebody in, the marker gets a nonce, and the write of
      # the new id checks that it is still there (#write_session). If a logout
      # or a revocation was first, or if that is not known, no new id is
      # returned: Rack then writes no session and sends no cookie
      # (rack-session, #commit_session).
      renewal   = renewal_of(request, sid_string, options)
      marked    = Onetime::Session::Ended.mark(sid_string, dbclient: @dbclient, renewal: renewal)
      marker_ok = marked ? true : false
      end_presented_session(request, options) unless renewal

      if !marker_ok
        session_logger.error 'Session delete refused: ended-marker write failed',
          {
            session_handle: handle,
            operation: 'delete',
          }
      elsif stringkey = get_stringkey(sid_string)
        result = stringkey.del
        # NOTE: no redis_key field — the dbkey embeds the full sid, which must
        # never reach the logs (audit L-3). It is derivable: session:<sid>.
        session_logger.trace 'Session deleted from Redis',
          {
            session_handle: handle,
            deleted: result,
            operation: 'delete',
          }
      else
        session_logger.trace 'No session found to delete',
          {
            session_handle: handle,
            operation: 'delete',
          }
      end

      # Purge the sid's per-value sidecar keys UNCONDITIONALLY — not gated on the
      # blob still existing (exact O(registry) DEL, no SCAN). The old router-level
      # purge was unconditional; keeping it so destroys orphaned sidecar keys even
      # when the blob is already gone (a prior partial delete, a TTL-expired blob
      # whose longer-clamped sidecars linger). Own rescue: purge is best-effort
      # hygiene — a failure must not disturb the delete flow, and any orphans it
      # leaves are TTL-bounded by the sidecar clamp (they can never outlive the
      # blob's would-have-been lifetime).
      begin
        # Tripwire for the sid-stability assumption the short-TTL hand-off
        # fields ride on (awaiting_mfa, the SSO connect/bind stashes): a
        # session destroyed while one of them still holds a live truthy
        # value takes an uncompleted hand-off with it. Today that means the
        # user abandoned the flow and re-keyed (restarted login, logged out
        # mid-MFA) — expected, rare, and worth a line. If a future auth
        # refactor re-keys sessions MID-flow, this warning is what surfaces
        # the silently-stranded hand-off: the consume sides cannot log a
        # miss (absence is their overwhelmingly common case). This is a
        # request-path (middleware) tripwire only — the admin/colonel revoke
        # operations destroy sessions deliberately, where killing in-flight
        # state is the point, not a signal. Probe failure degrades to "no
        # warning" and must never block the purge.
        doomed = begin
          Onetime::Session::Sidecar.inflight_fields(sid_string, dbclient: @dbclient, codec: @codec)
        rescue StandardError
          []
        end

        Onetime::Session::Sidecar.purge(sid_string, dbclient: @dbclient)

        unless doomed.empty?
          session_logger.warn 'Session destroyed with in-flight sidecar state',
            {
              session_handle: handle,
              fields: doomed,
              operation: 'delete',
            }
        end
      rescue StandardError => ex
        session_logger.error 'Sidecar purge failed (orphans are TTL-bounded)',
          {
            session_handle: handle,
            error: ex.message,
            error_class: ex.class.name,
            operation: 'delete',
          }
      end

      # The metadata record is keyed by the raw sid (`session_metadata:<sid>`),
      # so leaving it to its TTL keeps the ended session's id readable in the
      # keyspace after the session is gone. The revoke operations already
      # destroy it; this is the same step for a logout or an id renewal. The
      # customer's index entry is pruned by ListForCustomer's liveness check.
      # Best-effort, like the purge above: it must never disturb the delete.
      begin
        Onetime::SessionMetadata.load(sid_string)&.destroy!
      rescue StandardError => ex
        session_logger.error 'Session metadata cleanup failed (record is TTL-bounded)',
          {
            session_handle: handle,
            error: ex.message,
            error_class: ex.class.name,
            operation: 'delete',
          }
      end

      if renewal && marked != true
        session_logger.info 'Session renewal refused: the session was ended during this request',
          {
            session_handle: handle,
            marker: marker_ok ? 'already_ended' : 'not_written',
            operation: 'delete',
          }
        return nil
      end

      new_sid = generate_sid
      session_logger.trace 'New session generated after deletion',
        {
          session_handle: log_handle(new_sid),
          operation: 'delete',
        }

      new_sid
    end

    # Rack calls this from commit_session to decide whether a cookie flagged
    # :secure may be written. The parent (PersistedSecure) returns false when
    # options[:secure] is set but the request is seen as non-SSL and @assume_ssl
    # is not enabled — commit_session then returns EARLY and the cookie is
    # SILENTLY never written. That silent drop is the root cause of #3837 (and
    # the reported symptom in #3831).
    #
    # This override is observability-only: we deliberately do NOT change the
    # decision or touch @assume_ssl semantics (both stay entirely in the parent).
    # We just turn the silent drop into a throttled, actionable warning and then
    # return the parent's verdict unchanged.
    def security_matches?(request, options)
      matched = super
      warn_dropped_secure_cookie(request) if !matched && options[:secure] && !request.ssl?
      matched
    end

    # UPGRADE-ONLY Secure-flag fallback (2026-08-02 audit, L-1).
    #
    # The configured `secure` option comes from Onetime.session_config, which
    # defaults to true only when site.ssl / the SSL env var is set or the app
    # runs in production (boot.rb#ssl_enabled?). On a misconfigured deployment
    # (e.g. RACK_ENV unset-to-development behind a TLS terminator, SSL flag
    # forgotten) that leaves options[:secure] false and the session cookie
    # would be minted WITHOUT the Secure attribute even though the client is
    # on HTTPS.
    #
    # This override closes that gap per-request: when the request itself is
    # HTTPS — Rack::Request#ssl? honors X-Forwarded-Proto natively, and the
    # AssumeHttps middleware (#3837/#3843) upgrades the scheme for tunnels
    # that don't forward it — the cookie gets Secure regardless of config.
    #
    # Same invariant as AssumeHttps: upgrade-only. A configured secure:true is
    # never weakened (that path is governed by security_matches? above), and a
    # plain-HTTP request is left untouched, so development over http://
    # continues to receive its (non-Secure) cookie.
    def set_cookie(request, response, cookie)
      cookie[:secure] = true if !cookie[:secure] && request.ssl?
      super
    end

    # Emit the dropped-secure-cookie warning at most once per
    # SECURE_COOKIE_WARN_INTERVAL per process, using the class-level monotonic
    # guard declared above. The constant is referenced explicitly (rather than
    # via self.class) so subclasses can't miss the shared state.
    #
    # The warning carries its own proof: a snapshot of the scheme-detection
    # signals Rack saw at the moment the cookie was dropped (see
    # #scheme_evidence). The next field report then contains the observation
    # directly instead of us reconstructing which hop stripped the scheme.
    def warn_dropped_secure_cookie(request)
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      Onetime::Session::RackStore.secure_cookie_warn_mutex.synchronize do
        last = Onetime::Session::RackStore.secure_cookie_warned_at
        return if last && (now - last) < SECURE_COOKIE_WARN_INTERVAL

        Onetime::Session::RackStore.secure_cookie_warned_at = now
      end

      evidence = scheme_evidence(request)
      message  = '[Session] cookie NOT written: secure cookie over a request the app sees as non-SSL. ' \
                 'Behind a TLS-terminating proxy, forward X-Forwarded-Proto: https or set ASSUME_HTTPS=true.'
      # Only when a scheme header was sent and removed: the remedy is then to
      # trust the proxy, not to make it send a header it already sends.
      unless evidence[:untrusted_scheme_headers].empty?
        message += ' The headers named in untrusted_scheme_headers were sent but removed because the ' \
                   'connecting peer is not a trusted proxy; add the proxy to site.network.trusted_proxy.'
      end

      logger.warn message, evidence
    end

    # Snapshot of the scheme-detection signals Rack consults in Request#scheme.
    # We reach this method only when req.ssl? is already false, so any signal
    # present here definitionally did NOT carry an https value -- its value (or
    # absence) is the diagnostic. rack.url_scheme, X-Forwarded-Proto, X-Forwarded-Ssl
    # and HTTPS are all bare tokens with no client PII, so we log them verbatim:
    # the raw value distinguishes "proxy forwarded http"/"HTTPS=off" from "proxy
    # forwarded nothing" (nil), which a presence boolean would erase -- and it
    # avoids the trap where env.key?('HTTPS') reports true for an explicit
    # HTTPS=off (Rack only treats 'on' as ssl, so `https: "off"` is the honest
    # evidence). HTTP_FORWARDED (RFC 7239) can carry the forwarded client IP in
    # its `for=` parameter, so it stays presence-only to keep PII out of the log.
    #
    # Onetime::Middleware::StripForwardedHost is mounted ABOVE this session
    # middleware and deletes HTTP_FORWARDED outright, leaving the names of
    # what it removed in env['onetime.stripped_forwarded_headers']. Presence
    # is read from both, or the `forwarded:` field would be permanently
    # false — for exactly the "edge speaks only Forwarded" topology it exists
    # to diagnose.
    #
    # The same middleware deletes X-Forwarded-Proto, X-Forwarded-Scheme and
    # X-Forwarded-SSL when the connecting peer is not a trusted proxy. Those
    # then read nil here, the same as a proxy that sent nothing, and the
    # remedy differs (trust the proxy rather than make it send the header).
    # `untrusted_scheme_headers:` lists the env names of the ones that were
    # sent and removed; names only, as for `Forwarded`.
    def scheme_evidence(request)
      env = request.env
      {
        rack_url_scheme: env['rack.url_scheme'],
        x_forwarded_proto: env['HTTP_X_FORWARDED_PROTO'],
        forwarded: forwarded_header_received?(env),
        x_forwarded_ssl: env['HTTP_X_FORWARDED_SSL'],
        https: env['HTTPS'],
        untrusted_scheme_headers: Array(env[STRIPPED_FORWARDED_HEADERS]) & FORWARDED_SCHEME_HEADERS,
      }
    end

    # Presence of RFC 7239 `Forwarded` on the request as the edge sent it,
    # whether it is still in the env or StripForwardedHost already deleted
    # it (and recorded the deletion by name). See #scheme_evidence.
    def forwarded_header_received?(env)
      return true if env.key?('HTTP_FORWARDED')

      Array(env[STRIPPED_FORWARDED_HEADERS]).include?('HTTP_FORWARDED')
    end

    # Validates session ID format
    #
    # Session IDs are plain hex strings (not encrypted):
    # - Must be 64+ hexadecimal characters
    # - Example: "c9803eb969a503006ddcca0b3460b47b9c0f9fafe6a4bb100de20efa1d7d3655"
    #
    # This is just format validation - doesn't check if session exists in Redis
    def valid_session_id?(sid)
      sid = sid.to_s
      return false if sid.empty?

      # A cookie value is client-controlled bytes, not a String the app made.
      # `match?` RAISES ArgumentError on invalid UTF-8 (BACKEND-B5: a request
      # carrying a binary session cookie 500s here before any handler runs),
      # and an unmatchable byte sequence is by definition not a valid sid.
      return false unless sid.valid_encoding?
      return false unless sid.match?(/\A[a-f0-9]{64,}\z/)

      # Additional security checks could go here
      true
    end

    # Verifies HMAC signature to detect tampering
    #
    # SECURITY: Uses constant-time comparison to prevent timing attacks
    #
    # This ensures the session data hasn't been modified since it was written.
    # If someone tries to change Redis value from {"account_id":123} to
    # {"account_id":456}, the HMAC won't match and session will be rejected.
    # Delegates to the canonical {Session::Codec}. Kept as a named method for parity with
    # the session tryout and any caller that verified HMAC directly.
    def valid_hmac?(data, hmac)
      @codec.valid_hmac?(data, hmac)
    end

    # Derives purpose-specific keys from the session master secret using HKDF
    # (RFC 5869). Delegates to the {Session::Codec} so there is one derivation of record.
    def derive_key(purpose)
      @codec.derive_key(purpose)
    end

    # Computes the HMAC signature for session data (delegates to {Session::Codec}).
    def compute_hmac(data)
      @codec.compute_hmac(data)
    end

    # Encrypts session data using AES-256-GCM (delegates to {Session::Codec}).
    # Output: `iv[12] + auth_tag[16] + ciphertext` (binary).
    def encrypt_data(plaintext)
      @codec.encrypt_data(plaintext)
    end

    # Decrypts AES-256-GCM session data (delegates to {Session::Codec}). Returns the
    # plaintext JSON string, or nil on a short/tampered/undecryptable value.
    def decrypt_data(encrypted_data)
      @codec.decrypt_data(encrypted_data)
    end

    # READ SESSION FROM REDIS
    # =======================
    #
    # Flow:
    # 1. Extract session ID from cookie (plain text hex string)
    # 2. Validate ID format
    # 3. Load data from Redis: session:SESSION_ID
    # 4. Refuse an ID that was ended (Onetime::Session::Ended)
    # 5. Verify HMAC signature
    # 6. Decode Base64 to get encrypted binary data
    # 7. Decrypt AES-256-GCM encrypted data
    # 8. Parse JSON and return session data hash
    #
    # RODAUTH LOGIN FAILURE EXAMPLE:
    # ==============================
    #
    # When Rodauth checks if user is logged in:
    #   logged_in? => session_value => env['rack.session'][:account_id]
    #
    # Login fails ("Please login to continue") if:
    #
    # 1. Wrong cookie name in request:
    #    Cookie: session=abc123  ❌ (should be onetime.session=abc123)
    #
    # 2. Invalid session ID format:
    #    Cookie: onetime.session=invalid  ❌ (must be 64+ hex chars)
    #
    # 3. Session ID doesn't exist in Redis:
    #    Redis GET session:abc123 => nil  ❌ (expired or never created)
    #
    # 4. HMAC verification fails:
    #    Redis value: "data--wrong_hmac"  ❌ (data was tampered with)
    #    Result: Returns empty session {} instead of {account_id: 123}
    #
    # 5. Session data missing account_id:
    #    Redis value valid, but JSON is {}  ❌ (session exists but not logged in)
    #
    # In all failure cases, env['rack.session'][:account_id] is nil/missing,
    # so Rodauth's logged_in? returns false.
    def find_session(request, sid)
      # Parent class already extracts sid from cookies
      # sid may be a SessionId object or nil
      sid_string = sid.respond_to?(:public_id) ? sid.public_id : sid
      handle     = log_handle(sid_string)

      session_logger.trace 'Session lookup initiated',
        {
          session_handle: handle,
          sid_type: sid.class.name,
          operation: 'read',
        }

      # Only generate new sid if none provided or invalid
      unless sid_string && valid_session_id?(sid_string)
        session_logger.trace 'Session ID invalid or missing',
          {
            session_handle: handle,
            valid: false,
            operation: 'read',
          }

        new_sid = generate_sid
        session_logger.trace 'New session created',
          {
            session_handle: log_handle(new_sid),
            operation: 'read',
          }

        return [new_sid, {}]
      end

      begin
        # Load from Redis using session ID
        # Key format: session:c9803eb969a503006ddcca0b3460b47b9c0f9fafe6a4bb100de20efa1d7d3655
        stringkey   = get_stringkey(sid_string)
        stored_data = stringkey.value if stringkey

        session_logger.trace 'Redis lookup complete',
          {
            session_handle: handle,
            has_data: !stored_data.nil?,
            data_size: stored_data&.bytesize,
            ttl: stringkey&.ttl,
            operation: 'read',
          }

        # If no data stored, return empty session
        # This happens when session expired or was never created
        unless stored_data
          session_logger.trace 'No session data found',
            {
              session_handle: handle,
              operation: 'read',
            }

          # A cookie naming a blob that does not exist never keeps its id:
          # the empty session starts under an id this server generated, as
          # stock Rack's persisted stores do. Two cases ride on it. An id the
          # server never issued (planted by a sibling subdomain, or guessed)
          # is not adopted as a session id. And an id that was ended on
          # purpose (revoked from another device, a logout whose response
          # this browser has not applied yet) cannot be written under while
          # its Onetime::Session::Ended marker lives, so an empty session kept
          # under it would lose its CSRF token and the next sign-in with it.
          request.env[NOT_LOADED] = sid_string if request.respond_to?(:env)
          new_sid                 = generate_sid
          session_logger.debug 'Session id without a blob replaced',
            {
              session_handle: handle,
              new_session_handle: log_handle(new_sid),
              operation: 'read',
            }
          return [new_sid, {}]  # Empty session - Rodauth sees this as "not logged in"
        end

        # The session was ended, and this is the copy of a request that was
        # still in flight. #write_session takes such a copy back out right
        # after its SET, but a request that reads in between would be signed in.
        # AFTER the GET, never before it: a copy that was written after the
        # marker is then always found with it. The delete is for a copy whose
        # writer did not get that far. An id is random and never issued twice,
        # so nothing else can be under it.
        if Onetime::Session::Ended.ended?(sid_string, dbclient: @dbclient)
          session_logger.info 'Session read refused: the session was ended',
            {
              session_handle: handle,
              operation: 'read',
            }
          request.env[NOT_LOADED] = sid_string if request.respond_to?(:env)
          stringkey.del
          Onetime::Session::Sidecar.purge(sid_string, dbclient: @dbclient)
          return [generate_sid, {}]
        end

        # Split stored data into base64 data and HMAC signature
        # Format: "eyJhY2NvdW50X2lkIjoxMjN9...--a3f5e8d9c2b1..."
        data, hmac = stored_data.split('--', 2)

        session_logger.trace 'HMAC verification',
          {
            session_handle: handle,
            has_hmac: !hmac.nil?,
            data_length: data&.length,
            hmac_length: hmac&.length,
            operation: 'read',
          }

        # Verify HMAC to detect tampering
        # If someone modified Redis value, HMAC won't match
        unless hmac && valid_hmac?(data, hmac)
          session_logger.warn 'Session HMAC verification failed',
            {
              session_handle: handle,
              has_hmac: !hmac.nil?,
              operation: 'read',
            }

          # Session tampered with - create new session
          new_sid = generate_sid
          return [new_sid, {}]  # Empty session - Rodauth sees "not logged in"
        end

        # Decode Base64 to get encrypted binary data
        encrypted_data = Base64.strict_decode64(data)
        session_logger.trace 'Base64 decode complete',
          {
            session_handle: handle,
            encrypted_size: encrypted_data.bytesize,
            operation: 'read',
          }

        # Decrypt AES-256-GCM encrypted data
        decrypted_data = decrypt_data(encrypted_data)
        unless decrypted_data
          session_logger.warn 'Session decryption failed',
            {
              session_handle: handle,
              operation: 'read',
            }
          new_sid = generate_sid
          return [new_sid, {}]
        end

        session_logger.trace 'AES-256-GCM decryption complete',
          {
            session_handle: handle,
            decrypted_size: decrypted_data.bytesize,
            operation: 'read',
          }

        # Parse JSON to get session hash
        # Example: {"account_id":123,"awaiting_mfa":true}
        session_data = Familia::JsonSerializer.parse(decrypted_data)

        # The blob's absolute deadlines are decided HERE, on the read, not by
        # the key's TTL (which is an eviction hint this write path sizes; see
        # #absolute_remaining). A session past its remember-me deadline or
        # its lifetime deadline is ended the way a logout ends it: marker,
        # blob, sidecars, metadata, and a fresh empty session under a new
        # id, so an in-flight request that loaded it before the deadline
        # cannot write it back as a live session (Onetime::Session::Ended).
        # Read-time is the one place this can be decided for both auth
        # modes: simple mode has no active-session row, and in full mode the
        # row (Onetime::Session::ActiveSessionGate) is checked only after this.
        lapsed = lapsed_deadline(session_data)
        if lapsed
          session_logger.info 'Session past its absolute deadline; ended',
            {
              session_handle: handle,
              deadline: lapsed,
              authenticated_at: session_data['authenticated_at'],
              operation: 'read',
            }
          new_sid = delete_session(request, sid_string, nil)
          return [new_sid, {}]
        end

        # Overlay externalized per-value fields (sidecar keys with their own
        # TTLs) onto the decoded hash. A blob-resident copy WINS over the
        # sidecar value: the blob still carrying an externalized field means
        # its last write happened without a successful sidecar commit (a
        # pre-deploy writer, or the commit-failure fallback below that keeps
        # fields in the blob), so the blob copy is at least as fresh and the
        # next commit heals the sidecar from it — a stale sidecar value must
        # never be laundered back to freshness (see Session::Sidecar#merge).
        # Runs ONLY on this
        # authentic-blob path — a missing/tampered blob must present as {} with
        # its sidecars inert. Own rescue: a sidecar read failure degrades to
        # "unmerged" (fields simply absent — the safe state by the admission
        # rule); it must never fall through to the outer rescue below, which
        # would mint a fresh sid and log the user out over a convenience read.
        # The merged field list is stashed in the env so write_session can
        # translate an app-side `sess.delete(field)` into a sidecar DEL.
        begin
          merged                                        = Onetime::Session::Sidecar.merge(sid_string, session_data, dbclient: @dbclient, codec: @codec)
          session_data                                  = merged[:data]
          request.env['onetime.session.sidecar_merged'] = merged[:fields] if request.respond_to?(:env)
        rescue StandardError => ex
          session_logger.error 'Sidecar merge failed (skipped)',
            {
              session_handle: handle,
              error: ex.message,
              error_class: ex.class.name,
              operation: 'read',
            }
        end

        # Deliberately sparse (audit L-3/L-4): no account_id/external_id, no
        # MFA/auth-state fields, no key names. A key count plus a single
        # authenticated boolean is what session debugging actually needs; the
        # full contents are one Redis GET away for someone with access.
        session_logger.trace 'Session loaded successfully',
          {
            session_handle: handle,
            key_count: session_data.size,
            authenticated: session_data['authenticated'] == true,
            operation: 'read',
          }

        # A remembered session's lifetime is known from here on, so anything
        # that sizes a key to this request's session lifetime (the snapshot
        # ordering counter, ADR-046) sees the fixed one, not the default.
        apply_cookie_lifetime(request, Onetime::Session::RememberMe.remaining(session_data))

        # Return session data - this becomes env['rack.session']
        # Rodauth checks env['rack.session'][:account_id] to verify login
        [sid, session_data]
      rescue StandardError => ex
        # Log error with structured context
        session_logger.error 'Error reading session',
          {
            session_handle: handle,
            error: ex.message,
            error_class: ex.class.name,
            backtrace: ex.backtrace&.first(5),
            operation: 'read',
          }

        # Return new session on any error
        # This also causes Rodauth to see "not logged in"
        [generate_sid, {}]
      end
    end

    # WRITE SESSION TO REDIS
    # ======================
    #
    # Flow:
    # 1. Serialize session data to JSON
    #    {"account_id":123,"awaiting_mfa":true} => '{"account_id":123,...}'
    #
    # 2. Encrypt with AES-256-GCM (confidentiality at rest)
    #    => iv + auth_tag + ciphertext (binary)
    #
    # 3. Base64 encode (for safe storage of binary data)
    #    => "eyJhY2NvdW50X2lkIjoxMjN9..."
    #
    # 4. Compute HMAC signature (prevents tampering)
    #    => "a3f5e8d9c2b1..."
    #
    # 4. Combine with separator
    #    => "eyJhY2NvdW50X2lkIjoxMjN9...--a3f5e8d9c2b1..."
    #
    # 5. Store in Redis with TTL
    #    SET session:SESSION_ID "data--hmac" EX 86400
    #
    # 6. Cookie contains just the session ID (not encrypted)
    #    Set-Cookie: onetime.session=c9803eb...
    def write_session(request, sid, session_data, options)
      # Extract string ID from SessionId object if needed
      sid_string = sid.respond_to?(:public_id) ? sid.public_id : sid
      handle     = log_handle(sid_string)

      # No id to write under: #delete_session refused to move this session to a
      # new one (Onetime::Session::Rotation), so there is nothing to save.
      if sid_string.to_s.empty?
        session_logger.info 'Session write skipped: the session has no id', { operation: 'write' }
        return false
      end

      # Tracks whether the blob SET at line ~783 actually completed. The outer
      # rescue below uses this to know if a compensating DEL is required: an
      # exception raised AFTER the SET (notably the Session::Ended.ended? check
      # at line ~820, which raises on a datastore error by design) would
      # otherwise leave a freshly-written blob under an already-ended sid and
      # the browser would keep a working session. False by default so a
      # pre-SET failure never triggers a spurious cleanup on a key that may
      # belong to a concurrent writer.
      blob_written = false
      stringkey    = nil

      session_logger.trace 'Session write initiated',
        {
          session_handle: handle,
          key_count: session_data&.size,
          session_data_class: session_data.class.name,
          operation: 'write',
        }

      # Externalize registered per-value fields BEFORE serialization: commit
      # strips them from the hash and stores them as sibling keys with their
      # own (blob-clamped) TTLs, DELeting any field the app removed since the
      # read-side merge (the env stash). Own rescue, same contract as the
      # TrackMetadata sidecar below: a failure here must NEVER reach this
      # method's outer rescue (which returns false and drops the cookie) — on
      # error the original hash is preserved, so the fields simply stay in the
      # blob for this cycle (data safe; only the independent TTL degrades to
      # the blob's). This runs before anything reads `authenticated` /
      # `external_id`, and those fields are never externalized, so the
      # TrackMetadata gate below is unaffected.
      # The TTL this write gives the blob (#4455). Activity resets it to
      # @expire_after, as always. A request that is not activity (a passive
      # poll, or one a session gate refused) keeps whatever the blob had left.
      # A remembered session gets the time left to its fixed deadline either
      # way, and no session outlives its absolute deadline (#absolute_remaining):
      # when that is nearer than the rolling lifetime it bounds the blob, and
      # a write that straddled the deadline (read before, commit after) gets
      # a blob the next read ends anyway (find_session), so it is given the
      # shortest TTL Redis takes rather than a rolling one. Read here, before
      # the SET below replaces the key.
      remembered_ttl = Onetime::Session::RememberMe.remaining(session_data)
      rolling_ttl    = remembered_ttl || expiration_for_write(sid_string, request.respond_to?(:env) ? request.env : nil)
      absolute       = absolute_remaining(session_data)
      bounded_ttl    = [absolute, LAPSED_TTL].max if absolute && (rolling_ttl.nil? || absolute < rolling_ttl)
      write_ttl      = bounded_ttl || rolling_ttl

      # The cookie Rack sets after this returns ends with the blob: at the
      # remember deadline, at the absolute deadline when that bounded the
      # blob, or @expire_after from now as always. Set on every write because
      # the session read may have been remembered and this write, after a
      # logout or a new sign-in, not.
      apply_cookie_lifetime(options, bounded_ttl || remembered_ttl)

      begin
        merged_fields = request.respond_to?(:env) ? request.env['onetime.session.sidecar_merged'] : nil
        # ceiling: the blob is set to write_ttl below in this same request, so
        # write_ttl — not the blob's about-to-be-overwritten remaining TTL — is
        # the authoritative clamp ceiling for the sidecar keys commit writes
        # (Session::Sidecar#ttl_ceiling treats a passed ceiling as
        # `authoritative:`). This also covers the FIRST commit, where the blob
        # key does not exist yet so no ceiling could be read off it.
        session_data  = Onetime::Session::Sidecar.commit(
          sid_string,
          session_data,
          merged: merged_fields,
          dbclient: @dbclient,
          codec: @codec,
          ceiling: write_ttl,
        )
      rescue StandardError => ex
        session_logger.error 'Sidecar commit failed (fields stay in blob)',
          {
            session_handle: handle,
            error: ex.message,
            error_class: ex.class.name,
            operation: 'write',
          }
      end

      # Step 1: Serialize session data to JSON
      # Example: {"account_id":123,"awaiting_mfa":true}
      json_data = Familia::JsonSerializer.dump(session_data)
      session_logger.trace 'JSON serialization complete',
        {
          session_handle: handle,
          json_size: json_data.bytesize,
          operation: 'write',
        }

      # Step 2: Encrypt with AES-256-GCM
      # Provides confidentiality at rest in Redis
      encrypted_data = encrypt_data(json_data)
      session_logger.trace 'AES-256-GCM encryption complete',
        {
          session_handle: handle,
          encrypted_size: encrypted_data.bytesize,
          operation: 'write',
        }

      # Step 3: Base64 encode (for safe storage of binary encrypted data)
      encoded = Base64.strict_encode64(encrypted_data)
      session_logger.trace 'Base64 encoding complete',
        {
          session_handle: handle,
          encoded_size: encoded.bytesize,
          operation: 'write',
        }

      # Step 4: Compute HMAC signature for integrity verification
      # This proves the data hasn't been modified
      hmac        = compute_hmac(encoded)
      signed_data = "#{encoded}--#{hmac}"

      session_logger.trace 'HMAC computation complete',
        {
          session_handle: handle,
          hmac_length: hmac.length,
          signed_data_size: signed_data.bytesize,
          operation: 'write',
        }

      # Step 5: Get or create StringKey for this session
      stringkey = get_stringkey(sid_string)

      # Step 6: Save to Redis
      # Key: session:c9803eb969a503006ddcca0b3460b47b9c0f9fafe6a4bb100de20efa1d7d3655
      # Value: eyJhY2NvdW50X2lkIjoxMjN9...--a3f5e8d9c2b1...
      stringkey.set(signed_data)
      blob_written = true
      # NOTE: no redis_key field — the dbkey embeds the full sid, which must
      # never reach the logs (audit L-3). It is derivable: session:<sid>.
      session_logger.trace 'Redis SET complete',
        {
          session_handle: handle,
          operation: 'write',
        }

      # Step 7: Update expiration if configured. StringKey#set has already
      # applied the default (@expire_after); this is what makes write_ttl win
      # when the request was not activity.
      if write_ttl && write_ttl > 0
        stringkey.update_expiration(expiration: write_ttl)
        session_logger.trace 'Expiration updated',
          {
            session_handle: handle,
            expire_after: write_ttl,
            activity: write_ttl == @expire_after,
            operation: 'write',
          }

      end

      # The session was ended while this request held it (a logout or a
      # revocation that ran between this request's read and this write): take
      # the copy back out and report the write as not saved, so Rack sends no
      # cookie either (RISK-2026-09-19-01). AFTER the SET, never before it;
      # see Onetime::Session::Ended for why only this order closes the race. An
      # error here reaches the outer rescue: a write that could not be checked
      # is not reported as saved.
      #
      # Asked in both auth modes. In full mode a LOGOUT also removes the
      # active-session row, which makes a written-back copy refusable
      # (Onetime::Session::ActiveSessionGate.end_session), but a single-session revoke
      # (Operations::Sessions::RevokeForCustomer, DeleteSession) deletes only
      # the blob and leaves the row, so the row does not cover every way a
      # session ends. The EXISTS costs this method nothing net: it takes the
      # place of the TTL read that used to feed the trace line at the end.
      #
      # The same goes for an id this request renewed: the logout or the
      # revocation then named the old id, and its marker says so.
      renewed = renewed_from(options)
      if Onetime::Session::Ended.ended?(sid_string, dbclient: @dbclient) ||
         !renewed.all? { |old, nonce| Onetime::Session::Ended.renewal_stands?(old, nonce, dbclient: @dbclient) }
        stringkey.del
        Onetime::Session::Sidecar.purge(sid_string, dbclient: @dbclient)
        session_logger.info 'Session write refused: the session was ended during this request',
          {
            session_handle: handle,
            operation: 'write',
          }
        return false
      end

      # Best-effort per-customer session sidecar (spec 40; adaptation #2). This
      # is the ONLY request-path point where the plain sid and the post-login
      # session_data are both present, and it commits ~per request so the sidecar
      # refreshes last_activity naturally. Gated to authenticated sessions so
      # anonymous/CSRF-only writes skip it entirely.
      #
      # CRITICAL: wrapped in its OWN begin/rescue so a sidecar failure can NEVER
      # fall through to this method's outer rescue — that rescue returns `false`,
      # which Rack reads as "session not persisted" and may drop the cookie,
      # breaking auth for every request. The sidecar is a convenience index; it
      # must never be able to fail the session write.
      if session_data && session_data['authenticated'] && session_data['external_id']
        begin
          Onetime::Operations::Sessions::TrackMetadata.new(
            session_id: sid_string,
            session_data: session_data,
            env: request.respond_to?(:env) ? request.env : nil,
          ).call
        rescue StandardError => ex
          session_logger.error 'Session metadata sidecar failed (swallowed)',
            {
              session_handle: handle,
              error: ex.message,
              error_class: ex.class.name,
              operation: 'write',
            }
        end
      end

      # Only now: until the new id is in the index, the old entry is how
      # "revoke all" finds this session. Best-effort.
      renewed.each_key do |old|
        Onetime::Session::Rotation.forget_old_index_entry(session_data && session_data['external_id'], old)
      end

      # Calculate session data metrics for logging
      # The TTL is the one this method just set, not a second read of it.
      data_size  = signed_data.bytesize
      ttl_value  = (write_ttl && write_ttl > 0 ? write_ttl : @expire_after).to_i
      expires_at = ttl_value > 0 ? Time.now + ttl_value : nil

      # Deliberately sparse (audit L-3/L-4): the old entry logged account_id,
      # external_id, authenticated_at, MFA state and every session key name —
      # a full auth-state disclosure if trace ever ran in production. Size,
      # TTL and a single authenticated boolean cover the debugging need.
      session_logger.trace 'Session saved successfully',
        {
          session_handle: handle,
          key_count: session_data&.size,
          authenticated: session_data&.[]('authenticated') == true,
          ttl: ttl_value,
          data_size: data_size,
          expires_at: expires_at,
          operation: 'write',
        }

      # Return the original sid (may be SessionId object)
      # The parent Rack middleware will set the cookie:
      # Set-Cookie: onetime.session=c9803eb... (just the session ID, not encrypted)
      sid
    rescue StandardError => ex
      # Log error with structured context
      session_logger.error 'Error writing session',
        {
          session_handle: handle,
          key_count: session_data&.size,
          error: ex.message,
          error_class: ex.class.name,
          backtrace: ex.backtrace&.first(5),
          operation: 'write',
        }

      # Compensating delete (RISK-2026-09-19-01): if the blob SET completed
      # before the exception (e.g. Onetime::Session::Ended.ended? raised on a
      # datastore error), the freshly-written blob would otherwise survive
      # under an already-ended sid and the browser would keep a working
      # session. Mirror the successful ended?-true branch: del + purge the
      # sidecars. Gated on blob_written so a pre-SET failure never touches a
      # key that may belong to a concurrent writer.
      #
      # Own begin/rescue so a cleanup failure cannot mask the original
      # exception; the rescue keeps this method's original return value.
      if blob_written
        begin
          stringkey&.del
          Onetime::Session::Sidecar.purge(sid_string, dbclient: @dbclient)
          session_logger.info 'Session write failed; compensating delete attempted',
            {
              session_handle: handle,
              error: ex.message,
              error_class: ex.class.name,
              operation: 'write',
            }
        rescue StandardError => cleanup_ex
          session_logger.error 'Session write compensating delete failed',
            {
              session_handle: handle,
              original_error: ex.message,
              cleanup_error: cleanup_ex.message,
              cleanup_error_class: cleanup_ex.class.name,
              operation: 'write',
            }
        end
      end

      # Return false to indicate failure
      false
    end

    # Seconds left to the blob's absolute deadline
    # ({Onetime::Session::RackStore.absolute_deadline}), or nil when none applies. Zero
    # or negative means lapsed.
    #
    # @param session_data [Hash, nil]
    # @return [Integer, nil]
    def absolute_remaining(session_data, now: Time.now)
      deadline = self.class.absolute_deadline(session_data)
      return nil unless deadline

      deadline - now.to_i
    end

    # Which absolute deadline the session is past, for the read-time check
    # in #find_session: 'remember' or 'lifetime', or nil while inside both
    # (or when none applies). Named for the log line, as the gate names the
    # row's.
    #
    # @return [String, nil]
    def lapsed_deadline(session_data, now: Time.now)
      remaining = absolute_remaining(session_data, now: now)
      return nil if remaining.nil? || remaining.positive?

      remember = session_data[Onetime::Session::RememberMe::SESSION_KEY]
      remember.is_a?(Integer) && remember <= now.to_i ? 'remember' : 'lifetime'
    end

    # The cookie lifetime for this request, in the per-request Rack session
    # options Rack builds the cookie from (commit_session: `expires` from
    # :expire_after, and :max_age, which also becomes the Max-Age
    # attribute). A session with a fixed end in sight (its remember deadline,
    # or an absolute deadline nearer than the rolling lifetime) gets a cookie
    # that ends there, with both attributes; any other gets @expire_after and
    # no Max-Age, which is the default.
    #
    # @param target [Rack::Request, Hash, nil] the request (its env holds the
    #   options) or the options hash itself
    # @param fixed_ttl [Integer, nil] seconds to the session's fixed end
    def apply_cookie_lifetime(target, fixed_ttl)
      options = target.respond_to?(:env) ? target.env[Rack::RACK_SESSION_OPTIONS] : target
      return unless options.respond_to?(:[]=)

      if fixed_ttl
        options[:expire_after] = fixed_ttl
        options[:max_age]      = fixed_ttl
      else
        options[:expire_after] = @expire_after
        options.delete(:max_age)
      end
    end

    # The TTL to give the blob on this write, for a session that is not
    # remembered (a remembered one gets the time to its deadline; see
    # write_session).
    #
    # The blob's TTL is an inactivity clock: the only one in simple auth mode,
    # and the shorter of two in full mode. Resetting it on every write is what
    # keeps an active user signed in, and is exactly what a request that is not
    # activity must not do (Onetime::Session::Activity): a tab that only polls
    # GET /bootstrap/me would otherwise never expire, and a session refused
    # during an authdb outage would come back with a fresh deadline.
    #
    # Such a request keeps the blob's remaining TTL. Redis reports whole
    # seconds rounded down, so repeated polls can only shorten it. A key that
    # does not exist yet (-2: a new or regenerated session) or that has no
    # expiry (-1) gets @expire_after, as does any failure to read the TTL:
    # the fallback is today's behaviour, never an immortal key.
    #
    # The sidecar's snapshot_version counter is refreshed to @expire_after by
    # its own allocator on every ordered request, poll included, so it may
    # outlive the blob by less than @expire_after. It is purged with the
    # session and TTL-bounded otherwise.
    def expiration_for_write(sid_string, env)
      return @expire_after if Onetime::Session::Activity.counts?(env)

      remaining = get_stringkey(sid_string)&.ttl.to_i
      return @expire_after unless remaining.positive?

      @expire_after.to_i.positive? ? [remaining, @expire_after].min : remaining
    rescue StandardError => ex
      session_logger.warn 'Remaining session TTL unreadable; using the default',
        {
          session_handle: log_handle(sid_string),
          error_class: ex.class.name,
          operation: 'write',
        }
      @expire_after
    end

    # The identifier session log lines carry (#4461). The sid is the bearer
    # credential: anyone who can read it out of a log can replay it as the
    # cookie. The handle is a keyed digest of it, the same one the colonel
    # session view shows, so a log line still joins to a session an operator
    # can see and revoke, and cannot be turned back into the sid.
    #
    # @param sid [String, Rack::Session::SessionId, nil]
    # @return [String, nil]
    def log_handle(sid)
      plain = sid.respond_to?(:public_id) ? sid.public_id : sid
      Onetime::SessionMetadata.handle_for(plain)
    rescue StandardError
      nil
    end

    # Clean up expired sessions (optional, can be called periodically)
    # Note: Redis TTL handles this automatically, so manual cleanup isn't required
    def cleanup_expired_sessions
      # This would typically be handled by Redis TTL automatically
      # but you could implement manual cleanup if needed
    end
  end
end
