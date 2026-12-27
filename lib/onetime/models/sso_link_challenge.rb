# lib/onetime/models/sso_link_challenge.rb
#
# frozen_string_literal: true

require 'digest'
require 'securerandom'

require 'rack/utils'

module Onetime
  # SsoLinkChallenge — a single-use, short-lived capability token that carries an
  # unauthenticated SSO sign-in across the password-challenge interstitial
  # (#3840 Phase 3 / #3838 item 1b).
  #
  # ## Why this exists
  #
  # When an UNAUTHENTICATED SSO sign-in resolves to an EXISTING local account that
  # already has a password, the H-3 refusal in account_from_omniauth
  # (apps/web/auth/config/hooks/omniauth.rb) would otherwise dead-end the user at
  # /signin?auth_error=account_exists_link_required. That refusal is correct for
  # SSO-only accounts (nothing to prove), but a password-holding account CAN prove
  # ownership: re-enter the existing password. Phase 3 offers an interstitial that
  # collects that password, verifies it, and only then binds the (provider, issuer,
  # uid) identity — honouring the invariant "email may LOCATE an account; only a
  # demonstrated credential may BIND".
  #
  # The bind cannot happen inside the OmniAuth callback (the password has not been
  # collected yet) and the callback-only auth-hash accessors (omniauth_uid,
  # resolved_issuer, ...) are gone by the time the password POST arrives. So the
  # callback SNAPSHOTS the decision into one of these records and redirects to the
  # interstitial carrying the token; the POST /auth/link-sso handler loads it back.
  #
  # ## Single-use in time (delete-on-consume + short TTL)
  #
  # The token id is the Redis key. The record self-expires after
  # DEFAULT_EXPIRATION seconds (one IdP round-trip), and POST /auth/link-sso
  # DELETES it (#delete!) before it even verifies the password — so a token is
  # good for exactly ONE attempt. This is deliberate and security-load-bearing:
  # Auth::Config.valid_login_and_password? does NOT run through the login route, so
  # it does NOT increment Rodauth's lockout counters. Consuming the token up front
  # means an attacker who mints a challenge (by completing an SSO round-trip that
  # asserts a victim's email) gets ONE password guess per full IdP round-trip, not
  # an unbounded 5-minute oracle. Mirrors the shipped delete-on-consume patterns:
  # Customer#consume_pending_plan_intent! (the #4306 billing-handoff consume)
  # and OrganizationMembership#accept! (one-shot token_lookup consume).
  #
  # ## Not the security boundary
  #
  # Possession of a token proves only that SOMEONE completed an SSO round-trip for
  # this email; it is NOT proof of account ownership. The password check in
  # POST /auth/link-sso is the boundary. The token carries account_id purely as a
  # defence-in-depth consistency check against the account re-located by email at
  # POST time — never as the authorization to bind.
  #
  # ## Bound to the browser session that made the SSO sign-in
  #
  # The password proves who owns the ACCOUNT. It says nothing about who owns the
  # IdP identity in the challenge: that is whoever made the SSO round-trip.
  # The two are the same person only when the password is entered in the browser
  # that made the round-trip. So the challenge records a digest of that browser
  # session's id (#session_digest) and answers to no other session
  # (#issued_to?). Without it, a challenge link handed to the account's owner
  # would have them bind the sender's identity with their own password.
  #
  # The callback redirects the same browser to the interstitial, so the person
  # signing in never leaves the session. Unlike the emailed SsoLinkVerification,
  # which is opened wherever the mail is read, there is no second device here and
  # the binding is strict.
  class SsoLinkChallenge < Familia::Horreum
    feature :expiration

    prefix :sso_link_challenge
    identifier_field :token

    # 5 minutes — comfortably covers one IdP round-trip plus entering a password,
    # short enough to bound the abandoned-challenge / guessing window. Raw seconds
    # (no TimeLiterals refinement needed), matching Onetime::SessionMetadata.
    DEFAULT_EXPIRATION = 300
    default_expiration DEFAULT_EXPIRATION

    field :token       # opaque single-use id; also the identifier and Redis key
    field :provider    # OmniAuth strategy name ('oidc', 'entra', ...) — display + bind
    field :issuer      # resolved issuer for issuer-scoped binding ('' sentinel allowed)
    field :uid         # IdP subject (sub) to bind
    field :email       # normalized email that LOCATED the account — display + login
    field :account_id  # snapshotted account PK — defence-in-depth consistency check
    # SHA-256 of the id of the session that made the SSO round-trip. A digest,
    # so that this record is not a second place a session id can be read from.
    field :session_digest

    class << self
      # Mint a new single-use challenge and persist it with its TTL.
      #
      # @param provider   [String, Symbol] OmniAuth strategy name
      # @param issuer     [String, nil]    resolved issuer ('' sentinel permitted)
      # @param uid        [String]         IdP subject identifier
      # @param email      [String]         normalized email that located the account
      # @param account_id [Integer, String] located account's primary key
      # @param sid        [String, #public_id] id of the browser session that made
      #   the SSO round-trip. Required: a challenge that names no session answers
      #   to none (#issued_to?), so one is not minted.
      # @return [SsoLinkChallenge] the persisted challenge (token available as #token)
      # @raise [ArgumentError] when sid is empty
      def issue(provider:, uid:, email:, account_id:, sid:, issuer: nil)
        if plain_session_id(sid).empty?
          raise ArgumentError, 'an SSO link challenge needs the session that made the sign-in'
        end

        challenge = new(
          token: SecureRandom.urlsafe_base64(32),
          provider: provider.to_s,
          issuer: issuer.to_s,
          uid: uid.to_s,
          email: email.to_s,
          account_id: account_id.to_s,
          session_digest: digest_session(sid),
        )
        challenge.save
        challenge
      end

      # The challenge `token` names, when it was minted for the session `sid`
      # names. nil for an unknown, spent or expired token and for a token from
      # any other session, so a caller answers both the same way. A block is
      # given the challenge that another session presented, for the audit log.
      #
      # @param token [String] the challenge token
      # @param sid   [String, #public_id, nil] the current request's session id
      # @yieldparam refused [SsoLinkChallenge] a challenge minted for another session
      # @return [SsoLinkChallenge, nil]
      def load_for_session(token, sid)
        challenge = load(token)
        return challenge if challenge.nil? || challenge.issued_to?(sid)

        yield challenge if block_given?
        nil
      end

      # @param sid [String, #public_id, nil] a session id
      # @return [String] hex SHA-256 of the plain id
      def digest_session(sid)
        Digest::SHA256.hexdigest(plain_session_id(sid))
      end

      # The plain id, from a string or from the session's own id object
      # (Rack::Session::SessionId), as Onetime::Session::Ended takes it.
      #
      # @param sid [String, #public_id, nil]
      # @return [String] '' when there is none
      def plain_session_id(sid)
        (sid.respond_to?(:public_id) ? sid.public_id : sid).to_s
      end
    end

    # Whether this challenge was minted for the session `sid` names. False for an
    # empty sid, and for a record that names no session: one written before the
    # binding existed is refused, and the person signs in with SSO again.
    #
    # @param sid [String, #public_id, nil] the current request's session id
    # @return [Boolean]
    def issued_to?(sid)
      expected = session_digest.to_s
      return false if expected.empty? || self.class.plain_session_id(sid).empty?

      Rack::Utils.secure_compare(expected, self.class.digest_session(sid))
    end

    # Display-only projection for GET /auth/link-sso/:token. Intentionally omits
    # uid, issuer, and account_id — the interstitial only needs to name the
    # provider and echo the claimed email; nothing else is safe to surface to an
    # unauthenticated caller who merely holds the token.
    def to_display
      { provider: provider, email: email }
    end
  end
end
