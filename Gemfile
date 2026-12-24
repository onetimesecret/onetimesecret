# Gemfile
#
# frozen_string_literal: true
# typed: false

#
# Recommended: Ruby 3.4.7+
#   status: normal maintenance
#   release date: 2025-04-14
#   normal maintenance until: TBD
#   end of life: 2028-03 (est)
#
ruby file: '.ruby-version'

source 'https://rubygems.org/'

# ====================================
# Core Application Framework
# ====================================

# 2.8+: depth mode records a forwarded-host trust signal (delano/otto#226),
# and otto.via_trusted_proxy is tri-state — written only when proxy trust is
# configured (present => authoritative, absent => legacy heuristics apply).
# 2.8.1+: opt-in ASN (req.asn) and anonymizer (req.anonymizer) enrichment,
# both off by default and database-only — no behavior change until a
# *_db_path is configured (delano/otto docs/enrichment.md).
# 2.9 floor: request-scoped CSP directive extras via
# env['otto.csp.extra_directives'] (delano/otto#243), consumed by
# Onetime::Middleware::TenantCspExtras (#4173).
# 2.10 floor: forwarded-authority hardening (delano/otto#252, #259).
# IPPrivacyMiddleware strips Forwarded / X-Forwarded-{Host,Proto,Scheme,SSL,Port}
# from untrusted peers, and Otto::Security::Config#trusted_proxy_header= pins
# Rack::Request.forwarded_priority process-wide — the app sets the header
# unconditionally in MiddlewareStack.ip_privacy_security_config so Rack never
# reads RFC 7239 Forwarded for host/port/proto. rack-parser stopped being an
# otto runtime dependency in 2.10; it is declared below.
# 2.11 floor: static not_found / server_error triples are copied per request
# (Otto::Static.copy_response, delano/otto#272), so session-cookie writes can
# no longer accumulate on the shared fallback headers. Replaces the former
# Onetime::Middleware::IsolateResponseHeaders (#4401); regression guard is
# spec/integration/all/router_fallback_response_headers_spec.rb. 2.11 also
# rejects fallback triples whose body does not respond to #each or #call.
# 2.12 floor: referrer_policy is a validated Otto setting applied to every
# Otto response (delano/otto#281); Onetime::Application::Base sets it from
# Onetime::Middleware::Registry::REFERRER_POLICY (#4542). JSON request bodies
# merge BELOW path captures, query and form parameters in Logic classes and
# are not parsed for GET/HEAD (delano/otto#285); a Logic class can take the
# router's captures as `route_params:`. `require 'otto/testing'`
# (Otto::Testing.reset!, .env_for) for specs; path matching survives
# malformed percent-escapes (delano/otto#288).
# 2.13 floor: filter-mode client IP resolution walks X-Forwarded-For from the
# right and skips trusted hops (delano/otto#292), so a client-supplied leftmost
# entry is skipped whenever the client's own appended address is untrusted
# (private clients still need the edge to overwrite the header); every proxy
# hop must be in the trusted set, and a
# non-address entry leaves the request with no client IP (otto.client_ip
# absent, otto.ip_match fail-closed) — AuthStrategies::Helpers#client_ip and
# AdminNetworkIsolation#resolve_client_ip honor that marker. RouteAuthWrapper
# no longer replaces a middleware-installed env['rack.session']
# (delano/otto#298); HEAD requests get the GET route's headers with an empty
# body (delano/otto#294); secrets held by Otto objects print as [REDACTED]
# (delano/otto#300).
gem 'otto', '~> 2.13'
gem 'rhales', '~> 0.7.1'
gem 'roda', '~> 3.0'
# Forked gems (rodauth, rodauth-oauth, omniauth-gitlab) are fetched from
# gitlab.com/onetimesecret/upstream-forks, so `bundle install` does not depend
# on GitHub. Each fork is developed where its upstream is hosted:
#   - rodauth and omniauth-gitlab: on GitHub (github.com/onetimesecret/<name>).
#     The GitLab projects are read-only pull mirrors; push to GitHub. A mirror
#     trails GitHub until GitLab's next scheduled pull, so before pinning a new
#     commit check that it is on the mirror (`git ls-remote` the GitLab URL) or
#     start a pull with
#     `glab api -X POST projects/onetimesecret%2Fupstream-forks%2F<name>/mirror/pull`.
#   - rodauth-oauth (upstream os85/rodauth-oauth is on GitLab): on GitLab.
# Every ref is a full commit SHA, so a mirror cannot serve different code
# under the same pin.
#
# Rodauth 2.51.0 includes the WebAuthn fix for GHSA-jv3v-q542-9c26.
# The fork retains the two changes from onetimesecret/rodauth#3: delete the
# verification key after account verification, and use the account being
# verified when adding recovery codes during passkey signup.
gem 'rodauth',
  git: 'https://gitlab.com/onetimesecret/upstream-forks/rodauth.git',
  ref: 'a08f72421045306fc424ad59bf2d63f3d2b7d455'
