# lib/onetime/operations/ratelimit/registry.rb
#
# frozen_string_literal: true

# Central (cross-cutting) admin operation support — see decision D3. The security
# rate limiters (lib/onetime/security/*_rate_limiter.rb) are site-wide perimeter
# infrastructure with no single domain owner, so their admin inspect/reset verbs
# live in the central operations home alongside the other cross-cutting verbs.
#
# This file defines ONLY a frozen registry constant + pure key-derivation
# helpers. It references NO models or Redis at load time — the per-limiter
# database is resolved lazily through a proc — so the delay-boot `bin/ots
# ratelimit` CLI can require it without booting the application.

module Onetime
  module Operations
    module RateLimit
      # SINGLE source of truth mapping each rate-limiter kind to its subject type,
      # its Redis key templates, and the client that holds those keys. The
      # `bin/ots ratelimit keys` CLI aliases its own `LIMITERS` to this so the
      # emitted valkey-cli commands stay byte-identical, and the Inspect/Reset ops
      # derive their keys from the SAME templates — write the key shape once.
      #
      # `keys` are `format`-style templates: `%s` is filled with the subject. This
      # is the golden-master contract the CLI emits; do not reshape it.
      #
      # `scan_keys` (optional) are `format`-style SCAN MATCH templates for tiers
      # whose keys carry a VARIABLE suffix — e.g. the per-IP lockouts written by
      # the two-tier passphrase / login limiters (`...:{subject}:{ip}`). The
      # exact `keys` above cannot name them (the {ip} is unknown), so the
      # Inspect/Reset ops expand these patterns and SCAN for matches (RL-1). The
      # static-key `bin/ots ratelimit keys` CLI ignores `scan_keys` — it only
      # emits commands for concrete keys. Keep these templates byte-identical
      # with the private `*_key` methods in the matching security module.
      #
      # `dbclient` is a proc (evaluated at call time, never at require) returning
      # the Redis/Valkey client whose shard holds the limiter's keys — matching the
      # `redis` accessor inside each `lib/onetime/security/*_rate_limiter.rb`.
      module Registry
        LIMITERS = {
          'passphrase' => {
            subject: 'secret identifier',
            keys: ['passphrase:attempts:%s', 'passphrase:locked:%s'],
            scan_keys: ['passphrase:attempts:%s:*', 'passphrase:locked:%s:*'],
            dbclient: -> { Onetime::Secret.dbclient },
          },
          'invite' => {
            subject: 'IP address',
            keys: ['invite_attempts:%s', 'invite_locked:%s'],
            dbclient: -> { Onetime::Secret.dbclient },
          },
          # The limiter keys on the first 320 characters of the submitted login
          # (LoginRateLimiter::MAX_EMAIL_KEY_LENGTH). No legal address is longer.
          # ResetRateLimit refuses a colonel's reset of their OWN address here, as
          # it does for the colonel_* rows below.
          'login' => {
            subject: 'email',
            keys: ['login:attempts:%s', 'login:locked:%s'],
            scan_keys: ['login:attempts:%s:*', 'login:locked:%s:*'],
            dbclient: -> { Onetime::Customer.dbclient },
          },
          # Two entries because ResetRequestRateLimiter has two subject TYPES and
          # a `keys` template takes one subject. Both live on the Customer shard,
          # matching its `reset_request_redis`. SUBJECTS ARE THE STORED FORM: the
          # IP is the privacy-masked value the middleware resolved (/24 IPv4, /48
          # IPv6), not the raw address; the email is normalized (strip + NFC +
          # case-fold). A raw address or mixed-case login reads back `not_set`.
          # Requests that reached the app with no client IP (otto 2.13) share
          # the subject `no-client-ip` (Onetime::Security::NoClientIp), here and
          # in the create_account_ip and create_secret rows below.
          'reset_request_ip' => {
            subject: 'masked client IP (/24 IPv4, /48 IPv6), or no-client-ip',
            keys: ['reset_request:attempts:ip:%s', 'reset_request:locked:ip:%s'],
            dbclient: -> { Onetime::Customer.dbclient },
          },
          'reset_request_email' => {
            subject: 'normalized email (strip + NFC + case-fold)',
            keys: ['reset_request:attempts:email:%s', 'reset_request:locked:email:%s'],
            dbclient: -> { Onetime::Customer.dbclient },
          },
          # The same limiter's :email_login_request scope (POST
          # /auth/email-login-request, RISK-2026-08-14-M04): two subject TYPES,
          # the same stored forms and the same Customer shard as the two rows
          # above, under its own key prefix (ResetRequestRateLimiter::SCOPES).
          'email_login_request_ip' => {
            subject: 'masked client IP (/24 IPv4, /48 IPv6), or no-client-ip',
            keys: ['email_login_request:attempts:ip:%s', 'email_login_request:locked:ip:%s'],
            dbclient: -> { Onetime::Customer.dbclient },
          },
          'email_login_request_email' => {
            subject: 'normalized email (strip + NFC + case-fold)',
            keys: ['email_login_request:attempts:email:%s', 'email_login_request:locked:email:%s'],
            dbclient: -> { Onetime::Customer.dbclient },
          },
          # The same limiter's :verification_resend scope (POST
          # /api/account/resend-verification-email in both auth modes, and
          # /auth/verify-account-resend in full mode).
          'verification_resend_ip' => {
            subject: 'masked client IP (/24 IPv4, /48 IPv6), or no-client-ip',
            keys: ['verification_resend:attempts:ip:%s', 'verification_resend:locked:ip:%s'],
            dbclient: -> { Onetime::Customer.dbclient },
          },
          'verification_resend_email' => {
            subject: 'normalized email (strip + NFC + case-fold)',
            keys: ['verification_resend:attempts:email:%s', 'verification_resend:locked:email:%s'],
            dbclient: -> { Onetime::Customer.dbclient },
          },
          # The same limiter's :unlock_account_request scope (POST
          # /auth/unlock-account-request, full mode).
          'unlock_account_request_ip' => {
            subject: 'masked client IP (/24 IPv4, /48 IPv6), or no-client-ip',
            keys: ['unlock_account_request:attempts:ip:%s', 'unlock_account_request:locked:ip:%s'],
            dbclient: -> { Onetime::Customer.dbclient },
          },
          'unlock_account_request_email' => {
            subject: 'normalized email (strip + NFC + case-fold)',
            keys: ['unlock_account_request:attempts:email:%s', 'unlock_account_request:locked:email:%s'],
            dbclient: -> { Onetime::Customer.dbclient },
          },
          # Single-tier IP limiter on unauthenticated account creation. SUBJECT
          # IS THE STORED FORM: the privacy-masked IP (/24 IPv4, /48 IPv6), not
          # the raw address and not the /16-obscured form the lockout log line
          # prints. A raw address reads back `not_set`.
          'create_account_ip' => {
            subject: 'masked client IP (/24 IPv4, /48 IPv6), or no-client-ip',
            keys: ['create_account:attempts:ip:%s', 'create_account:locked:ip:%s'],
            dbclient: -> { Onetime::Customer.dbclient },
          },
          # Failed full-mode sign-ins from one masked client IP, across
          # every account (LoginSourceRateLimiter). Customer shard.
          'login_source_ip' => {
            subject: 'masked client IP (/24 IPv4, /48 IPv6)',
            keys: ['login_source:attempts:ip:%s', 'login_source:locked:ip:%s'],
            dbclient: -> { Onetime::Customer.dbclient },
          },
          # Colonel step-up (sudo) attempts (#4327), keyed on the acting
          # colonel's PUBLIC external id — never an objid, never a session id
          # (Rack aliases SessionId#to_s to the live bearer cookie). Customer
          # shard, matching ColonelRateLimiter#colonel_rate_limit_redis. Keep
          # these templates byte-identical with that module's key builder or the
          # CLI, Inspect and Reset cannot see the keys.
          'colonel_elevation' => {
            subject: 'colonel external id (extid)',
            keys: ['colonel:elevation:attempts:%s', 'colonel:elevation:locked:%s'],
            dbclient: -> { Onetime::Customer.dbclient },
          },
          # The broad colonel-mutation bucket (#4329): every mutating colonel
          # verb, charged from ColonelAPI::Logic::Base#initialize. Resetting
          # THIS one over POST /ratelimit/reset is self-defeating (the reset is
          # itself a mutation) — clear it with the valkey-cli commands
          # `bin/ots ratelimit keys colonel_mutation <extid>` prints.
          'colonel_mutation' => {
            subject: 'colonel external id (extid)',
            keys: ['colonel:mutation:attempts:%s', 'colonel:mutation:locked:%s'],
            dbclient: -> { Onetime::Customer.dbclient },
          },
          # The tight TIER 1 bucket (#4329). This row MUST exist so the limiter is
          # resettable at all. Recovery is a PEER colonel calling POST
          # /ratelimit/reset (a TIER 2 verb, still reachable while the destructive
          # bucket is exhausted) or the CLI: ResetRateLimit refuses SELF-reset of
          # any colonel_* bucket over HTTP (#4329 review), since a leaked cookie
          # could otherwise clear its own destructive/elevation lockout in a loop.
          'colonel_destructive' => {
            subject: 'colonel external id (extid)',
            keys: ['colonel:destructive:attempts:%s', 'colonel:destructive:locked:%s'],
            dbclient: -> { Onetime::Customer.dbclient },
          },
          # The two session reads that resolve an opaque handle and may fall
          # back to a bounded keyspace scan (#4329 / #4330).
          'colonel_handle_resolve' => {
            subject: 'colonel external id (extid)',
            keys: ['colonel:handle_resolve:attempts:%s', 'colonel:handle_resolve:locked:%s'],
            dbclient: -> { Onetime::Customer.dbclient },
          },
          'dns' => {
            subject: 'domain identifier (sanitized)',
            keys: ['dns:ratelimit:%s'],
            dbclient: -> { Onetime::CustomDomain.dbclient },
          },
          # Single-tier IP limiter on anonymous secret creation (finding F-02).
          # SUBJECT IS THE STORED FORM: the privacy-masked IP (/24 IPv4, /48
          # IPv6), not the raw address and not the /16-obscured form the lockout
          # log line prints. Lives on the Secret shard, matching the limiter's
          # own `redis` accessor. A raw address reads back `not_set`.
          'create_secret' => {
            subject: 'masked client IP (/24 IPv4, /48 IPv6), or no-client-ip',
            keys: ['create_secret:attempts:ip:%s', 'create_secret:locked:ip:%s'],
            dbclient: -> { Onetime::Secret.dbclient },
          },
          # "Check saved configuration" runs on a custom domain's SSO record
          # (POST /api/domains/:extid/sso/diagnostics), keyed on the acting
          # customer's PUBLIC external id. Customer shard, matching
          # SsoDiagnosticsRateLimiter#sso_diagnostics_redis.
          'sso_diagnostics' => {
            subject: 'customer external id (extid)',
            keys: ['sso_diagnostics:attempts:%s', 'sso_diagnostics:locked:%s'],
            dbclient: -> { Onetime::Customer.dbclient },
          },
          # "Fetch from metadata" on a custom domain's SAML settings
          # (POST /api/domains/:extid/sso/metadata), keyed on the acting
          # customer's PUBLIC external id. Customer shard, matching
          # SsoMetadataFetchRateLimiter#sso_metadata_fetch_redis.
          'sso_metadata_fetch' => {
            subject: 'customer external id (extid)',
            keys: ['sso_metadata_fetch:attempts:%s', 'sso_metadata_fetch:locked:%s'],
            dbclient: -> { Onetime::Customer.dbclient },
          },
          # "Send test" on a custom domain's email sender
          # (POST /api/domains/:extid/email-config/test), keyed on the acting
          # customer's PUBLIC external id. Customer shard, matching
          # PerCustomerRateLimit.redis.
          'sender_test_email' => {
            subject: 'customer external id (extid)',
            keys: ['sender_test_email:attempts:%s', 'sender_test_email:locked:%s'],
            dbclient: -> { Onetime::Customer.dbclient },
          },
          # DomainVerifyRateLimiter, keyed on the acting customer's PUBLIC external
          # id. Customer shard, matching PerCustomerRateLimit.redis.
          'domain_verify' => {
            subject: 'customer external id (extid)',
            keys: ['domain_verify:attempts:%s', 'domain_verify:locked:%s'],
            dbclient: -> { Onetime::Customer.dbclient },
          },
          # InvitationCreateRateLimiter, keyed on the acting customer's PUBLIC external
          # id. Customer shard, matching PerCustomerRateLimit.redis.
          'invitation_create' => {
            subject: 'customer external id (extid)',
            keys: ['invitation_create:attempts:%s', 'invitation_create:locked:%s'],
            dbclient: -> { Onetime::Customer.dbclient },
          },
          # OrganizationDeleteRateLimiter, keyed on the acting customer's PUBLIC external
          # id. Customer shard, matching PerCustomerRateLimit.redis.
          'organization_delete' => {
            subject: 'customer external id (extid)',
            keys: ['organization_delete:attempts:%s', 'organization_delete:locked:%s'],
            dbclient: -> { Onetime::Customer.dbclient },
          },
        }.freeze

        # Redis glob metacharacters escaped when a subject is interpolated into a
        # SCAN MATCH pattern, so a subject like an email can never widen the
        # match (only the trailing template `*` stays a wildcard).
        SCAN_GLOB_METACHARS = /[\\*?\[\]]/

        # COUNT hint for the Inspect/Reset SCANs of the {#scan_patterns_for}
        # patterns. MATCH filters only what each call returns: the cursor still
        # visits every key in the database, so a walk costs keyspace/COUNT
        # round trips. Every model defaults to logical db 0, so the login
        # limiter's keys share a database with every secret, receipt, customer
        # and session, and a COUNT of 100 meant tens of thousands of round trips
        # per call. A larger hint is the same non-blocking cursor walk with far
        # fewer round trips; each call still does bounded work on the server.
        SCAN_COUNT = 1000

        module_function

        # @return [Array<String>] the known limiter kinds, in registry order.
        def kinds
          LIMITERS.keys
        end

        # @param kind [String]
        # @return [Hash, nil] the limiter metadata, or nil for an unknown kind.
        def fetch(kind)
          LIMITERS[kind.to_s]
        end

        # @return [Boolean] whether the kind is a known limiter.
        def known?(kind)
          LIMITERS.key?(kind.to_s)
        end

        # Derive the concrete Redis keys for a kind + subject. This is the one
        # place the templates are expanded — the CLI, Inspect, and Reset all call
        # through here so the keys can never drift.
        #
        # @param kind [String]
        # @param subject [String]
        # @return [Array<String>, nil] concrete keys, or nil for an unknown kind.
        def keys_for(kind, subject)
          meta = fetch(kind)
          return nil unless meta

          meta[:keys].map { |tmpl| format(tmpl, subject) }
        end

        # Derive the concrete SCAN MATCH patterns for a kind's variable-suffix
        # tiers (per-IP lockouts), or [] when the kind has none. The subject is
        # glob-escaped first so only the trailing template wildcard matches
        # freely. The Inspect/Reset ops SCAN these to reach keys the exact
        # {keys_for} set cannot name (RL-1).
        #
        # @param kind [String]
        # @param subject [String]
        # @return [Array<String>, nil] concrete patterns, or nil for an unknown kind.
        def scan_patterns_for(kind, subject)
          meta = fetch(kind)
          return nil unless meta

          escaped = subject.to_s.gsub(SCAN_GLOB_METACHARS) { |c| "\\#{c}" }
          Array(meta[:scan_keys]).map { |tmpl| format(tmpl, escaped) }
        end

        # Resolve the Redis/Valkey client holding a kind's keys (call-time).
        #
        # @param kind [String]
        # @return [Object, nil] the dbclient, or nil for an unknown kind.
        def dbclient_for(kind)
          meta = fetch(kind)
          return nil unless meta

          meta[:dbclient].call
        end
      end
    end
  end
end