# Forked to add `oauth_mount_prefix`, which fixes the Rack::URLMap mount-prefix
# mismatch (discovery URLs, issuer, and per-endpoint CSRF exemptions losing the
# `/auth` mount point) at the gem level — see onetimesecret/onetimesecret#3465
# and apps/web/auth/docs/rodauth-prefix-mismatch.md. Pinned to an immutable SHA
# (not a mutable branch) so `bundle update` can't silently drift this
# security-critical gem. Bump the ref when the fork advances; drop the fork once
# the change is upstreamed to os85/rodauth-oauth.
#
# The fork is at 1.6.6.ots2: upstream 1.6.6 merged on top of the mount-prefix
# change (PR #16 on github.com/onetimesecret/rodauth-oauth, the fork's GitHub
# copy), plus the /authorize redirect_uri checks from upstream 1.7.2 to 1.7.4.
# Those checks find the route through `oauth_mount_prefix`, see
# doc/release_notes/1_6_6_ots2.md in the fork.
# Two upstream decisions the app has to account for, see
# doc/release_notes/1_6_6_ots1.md in the fork:
#   - `oauth_pkce_allow_plain_method` defaults to true upstream (the fork used
#     to default it to false); features/oauth.rb sets it to false explicitly.
#   - the plain OAuth `POST /register` no longer returns
#     `registration_client_uri`; only the OIDC variant does. Neither dynamic
#     client registration feature is enabled here.
#   - the json-jwt branch's post-decode claim validation (oauth_jwt_base.rb)
#     was rewritten from an AND-chain of failure conditions to PASS
#     conditions, so /userinfo now rejects an expired JWT before the DB-row
#     lookup (see apps/web/auth/config/features/oauth.rb, issue #3231).
# The version constraint stays `~> 1.6`: Gem::Version treats the `.ots2`
# suffix as a prerelease of 1.6.6, which `~> 1.6` admits but `~> 1.6.6` would
# not.
gem 'rodauth-oauth',
  '~> 1.6',
  git: 'https://gitlab.com/onetimesecret/upstream-forks/rodauth-oauth.git',
  ref: 'f842642638d40a45b5cabb61463ad13e1e6795e6'
gem 'rodauth-omniauth', '~> 0.4'
gem 'rodauth-tools', '~> 0.4.0'

# OAuth issuer backend for JWT access and ID tokens, independent of SSO.
gem 'json-jwt', '~> 1.17', require: false

# OmniAuth providers (SSO via OIDC)
# NOTE: omniauth_openid_connect transitively pulls in activesupport (via
# openid_connect → activemodel, rack-oauth2, json-jwt, swd, webfinger). No
# ActiveSupport APIs are used by application code. validate_url is also a
# passenger from this chain.
#
# Every strategy gem here is required LAZILY, per provider, by
# Auth::Config::Features::OmniAuth.configure_provider — a deployment that
# configures none of them never loads them. The cost of an entry is the
# bundle, not the boot.
#
# omniauth-apple declares no direct `omniauth` dependency (only
# omniauth-oauth2 and json-jwt, both unversioned). Keep an explicit floor
# for upstream fixes. OmniAuth 2.4.3 addresses GHSA-hrv3-7rwv-g99h.
gem 'omniauth', '>= 2.4.3', '< 3.0'
gem 'omniauth-apple', '~> 1.4'
gem 'omniauth-entra-id', '~> 3.1'
gem 'omniauth-github', '~> 2.0'
# omniauth-gitlab comes from the onetimesecret fork, pinned to a commit.
# Upstream 4.1.0 (2022, the latest release) declares omniauth-oauth2 ~> 1.8.0,
# which the omniauth-oauth2 floor below rejects. The fork relaxes it to ~> 1.8
# (onetimesecret/omniauth-gitlab#1). It also defaults the scope to read_user
# and adds the instance URL to the auth hash as extra.site (#2). Neither
# affects this app: the :gitlab definition passes read_user itself, and
# nothing reads extra.site. The fork's version is 4.1.0.1 (#3), so the lock
# does not read as the released gem.
gem 'omniauth-gitlab',
  git: 'https://gitlab.com/onetimesecret/upstream-forks/omniauth-gitlab.git',
  ref: 'f9c4d0b1f25027a7ab6906937a252e5cf9761945'
gem 'omniauth-google-oauth2', '~> 1.2'
gem 'omniauth_openid_connect', '~> 0.8'
# jwt is transitive (oauth2, omniauth-entra-id, omniauth-google-oauth2,
# safety_net_attestation) and every consumer allows < 4.0. The floor is
# declared here so a provider gem that still pins jwt ~> 2 (omniauth-auth0
# 3.2 did, and moved the lock from 3.2.0 to 2.10.3) fails resolution instead
# of silently downgrading a crypto library on the auth path.
# Version 3.3.1 fixes GHSA-gp6v-qjfx-hrxc.
gem 'jwt', '>= 3.3.1', '< 4.0'
# omniauth-oauth2 is transitive (every OAuth2 strategy above), floored the same
# way: 1.9.0 compares the callback `state` in constant time (#174), and that
# check is what the OAuth connect-intent binding relies on. The released
# omniauth-gitlab 4.1.0 caps it at ~> 1.8.0, hence the fork above.
gem 'omniauth-oauth2', '~> 1.9'
# oauth2 is transitive (omniauth-oauth2, omniauth-google-oauth2), floored for
# GHSA-h4fh-g8xf-8255: before 2.1.0 the Authorization header and client
# credentials followed redirects to another origin. Without the floor,
# `bundle update --conservative oauth2` resolves to 2.0.10, because 2.1.0
# needs newer anonymous_loader, auth-sanitizer, snaky_hash and version_gem.
gem 'oauth2', '~> 2.1'

# SAML 2.0 SSO (#4450). ruby-saml is pinned EXACTLY, not pessimistically: it is
# the XML-signature verifier the whole SAML trust decision rests on, and its
# history is a run of signature-wrapping / parser-differential auth bypasses:
#   1.17.0  CVE-2024-45409 (signature wrapping, unauthenticated login as anyone)
#   1.18.0  CVE-2025-25291 / -25292 (REXML vs Nokogiri parser differential),
#           CVE-2025-25293 (compressed-response DoS), plus CVE-2025-66567 /
#           CVE-2025-66568 fixed in the same line
#   1.18.1  CVE-2025-54572 (DoS via oversized response)
# None are open against 1.18.1. The 1.x line still verifies with TWO parsers
# (REXML for the document walk, Nokogiri for canonicalization) — the design the
# 2025 CVEs exploited — so nokogiri and rexml currency is part of this gem's
# security posture, not an independent concern. ruby-saml 2.x (single-parser
# rewrite) is unreleased and omniauth-saml has no 2.x support; `~> 2.2` on
# omniauth-saml cannot pull it in (it requires ruby-saml ~> 1.18).
#
# Every bump is a deliberate review, never a Renovate automerge. RE-VERIFY on
# bump — OmniAuth::Strategies::RequestBoundSAML
# (lib/onetime/sso_provider/request_bound_saml.rb) depends on these gem
# internals and documents each at its use site:
#   - omniauth-saml request_phase keeps the AuthnRequest local (we copy its body
#     to capture the uuid) and callback_phase builds the Response through the
#     private options_for_response_object (we merge :matches_request_id there)
#   - ruby-saml validate_in_response_to passes when :matches_request_id is nil
#   - Response#issuers raises on missing/multiple Issuer elements
#   - Settings.new(options) REPLACES the `security` defaults wholesale
#   - omniauth-saml `extra` carries the live Response object (SP key + raw XML)
#   - omniauth-saml writes session['saml_uid'] / session['saml_session_index']
#   - omniauth deep-merges instance options over class defaults, so `{}` cannot
#     clear omniauth-saml's RelayState-forwarding default
# Advisories: .github/workflows/static-analysis.yml runs bundler-audit on every
# PR; Renovate (.gitlab/renovate.json5) opens the bump merge request.
gem 'omniauth-saml', '~> 2.2'
gem 'ruby-saml', '= 1.18.1'

# Web server and middleware
gem 'puma', '>= 7.2.3', '< 8.0'
gem 'rack', '>= 3.2.8', '< 4.0'
gem 'rack-contrib', '~> 2.5.0'
# Mounted directly in MiddlewareStack (JSON/form body parsing); was transitive via otto < 2.10.
gem 'rack-parser', '~> 0.7'
gem 'rack-protection', '>= 4.2.2', '< 5.0'
gem 'rack-session', '~> 2.1.2'
gem 'rack-utf8_sanitizer', '~> 1.11'

# ====================================
# Data Processing & Utilities
# ====================================

# HTTP client
gem 'httparty'

# DNS resolution. The SSO issuer SSRF check and the egress guard resolve
# tenant-supplied hosts. Keep resolv on the patched 0.7 line even if the
# bundled default gem changes on a later Ruby update (CVE-2026-80212 and
# CVE-2026-80213).
gem 'resolv', '~> 0.7.2'

# JSON and data validation
gem 'json_schemer'

# String and data processing
gem 'dry-cli', '~> 1.2'
gem 'fastimage', '~> 2.4'
gem 'i18n', '~> 1.14'
gem 'mail'
gem 'public_suffix', '~> 7.0'
gem 'sanitize', '~> 7.0', '>= 7.0.4'
gem 'semantic_logger', '~> 4.17'
gem 'simpleidn', '~> 0.2'
gem 'tilt'

# Email validation
gem 'truemail', '~> 3.3'

# ====================================
# Database & DB Tools
# ====================================

# ORMs and database drivers
# NOTE: We install both db drivers for the OCI images so that users can choose
# which database to use at runtime via environment variable without rebuilding.
# familia 2.12 floor: read-side prep for the encryption rotation tracked in
# issue #3630. 2.12.0 adds encryption_personalization_history (delano/familia#333)
# so XChaCha20 decrypt walks current -> history -> the library default
# 'FamilialMatters', making personalization rotatable without stranding old
# envelopes; per-field `algorithm:` pinning (delano/familia#334, shipped 2.11.1)
# plus envelope-driven provider dispatch means readers accept both aes-256-gcm
# and xchacha20poly1305 ciphertext with zero configuration. This release changes
# nothing on the write side -- ConfigureFamilia still pins the 2.11-era values
# byte-for-byte; the write-side rotation flip lands in v0.27.0 and requires
# every process reading the datastore to be on >= this release first.
# (2.11.2 remains the behavior floor for blank VERIFIABLE_ID_HMAC_SECRET
# rejection, delano/familia#335, and for nil declared fields persisting as HDEL
# instead of the JSON string "null".)
# 2.13 floor: configure_related_field (delano/familia#428), which
# SecretActivity.configure! uses to apply the retention cap at boot; index
# rebuilds fail closed and hold a rebuild lock (delano/familia#421, #424);
# external identifier formats are validated (delano/familia#422).
gem 'familia', '~> 2.13'
gem 'pg', '~> 1.6'
gem 'sequel', '~> 5.0'
gem 'sqlite3', '~> 2.0'

# Redis/Valkey
gem 'redis', '~> 5.4.0'
gem 'uri-valkey', '~> 1.4.0'

# ====================================
# Security & Encryption
# ====================================

gem 'argon2', '~> 2.3'
gem 'bcrypt', '~> 3.1'
gem 'passforge', '~> 1.1'
# libsodium bindings. With rbnacl present, Familia's encrypted fields write
# XChaCha20-Poly1305 for new data (provider priority) while existing
# AES-256-GCM envelopes remain readable (algorithm recorded per envelope).
# Requires the libsodium shared library at runtime (see Dockerfile).
# MUST stay top-level: the production image sets
# BUNDLE_WITHOUT="development:test:optional", which would silently exclude
# it from any of those groups and quietly fall back to AES-256-GCM.
gem 'rbnacl', '~> 7.1', '>= 7.1.1'
gem 'rotp', '~> 6.2'
gem 'rqrcode', '~> 3.1'
# 3.4.5 fixes GHSA-97v8-p42x-qfhv (substring origin match) and
# GHSA-g35w-vq7x-8qcv (unsafe CBOR decoding). Held on 3.4.x: 3.5.0 removes
# TokenBinding verification and rejects authenticator data with BS set but
# BE unset, so moving to 3.5 is its own change.
gem 'webauthn', '~> 3.4.5'

# ====================================
# Ruby Standard Library Compatibility
# ====================================

gem 'base64'
gem 'irb'
gem 'logger'
gem 'psych', '~> 5.5', '>= 5.5.4'
# >= 8.2.0: GHSA-r7hm-9qmr-qfh4. It keeps solargraph at 0.60.1: 0.60.2 to
# 0.62.1 require rdoc 7, and later ones prism 2, which ruby-lsp and tryouts
# do not allow yet.
gem 'rdoc', '>= 8.2.0'
gem 'reline'
gem 'stringio', '~> 3.1.6'
# Needed by the OPTIONAL audit syslog appender (#4334,
# etc/defaults/logging.defaults.yaml `audit.syslog`). Declared here for the same
# reason as its neighbours: `syslog` became a BUNDLED gem in Ruby 3.4, so
# Bundler blocks `require 'syslog'` unless the Gemfile names it — the appender
# would raise LoadError the moment an operator enabled it. No third-party code:
# this ships with Ruby.
gem 'syslog'

# ====================================
# Background Job Processing
# ====================================

gem 'bunny', '~> 2.22'           # RabbitMQ AMQP client
gem 'connection_pool', '~> 2.5'  # Thread-safe connection pooling
gem 'kicks', '~> 3.0'            # RabbitMQ worker framework (Sneakers successor)
gem 'rufus-scheduler', '~> 3.9'  # Cron-style job scheduling

# ====================================
# Third-Party Service Integrations
# ====================================

gem 'aws-sdk-sesv2', '~> 1.74', require: false
gem 'lettermint', '~> 0.2.1', require: false
gem 'mailkube', '~> 1.4', require: false
gem 'sendgrid-ruby', require: false
gem 'sentry-ruby', require: false
gem 'stackprof', require: false
# Pin to 18.x: stripe 19 pins API version 2026-06-24.dahlia (sent on every
# request), which moves Subscription#current_period_start/end onto items and
# converts decimal_string fields to BigDecimal. Migrating is a separate effort.
gem 'stripe', '~> 18.4', require: false

# ====================================
# Development & Testing Dependencies
# ====================================

group :development, :test do
  gem 'benchmark'
  gem 'database_cleaner-sequel', '~> 2.0'
  gem 'faker', '~> 3.2'
end

group :development do
  # Debugging tools
  gem 'debug', require: false
  gem 'htmlbeautifier', require: false
  gem 'rack-proxy', '~> 1.0', '>= 1.0.3'
  gem 'rackup'
  gem 'rerun', '~> 0.14'

  # Code quality and language server
  gem 'kanayago', '~> 0.7', require: false
  gem 'rubocop', '~> 1.91.0', require: false
  gem 'rubocop-performance', require: false
  gem 'rubocop-rspec', require: false
  gem 'rubocop-sequel', require: false
  gem 'rubocop-thread_safety', require: false
  gem 'ruby-lsp', '~> 0.26.9', require: false
  gem 'solargraph', require: false # serena project index
  gem 'syntax_tree', require: false
end

group :test do
  # NOTE: FakeRedis removed due to redis 5.x incompatibility
  # See spec_helper.rb for details about mock_redis as future alternative
  gem 'bunny-mock', '~> 1.7', require: false  # Mock RabbitMQ for testing
  gem 'climate_control'
  # In-lane worker parallelism (#4551): lib/tasks/spec.rake runs the target
  # lanes' integration and api specs through parallel_rspec when
  # LANES_WORKERS > 1 (tests/lanes/README.md, isolation).
  gem 'parallel_tests', '~> 5.0', require: false
  gem 'rack-test', require: false
  gem 'rspec', '4.0.0.beta1'
  gem 'simplecov', require: false
  gem 'simplecov-cobertura', '~> 3.2', require: false # Cobertura XML output for GitHub Code Quality
  gem 'timecop', '~> 0.9'
  gem 'tryouts', '~> 4.0.0.pre1', require: false
  gem 'vcr', '~> 6.0'
  gem 'webmock', '~> 3.0'

  # RSpec components, pinned to match the rspec 4.0.0.beta1 release on rubygems.
  %w[rspec-core rspec-expectations rspec-mocks rspec-support].each do |lib|
    gem lib, '4.0.0.beta1'
  end
end
