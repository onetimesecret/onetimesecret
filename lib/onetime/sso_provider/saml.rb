# lib/onetime/sso_provider/saml.rb
#
# frozen_string_literal: true

# SAML 2.0 provider definition (#4450). Field reference and the
# issuer-scoping background live in the registry header
# (lib/onetime/sso_provider/registry.rb). The strategy itself — and every
# SAML-specific gate (InResponseTo binding, issuer equality, transient-NameID
# refusal, assertion replay cache, the scrubbed `extra`) — is
# OmniAuth::Strategies::RequestBoundSAML in ./request_bound_saml.rb. This file
# is configuration only, and stays loadable without omniauth-saml/ruby-saml
# (the registry is read by AuthConfig in processes that never load them).
#
# ISSUER-CAPABLE, BUT NOT THROUGH AN `issuer:` OPTION — and that is the one
# pattern from apple.rb this file must NEVER copy. In ruby-saml,
# `issuer` is a deprecated alias for OUR OWN SP EntityID (settings.rb:121-122,
# `sp_entity_id = @sp_entity_id || @issuer`). resolve_issuer precedence #1
# reads strategy option :issuer, so declaring one here would key every SAML
# identity on this deployment's EntityID instead of the IdP's — every IdP
# collapses into one issuer namespace, which is the #3838 item-5 takeover
# with extra steps. The SAML issuer reaches resolve_issuer through its own
# branch instead: the strategy's `extra['idp_entity_id']`, which the subclass
# has proven byte-equal to the single Issuer of the validated response (see
# features/omniauth.rb). registry_spec asserts the key's absence.
#
# ONE HARDENED OPTIONS HASH, ONE BUILDER. .strategy_options_for is the single
# source for both surfaces: the platform definition below calls it with the
# env trio, and the tenant arm (CustomDomain::SsoConfig#to_omniauth_options)
# calls it with the record's trio. Do not restate the hash anywhere else.
#
#   - omniauth-saml builds `OneLogin::RubySaml::Settings.new(options)` WITHOUT
#     keep_security_attributes, so a partial `security:` hash REPLACES
#     ruby-saml's defaults and every unset key becomes nil
#     (settings.rb:277-304). SECURITY is therefore always the FULL hash.
#   - ruby-saml's own defaults are weak: want_assertions_signed false, SHA1
#     digest/signature, no cert-expiry check, no strict audience validation.
#   - `allowed_clock_drift` and `check_duplicated_attributes` are Response
#     options (response.rb AVAILABLE_OPTIONS), not Settings accessors. They
#     only work as TOP-LEVEL strategy options, which omniauth-saml forwards
#     (saml.rb:273-282); nested under `security` they are silently inert.
#   - `idp_cert_fingerprint` is never set and never accepted: fingerprint-only
#     config trusts whatever certificate the RESPONSE embeds (SHA1 by
#     default). Trust is a pinned PEM certificate or nothing. That
#     certificate is ONE PEM CERTIFICATE block and nothing else (no key, no
#     bundle, no surrounding text): the stored value is served back as
#     public data by the SSO config API, so .cert_problem refuses anything
#     that is not exactly the block.
#   - `idp_sso_service_url_runtime_params` is not in this hash on purpose.
#     OmniAuth deep-merges instance options over class defaults, so `{}` here
#     could not clear the gem's RelayState-forwarding default; the subclass
#     clears it as a class-level default instead.
#   - `slo_enabled: false`. The gem's IdP-initiated logout default is
#     session.clear, which bypasses this app's active-session rows; SLO needs
#     its own design against the revoke/destroy vocabulary before it is on.
#
# The digest/signature/NameID-format values are W3C/OASIS URIs written as
# literals so this file needs no gem; registry_spec pins them to the
# XMLSecurity::Document constants. RE-VERIFY on any ruby-saml bump.
#
# MISSING OR INVALID CONFIG SKIPS THE PROVIDER; IT DOES NOT FAIL BOOT. #4450's
# issue text asks for a boot failure. configure_provider is deliberately built
# never to kill boot (features/omniauth.rb: an exception inside Rodauth
# configuration takes password, MFA and magic-link sign-in down with it), so
# SAML is skipped instead: strategy_options raises with a message naming the
# variable, configure_provider rescues it, logs one error line and registers
# no platform route, and :vars_valid keeps the login button from being
# advertised.
#
# A SAVED RECORD IS CHECKED FOR STRUCTURE ONLY (stored: true). .entity_id_problem
# and .cert_problem take one keyword, stored:, and exactly one caller passes
# it: the tenant record's own validity check
# (CustomDomain::SsoConfig#saml_validation_errors). The API re-validates the
# whole record on every PATCH, including the one that disables SSO, so a rule
# a saved value can come to fail without anyone writing to it (a
# certificate's validity window), or a rule added after records were saved
# (a non-RSA key, an EntityID template placeholder), would leave that record
# impossible to edit or disable. Each check skips those rules under stored:
# and applies them everywhere a value is ACCEPTED or USED: the API write
# path, test_connection, the metadata preview (IdpMetadata.parse) and
# .strategy_options_for, none of which pass it. A new rule of either kind
# goes under stored: inside the check; the caller does not change. The one
# exception is MAX_CERT_BYTES, which bounds memory and therefore applies to a
# saved record as well: such a record can be disabled, and any other edit has to
# replace the certificate.
#
# OPERATOR PREREQUISITE — a Secure session cookie with SameSite=None or Lax.
# SamlCallbackTransport stages the cross-site POST without a session cookie,
# then redirects to a GET that recovers the initiating session. Strict is not
# supported. .session_cookie_problem is that rule as code. On the PLATFORM surface
# it is the first check in .platform_options, so an incompatible cookie is
# handled like a missing variable (above): configure_provider logs the
# problem (error level, boot does not abort), registers no platform route,
# and :vars_valid keeps the button off the login page, rather than
# advertising a provider that can never complete a sign-in. The tenant
# PLACEHOLDER registration (ORGS_SSO_ENABLED with no platform vars) logs the
# same problem, because the placeholder still registers, and the tenant API
# refuses to save a saml config under one (SamlFields). The other half —
# Rack::Protection::HttpOrigin admitting the IdP's Origin on the callback
# path — is handled in code from :idp_origin_from below
# (Onetime::Middleware::HttpOriginOptions).
#
# PLATFORM SAML USES CANONICAL IDENTIFIERS ONLY. The platform IdP's ACS is
# pinned to the configured platform host, never rebound to a tenant domain.
# Native tenant SAML derives its own SP identifiers from the tenant request host.
#
# THE CSP / HttpOrigin ORIGIN COMES FROM THE SSO SERVICE URL, NOT THE ENTITYID.
# An EntityID is an opaque name — often a URN, often on a different host than
# the login endpoint. The browser is redirected to, and posts back from, the
# SSO service URL's origin.
#
# IdP-INITIATED SSO IS UNSUPPORTED, by design (request_bound_saml.rb).
#
# SAML_ENABLED IS THE INSTALL-WIDE SWITCH, DEFAULT OFF (#4604). It turns the
# provider ON, on both surfaces at once; it is not a visibility toggle. Unless
# it is true: configure_provider registers no saml route (platform or tenant
# placeholder, so omniauth-saml/ruby-saml are never loaded), the tenant
# availability ladder refuses every saved saml record (:saml_disabled, so the
# sign-in button disappears and nothing gets through), the domain SSO API
# refuses to save or edit provider_type saml, the callback path answers 404
# (SamlCallbackTransport::Boundary refuses it before reading the body, and
# HttpOriginOptions.saml_callback_route_active? is false, which also stops
# staging), and :enabled keeps the platform button off
# the login page. Incident response is the reason: ruby-saml's advisory
# history is a run of authentication bypasses, and between an advisory and a
# reviewed bump this is the one switch that stops the app parsing SAML
# responses without taking OIDC and Entra tenants down (ORGS_SSO_ENABLED) or
# editing every tenant's record. Parsed by strict_bool! (ADR-037): a typo
# fails boot (Onetime::Initializers::ValidateAuthConfig) rather than silently
# resolving to off.
#
# ACCOUNT VERIFICATION RESTS ON IdP TRUST. SAML has no email_verified claim;
# a JIT account is stamped verified because the operator configured this IdP.
# An attribute the IdP happens to NAME `email_verified` with the value false
# is still honoured as a hold (hooks/omniauth.rb email_verification_hold).

require 'openssl'
require 'time'
require 'uri'
require_relative '../security/pem_prompt_guard'

module Onetime
  module SsoProvider
    module Saml
      PERSISTENT_NAME_ID_FORMAT = 'urn:oasis:names:tc:SAML:2.0:nameid-format:persistent'

      # == XMLSecurity::Document::SHA256 / ::RSA_SHA256 (pinned by registry_spec).
      DIGEST_SHA256        = 'http://www.w3.org/2001/04/xmlenc#sha256'
      SIGNATURE_RSA_SHA256 = 'http://www.w3.org/2001/04/xmldsig-more#rsa-sha256'

      # Seconds. Also sizes the replay-cache TTL (request_bound_saml.rb reads
      # the same top-level option).
      ALLOWED_CLOCK_DRIFT = 60

      # Separator inside a TENANT SAML issuer key (see .tenant_issuer). A
      # CustomDomain identifier is a base-36 Familia id, so it can never
      # contain this character and the key splits unambiguously.
      TENANT_ISSUER_SEPARATOR = '|'

      # Separator between the domain id and its ownership generation inside
      # that key. Not a base-36 character either.
      TENANT_GENERATION_SEPARATOR = '~'

      # The FULL ruby-saml security hash — see the header for why it can never
      # be partial. We sign nothing (no SP key is configured), so every
      # *_signed / embed_sign key is false; what we REQUIRE of the IdP is
      # want_assertions_signed and an unexpired certificate.
      #
      # digest_method / signature_method are SP-SIDE signing parameters only
      # (ruby-saml xml_security.rb:147 `sign_document`), which with no SP key
      # never runs; they are set to SHA-256 so nothing SHA1 is ever advertised
      # in SP metadata. They do NOT constrain the IdP: the verifier reads the
      # SignatureMethod and DigestMethod the RESPONSE declares
      # (xml_security.rb:341, :415) and maps any URI it does not recognise to
      # SHA1, so a SHA1-signed response verifies under this hash. The
      # minimum-algorithm gate is therefore a RequestBoundSAML check
      # (signature_algorithm_refusal: an allowlist of SHA-256/384/512 RSA
      # methods and SHA-256/384/512 digests, refusal
      # :saml_weak_signature_algorithm), not a value here. RE-VERIFY on a
      # ruby-saml bump. (#4450)
      SECURITY = {
        authn_requests_signed: false,
        logout_requests_signed: false,
        logout_responses_signed: false,
        want_assertions_signed: true,
        want_assertions_encrypted: false,
        want_name_id: true,
        metadata_signed: false,
        embed_sign: false,
        digest_method: DIGEST_SHA256,
        signature_method: SIGNATURE_RSA_SHA256,
        check_idp_cert_expiration: true,
        check_sp_cert_expiration: false,
        strict_audience_validation: true,
        lowercase_url_encoding: false,
      }.freeze

      # The issuer half of a TENANT SAML identity key: the validated EntityID
      # scoped to the custom domain whose record vouched for it.
      #
      # WHY THE DOMAIN IS PART OF THE KEY. For OIDC / Entra tenants the issuer
      # string is bound to an origin the server verified — discovery and the
      # JWKS fetch tie `iss` to a TLS host — so two tenants naming the same
      # issuer are, provably, the same IdP and may share identity rows. A SAML
      # EntityID is an opaque, UNAUTHENTICATED name: a tenant admin asserts it
      # alongside their OWN signing certificate, and nothing outside that
      # record vouches for the pair. Keyed on the bare EntityID, tenant B could
      # configure tenant A's EntityID (or the platform's SAML_IDP_ENTITY_ID)
      # with B's certificate, have B's IdP sign a response naming it and any
      # NameID it likes, pass every strategy gate (signature verifies against
      # B's pinned certificate, Issuer equals B's configured value) and resolve
      # A's victim row — a cross-tenant account takeover that then joins the
      # victim into B's organization. Scoping the key to the domain makes the
      # trust anchor and the identity namespace the same thing: the record
      # that pinned the certificate is the record whose identities it can
      # match. The platform surface keeps the bare EntityID (its trust anchor
      # is the env, one per deployment), so a tenant's rows can never match a
      # platform row in either direction.
      #
      # WHY THE OWNERSHIP GENERATION IS PART OF IT. A transferred domain keeps
      # its identifier, and the organization that receives it configures its
      # own EntityID and certificate. On the domain id alone it could name the
      # former organization's EntityID and resolve that organization's rows.
      # CustomDomain#ownership_generation counts the changes of organization
      # and scopes the key to one of them. A domain that never changed hands
      # has generation 0, which is left out, so its existing rows match.
      #
      # Written by resolve_issuer (features/omniauth.rb) at callback time —
      # the only writer. The EntityID is NOT stripped or normalized here for
      # the same reason strategy_options_for does not.
      #
      # @param domain_id [String] the CustomDomain identifier (`domainid`)
      # @param idp_entity_id [String] the validated IdP EntityID
      # @param generation [Integer, nil] CustomDomain#ownership_generation
      # @return [String] "<domain_id>|<idp_entity_id>", or
      #   "<domain_id>~<generation>|<idp_entity_id>" from generation 1 on
      # @raise [ArgumentError] when either half is blank
      def self.tenant_issuer(domain_id, idp_entity_id, generation: 0)
        raise ArgumentError, 'tenant SAML issuer needs a domain id' if domain_id.to_s.strip.empty?
        raise ArgumentError, 'tenant SAML issuer needs an IdP EntityID' if idp_entity_id.to_s.strip.empty?

        scope = domain_id.to_s
        scope = "#{scope}#{TENANT_GENERATION_SEPARATOR}#{generation.to_i}" if generation.to_i.positive?
        "#{scope}#{TENANT_ISSUER_SEPARATOR}#{idp_entity_id}"
      end

      # Everything about the strategy that is NOT per-IdP. A fresh, unfrozen
      # Hash per call: OmniAuth merges it into a Mash, and callers add keys.
      #
      # @return [Hash]
      def self.hardened_options
        {
          name_identifier_format: PERSISTENT_NAME_ID_FORMAT,
          allowed_clock_drift: ALLOWED_CLOCK_DRIFT,
          check_duplicated_attributes: true,
          slo_enabled: false,
          # NOT a fingerprint (idp_cert_fingerprint is never set): the digest
          # ruby-saml uses to match a certificate EMBEDDED in the response
          # against the pinned idp_cert before verifying with the embedded
          # one (xml_security.rb validate_document; settings.rb:280 defaults
          # it to SHA1). A chosen-prefix SHA-1 collision on the DER would let
          # an attacker's certificate pass as the pinned one; SHA-256 closes
          # that. Absent an embedded certificate the pinned one is used
          # directly and this is inert. RE-VERIFY on a ruby-saml bump.
          idp_cert_fingerprint_algorithm: DIGEST_SHA256,
          security: SECURITY.dup,
        }
      end

      # The single builder both surfaces use: hardened options + a VALIDATED
      # IdP trio. Raises rather than returning a half-trusted hash — a SAML
      # strategy with a blank EntityID or an unparseable certificate has no
      # trust anchor, and ruby-saml answers that by skipping the check.
      #
      # Deliberately has no sp_entity_id / assertion_consumer_service_url
      # parameter: those are per-surface (platform: see .platform_options;
      # tenant: derived per request from strategy.full_host).
      #
      # @param idp_sso_service_url [String] https URL of the IdP SSO endpoint
      # @param idp_entity_id [String] the IdP's EntityID — the identity issuer
      # @param idp_cert [String] one PEM X.509 signing certificate and nothing
      #   else (the stored value is public data — see .cert_problem)
      # @param uid_attribute [String, nil] attribute to use as uid instead of NameID
      # @return [Hash] strategy options (minus name:)
      # @raise [ArgumentError] naming the first invalid field
      NAME_ID_FORMATS = [
        PERSISTENT_NAME_ID_FORMAT,
        'urn:oasis:names:tc:SAML:1.1:nameid-format:emailAddress',
        'urn:oasis:names:tc:SAML:1.1:nameid-format:unspecified',
        'urn:oasis:names:tc:SAML:2.0:nameid-format:transient',
        'omit',
      ].freeze

      TRANSIENT_NAME_ID_FORMAT = 'urn:oasis:names:tc:SAML:2.0:nameid-format:transient'

      # The one NameID policy check for both surfaces. A transient NameID is
      # a fresh value per login, so an identity keyed on it is a new account
      # every time; the strategy refuses such a response at login
      # (:saml_transient_name_id) unless a uid attribute supplies the key.
      # Refusing the POLICY here, at configuration time, is what keeps a
      # config from being saved that can never complete a sign-in: the
      # platform may pair the transient format with SAML_UID_ATTRIBUTE, a
      # tenant record has no uid attribute setting and so cannot request it
      # at all (sso_config.rb build_saml_options).
      #
      # @param value [String, nil] the requested NameID policy
      # @param uid_attribute [String, nil] the surface's uid attribute, if any
      # @return [String, nil] the problem, or nil when the policy is usable
      def self.name_id_format_problem(value, uid_attribute: nil)
        return 'NameID policy must be a supported NameID format URI or omit' unless NAME_ID_FORMATS.include?(value)
        return nil unless value == TRANSIENT_NAME_ID_FORMAT
        return nil unless uid_attribute.to_s.strip.empty?

        'A transient NameID format needs a stable uid attribute ' \
          '(SAML_UID_ATTRIBUTE on the platform; tenant configurations have none)'
      end

      def self.callback_origins_problem(value)
        return 'Callback origins must be an array of at most 16 HTTPS origins' unless value.is_a?(Array) && value.size <= 16

        return nil if value.all? { |origin| origin.is_a?(String) && sso_url_problem(origin).nil? && csp_origin_for(origin) == origin }

        'Callback origins must be exact HTTPS origins without paths, wildcards, credentials, or null'
      end

      def self.strategy_options_for(idp_sso_service_url:, idp_entity_id:, idp_cert:, uid_attribute: nil, name_id_format: PERSISTENT_NAME_ID_FORMAT)
        problem = sso_url_problem(idp_sso_service_url) ||
                  entity_id_problem(idp_entity_id) ||
                  cert_problem(idp_cert) ||
                  name_id_format_problem(name_id_format, uid_attribute: uid_attribute)
        raise ArgumentError, problem if problem

        options                          = hardened_options
        options[:name_identifier_format] = name_id_format == 'omit' ? nil : name_id_format
        options[:idp_sso_service_url]    = idp_sso_service_url.to_s.strip
        # NOT stripped, NOT normalized: the subclass requires byte equality
        # with the response Issuer, and this exact string is the issuer half
        # of the (provider, issuer, uid) identity key. entity_id_problem has
        # already refused a value with surrounding whitespace.
        options[:idp_entity_id]          = idp_entity_id.to_s
        options[:idp_cert]               = normalize_pem(idp_cert)

        attribute               = uid_attribute.to_s.strip
        options[:uid_attribute] = attribute unless attribute.empty?
        options
      end

      # https only. Unlike OIDC_ISSUER there is no http
      # allowance: the signed assertion travels through the user's browser
      # from this origin, and an http origin lets a network attacker replace
      # the login page that collects the IdP credentials.
      #
      # No trailing dot on the host. The URL is admitted into the CSP
      # form-action and HttpOrigin allowances as an ORIGIN derived through
      # AuthConfig.origin_from_url, and otto's normalize_origin strips one
      # trailing dot from the host (otto 2.9.0 request_extras.rb; its own
      # comment notes browsers do NOT equate "idp.example.com." with
      # "idp.example.com"). The browser is redirected to the dotted host and
      # the IdP's HTTP-POST callback then carries Origin
      # "https://idp.example.com." — which HttpOriginOptions compares as a
      # raw string against the stripped admitted origin, so every callback
      # is refused (403) and the CSP directive lists a host the browser never
      # POSTs from. Accepting such a URL produces a record that can never
      # complete a login; refuse it where the URL is accepted instead.
      #
      # No fragment. ruby-saml's Authrequest#create appends "SAMLRequest=..."
      # to idp_sso_service_url by string concatenation, joined with "&" when
      # the URL already carries a query and "?" otherwise (authrequest.rb,
      # params_prefix), so a query string is FINE — Google Workspace's IdP
      # URL is "https://accounts.google.com/o/saml2/idp?idpid=..." and must
      # be accepted. A "#frag" already on the URL is not: it swallows the
      # whole appended query, and the browser is sent to the IdP with no
      # SAMLRequest at all.
      #
      # The host must yield a CSP-safe ORIGIN. URI.parse keeps a trailing ';'
      # (or quote, comma, bracket) on the host, so "https://idp.example.com;/sso"
      # parses — but AuthConfig.origin_from_url, the one funnel the CSP
      # form-action and HttpOrigin allowances derive the IdP origin through,
      # returns nil for such a host and active_provider_origins /
      # tenant_idp_origin drop it silently. The provider would be advertised
      # (platform) or saved (tenant) while no callback could ever be admitted.
      # Checking THROUGH origin_from_url here is what makes this one rule
      # cover the platform env, the model invariant and the API path alike.
      #
      SSO_URL_ORIGIN_PROBLEM = 'IdP SSO service URL must have a plain hostname ' \
                               '(no spaces, quotes or punctuation in the host)'

      # @return [String, nil] problem description, or nil when usable
      def self.sso_url_problem(url)
        str = url.to_s.strip
        return 'IdP SSO service URL is blank' if str.empty?

        uri = URI.parse(str)
        return 'IdP SSO service URL must be an https:// URL' unless uri.is_a?(URI::HTTPS)
        return 'IdP SSO service URL has no host' if uri.host.to_s.strip.empty?
        return 'IdP SSO service URL must not carry credentials' if uri.userinfo
        return 'IdP SSO service URL host must not end with a dot' if uri.host.end_with?('.')
        return 'IdP SSO service URL must not contain a fragment' if uri.fragment
        return SSO_URL_ORIGIN_PROBLEM if csp_origin_for(str).nil?

        nil
      rescue URI::Error
        'IdP SSO service URL is not a valid URL'
      end

      # The origin the CSP / HttpOrigin allowances would derive from the URL,
      # or nil when they would derive none. Resolved lazily: auth_config.rb
      # requires the registry (and so this file), so a top-level require here
      # would be circular.
      #
      # @return [String, nil]
      def self.csp_origin_for(url)
        require_relative '../auth_config' unless defined?(Onetime::AuthConfig)
        Onetime::AuthConfig.origin_from_url(url)
      rescue StandardError
        nil
      end
      private_class_method :csp_origin_for

      # A brace-delimited template token: {tenantid}, {{tenant}}, ${id}.
      # Entra's tenant-neutral metadata publishes its EntityID as
      # "https://sts.windows.net/{tenantid}/" while every response Issuer
      # carries the tenant's GUID in that place, so a stored template is
      # compared byte-for-byte with an Issuer it can never equal and every
      # sign-in is refused. An EntityID is a URI (SAML 2.0 Core 8.3.6), and
      # a URI has no unescaped braces, so no conforming value is refused.
      ENTITY_ID_PLACEHOLDER = /\{[^{}]*\}/

      ENTITY_ID_PLACEHOLDER_PROBLEM = 'IdP EntityID contains a template placeholder such as {tenantid}; ' \
                                      'enter the EntityID the IdP issues for your tenant'

      # @param stored [Boolean] the value is on a saved record: skip
      #   ENTITY_ID_PLACEHOLDER, a rule newer than some saved records (A SAVED
      #   RECORD IS CHECKED FOR STRUCTURE ONLY, in the file header)
      # @return [String, nil] problem description, or nil when usable
      def self.entity_id_problem(entity_id, stored: false)
        str = entity_id.to_s
        return 'IdP EntityID is blank' if str.strip.empty?
        return 'IdP EntityID has leading or trailing whitespace' unless str == str.strip
        return 'IdP EntityID contains control characters' if str.match?(/[\x00-\x1f\x7f]/)
        return ENTITY_ID_PLACEHOLDER_PROBLEM if !stored && str.match?(ENTITY_ID_PLACEHOLDER)

        nil
      end

      # Exactly one PEM CERTIFICATE block, with NOTHING around it, that
      # OpenSSL parses and whose validity window contains NOW. PEM is required
      # (not bare base64, not DER): ruby-saml's format_cert would accept the
      # former and quietly parse only the FIRST of several blocks, and "which
      # certificate is trusted" must not depend on that. Nothing besides the
      # one block is accepted because the value is stored whole and returned
      # as PUBLIC data by the SSO config API (serializers.rb does not mask
      # idp_cert): a pasted bundle that carries the IdP's private key after
      # the certificate would parse, be saved, and be disclosed to every org
      # admin (parse_single_cert). Both ends of the window are checked
      # because ruby-saml checks both: settings.rb:221 filters the IdP
      # certificate through Utils.is_cert_active (not_before <= now AND
      # not_after >= now), so a certificate that has expired OR is not yet
      # valid is silently dropped from the trust set and every login is
      # refused. Better a skipped provider and a named variable than a button
      # that always fails. RE-VERIFY on a ruby-saml bump.
      #
      # stored: skips everything after the structure: the public-key type
      # and the WHOLE validity window (expired AND not yet valid). A
      # certificate expires without anyone writing to the record, and a
      # non-RSA or not-yet-valid certificate could only be saved before those
      # checks existed (A SAVED RECORD IS CHECKED FOR STRUCTURE ONLY, in the
      # file header).
      #
      # @param pem [String, nil]
      # @param stored [Boolean] the value is on a saved record: structure only
      # @return [String, nil] problem description, or nil when usable
      def self.cert_problem(pem, stored: false)
        cert = cached_certificate(pem)
        return cert if cert.is_a?(String)
        return nil if stored

        unless cert.public_key.is_a?(OpenSSL::PKey::RSA)
          return 'IdP certificate must contain an RSA public key; other public-key types are not supported'
        end

        now = Time.now
        return "IdP certificate expired on #{cert.not_after.utc.strftime('%Y-%m-%d')}" if cert.not_after < now
        return "IdP certificate is not valid until #{cert.not_before.utc.iso8601}" if cert.not_before > now

        nil
      end

      # The parsed certificate, or nil when it is not exactly one parseable
      # PEM block. For callers that REPORT on a certificate (test_connection's
      # expiry date) — never a substitute for .cert_problem.
      #
      # @return [OpenSSL::X509::Certificate, nil]
      def self.parse_cert(pem)
        cert = cached_certificate(pem)
        cert.is_a?(String) ? nil : cert.dup
      end

      CERTIFICATE_CACHE_LOCK = Mutex.new
      CERTIFICATE_CACHE      = {}

      # Longest accepted PEM value, in bytes. An RSA certificate is 1 to 3 KB,
      # and one with a hundred names stays under 10 KB. A longer value is
      # refused before it is parsed or cached, for a saved record too, so 32
      # entries bound the memory that the cache keeps.
      MAX_CERT_BYTES = 16 * 1024

      # Cache only parsing, never availability. Every caller still checks both
      # ends of the validity window and every other configuration input live.
      def self.cached_certificate(pem)
        return "IdP certificate is longer than #{MAX_CERT_BYTES} bytes" if pem.to_s.bytesize > MAX_CERT_BYTES

        key = normalize_pem(pem).to_s.dup.freeze
        CERTIFICATE_CACHE_LOCK.synchronize do
          return CERTIFICATE_CACHE[key] if CERTIFICATE_CACHE.key?(key)

          CERTIFICATE_CACHE.shift if CERTIFICATE_CACHE.size >= 32
          CERTIFICATE_CACHE[key] = parse_single_cert(key)
        end
      end
      private_class_method :cached_certificate

      PEM_CERT_BEGIN = '-----BEGIN CERTIFICATE-----'
      PEM_CERT_BLOCK = /-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----/m

      # The value must consist of ONE CERTIFICATE block and NOTHING ELSE
      # (surrounding whitespace tolerated). Counting BEGIN markers is not
      # enough: OpenSSL::X509::Certificate.new picks the first CERTIFICATE
      # block out of whatever surrounds it, so "cert + private key", "private
      # key + cert" and "junk + cert + junk" all parse. The value is stored
      # WHOLE as the record's idp_cert and served back in plaintext by the
      # SSO config API to every org admin (it is a public certificate, so the
      # serializer does not mask it) — a pasted bundle with the IdP's private
      # key after the certificate would be disclosed there. Only the exact
      # block is handed to OpenSSL, and only when it IS the whole value.
      #
      # @return [OpenSSL::X509::Certificate, String] the certificate, or the
      #   structural problem as a String
      def self.parse_single_cert(pem)
        text = normalize_pem(pem).to_s
        return 'IdP certificate is blank' if text.strip.empty?
        return 'IdP certificate must be a PEM X.509 certificate (-----BEGIN CERTIFICATE-----)' unless text.include?(PEM_CERT_BEGIN)

        # A BEGIN with no END (a truncated paste) is a parse failure, not a
        # count problem: OpenSSL refuses it too ("bad end line").
        blocks = text.scan(PEM_CERT_BLOCK)
        return 'IdP certificate does not parse as X.509' if blocks.empty?

        # One block, no second BEGIN inside it (a truncated block followed by
        # a complete one still parses in OpenSSL), and nothing around it.
        unless blocks.one? && text.scan(PEM_CERT_BEGIN).one? && text.strip == blocks.first.strip
          return 'IdP certificate must contain exactly one PEM certificate'
        end

        OpenSSL::X509::Certificate.new(blocks.first)
      rescue OpenSSL::X509::CertificateError
        'IdP certificate does not parse as X.509'
      end
      private_class_method :parse_single_cert

      # Same convention as APPLE_PRIVATE_KEY (apple.rb): deployments carry
      # multi-line values as one line with literal \n. A value that already
      # contains newlines passes through untouched.
      #
      # @param pem [String, nil]
      # @return [String, nil]
      def self.normalize_pem(pem)
        return pem if pem.nil?

        text = pem.to_s
        text.include?('\n') ? text.gsub('\n', "\n") : text
      end

      # The SAML_ENABLED switch (header: SAML_ENABLED IS THE INSTALL-WIDE
      # SWITCH). Read live on every call, never memoized: one process-wide
      # answer, and specs modify the env.
      ENABLED_VAR = 'SAML_ENABLED'

      # Is SAML switched on for this install? Default off; only a recognized
      # truthy token (ADR-037) enables it.
      #
      # RAISES on an unrecognized token, on purpose. The boot-time check in
      # ValidateAuthConfig calls this first so a typo names the flag in the
      # deploy log and stops boot; the per-request callers that can run in a
      # process that never validated (provider_active?,
      # saml_callback_route_active?) rescue and fail closed.
      #
      # @return [Boolean]
      # @raise [Onetime::ConfigError] when SAML_ENABLED is set to an
      #   unrecognized token
      def self.enabled?
        # Resolved lazily, like csp_origin_for: this file stays loadable
        # without the application's utils.
        require 'onetime/utils/strings' unless defined?(Onetime::Utils::Strings)
        Onetime::Utils::Strings.strict_bool!(ENABLED_VAR, ENV.fetch(ENABLED_VAR, nil), default: false)
      end

      # Operator-only exception for IdPs whose POST has an opaque Origin.
      # Exact boolean spelling: unset, false and malformed values all deny.
      # Tenant records and callback_origins cannot enable this policy.
      def self.allow_null_origin?
        ENV.fetch('SAML_ALLOW_NULL_ORIGIN', 'false') == 'true'
      end

      # The session-cookie prerequisite (header: OPERATOR PREREQUISITE), as a
      # checkable rule. SamlCallbackTransport stages the cookieless cross-site
      # POST and redirects to a GET that recovers the initiating session.
      # None and Lax work with this flow; Strict cannot recover the cookie.
      #
      # ONE rule for three consumers: .platform_options (so the PLATFORM
      # provider is skipped at boot and not advertised — see the header),
      # the boot warning when the tenant PLACEHOLDER registers
      # (features/omniauth.rb configure_provider) and the tenant API's
      # save-time refusal (SamlFields#validate_saml_fields!). It is
      # deliberately NOT a rung in tenant_sso_unavailable_reason: that ladder
      # feeds sso_available_for_tenant_host? and the restrict_to pin, and a
      # rung here could re-enable password sign-in on an SSO-only host. The
      # platform placement has no such hazard: the platform advertised set
      # (AuthConfig#sso_providers) feeds restrict_to only through
      # restrict_to_unmet_prerequisite, which REFUSES BOOT when 'sso' is
      # restricted to and no provider is active — fail closed, never a
      # re-opened password form.
      #
      # @param session [Hash] the resolved session settings (Onetime.session_config)
      # @return [String, nil] problem description, or nil when compatible
      def self.session_cookie_problem(session = current_session_config)
        same_site = session['same_site'].to_s.strip.downcase
        secure    = session['secure'] == true
        return nil if %w[none lax].include?(same_site) && secure

        "site.session.same_site is #{same_site.empty? ? 'unset' : "'#{same_site}'"} " \
          "and secure is #{secure}; SAML needs same_site: none or lax with secure: true " \
          'for the staged POST-to-GET callback; Strict cannot recover the initiating session'
      end

      # @return [Hash] Onetime.session_config, or {} before boot has defined it
      def self.current_session_config
        return {} unless defined?(Onetime) && Onetime.respond_to?(:session_config)

        Onetime.session_config || {}
      end
      private_class_method :current_session_config

      # The canonical origin for the PLATFORM SAML surface:
      # `scheme://site.host`, with the scheme from site.ssl. Both platform SP
      # identifiers derive from it, so the ACS URL the AuthnRequest and the
      # SP metadata advertise, and the host whose session cookie holds the
      # pending request id, are the same host by construction at boot. Before
      # registration this reads configuration; afterwards it uses the origin
      # captured from the registered ACS, even if site settings change. Never
      # derived from the request, and never by string-surgery
      # on the SP EntityID — SAML_SP_ENTITY_ID may be an opaque URN.
      #
      # @return [String] scheme://host[:port], no trailing slash
      # @raise [ArgumentError] when site.host is not configured
      def self.platform_base_url
        return @registered_platform_base_url if @registered_platform_base_url

        host = OT.conf&.get('site.host').to_s.strip
        if host.empty?
          raise ArgumentError, 'site.host is not configured, so no platform SAML SP URL can be derived'
        end

        scheme = OT.conf.get('site.ssl') == false ? 'http' : 'https'
        "#{scheme}://#{host}"
      end

      # Only the registration callable pins this value. Availability probes
      # must neither establish nor move the host used by the live strategy.
      def self.platform_registration_options
        options                       = platform_options
        @registered_platform_base_url = URI.join(options.fetch(:assertion_consumer_service_url), '/').to_s.chomp('/').freeze
        options
      end

      # Our SP EntityID on the PLATFORM surface: SAML_SP_ENTITY_ID when set,
      # otherwise .platform_base_url + the strategy's request path +
      # '/metadata' — the URL the SP metadata is actually served from, which
      # is the convention IdP admins expect. NEVER blank: ruby-saml skips
      # audience validation on a blank sp_entity_id (response.rb
      # validate_audience), and the subclass refuses one outright.
      #
      # A boot-time constant, not derived per request: the IdP registers ONE
      # audience for the platform, whichever host a request arrives on.
      #
      # @param route_name [String] the configured route name (SAML_ROUTE_NAME)
      # @return [String]
      # @raise [ArgumentError] when neither source yields a value
      def self.platform_sp_entity_id(route_name)
        explicit = ENV.fetch('SAML_SP_ENTITY_ID', '').to_s.strip
        return explicit unless explicit.empty?

        base = begin
          platform_base_url
        rescue ArgumentError
          raise ArgumentError,
            'SAML_SP_ENTITY_ID is unset and site.host is not configured, so no SP EntityID can be derived'
        end

        "#{base}/auth/sso/#{route_name}/metadata"
      end

      # Our ACS URL on the PLATFORM surface: .platform_base_url + the
      # strategy's callback path. Pinned into the strategy options by
      # .platform_options so omniauth-saml never falls back to the
      # request-derived RequestBoundSAML#callback_url for this surface. There
      # is no env override: the ACS is where the browser POSTs the response,
      # so it can only ever be a URL this application serves, and the IdP
      # compares it against the AuthnRequest's AssertionConsumerServiceURL.
      #
      # @param route_name [String] the configured route name (SAML_ROUTE_NAME)
      # @return [String]
      # @raise [ArgumentError] when site.host is not configured
      def self.platform_acs_url(route_name)
        "#{platform_base_url}/auth/sso/#{route_name}/callback"
      end

      # Is +host+ the boot-pinned platform SAML host — the hostname of
      # .platform_base_url, where .platform_acs_url lands? Port- and
      # case-insensitive, through the same normalizer
      # DomainStrategy.canonical_host? admits a candidate with, so a
      # `site.host` configured as an authority (localhost:7143) matches a
      # request that arrives as `localhost`. False when site.host is not
      # configured (there is no platform SAML host to be).
      #
      # Platform SAML is served only on this host. Tenant domain verification
      # never authorizes receiving assertions from the platform IdP.
      #
      # NARROWER than DomainStrategy.canonical_host? on purpose: that
      # predicate covers the whole canonical SET (features.domains.default,
      # link_domains), and a split deployment's secondary canonical host is
      # NOT the ACS host — a sign-in started there ends as
      # :saml_acs_host_mismatch like any other off-host start.
      #
      # @param host [String, nil] a hostname, with or without a port
      # @return [Boolean]
      def self.platform_host?(host)
        # Resolved lazily, like csp_origin_for: this file stays loadable
        # without the application's utils.
        require 'onetime/utils/domain_parser' unless defined?(Onetime::Utils::DomainParser)

        candidate = Onetime::Utils::DomainParser.extract_hostname(host.to_s)
        return false if candidate.nil?

        platform = Onetime::Utils::DomainParser.extract_hostname(URI.parse(platform_base_url).host.to_s)
        !platform.nil? && candidate.casecmp?(platform)
      rescue ArgumentError, URI::Error
        false
      end

      # Platform strategy options from the env. Raises ArgumentError (caught by
      # configure_provider, mirrored by .platform_usable?) with a message that
      # names the offending variable or setting.
      #
      # The session cookie is checked FIRST: it is an install-level
      # prerequisite that no SAML_* value can satisfy, so it is the problem
      # an operator has to fix before any other one is worth reporting, and
      # it is a Hash read where the trio costs an X.509 parse (this runs per
      # request via .platform_usable?).
      #
      # @return [Hash]
      def self.platform_options
        cookie_problem = session_cookie_problem
        raise ArgumentError, cookie_problem unless cookie_problem.nil?

        options = begin
          strategy_options_for(
            idp_sso_service_url: ENV.fetch('SAML_IDP_SSO_SERVICE_URL', nil),
            idp_entity_id: ENV.fetch('SAML_IDP_ENTITY_ID', nil),
            idp_cert: ENV.fetch('SAML_IDP_CERT', nil),
            uid_attribute: ENV.fetch('SAML_UID_ATTRIBUTE', nil),
            name_id_format: ENV.fetch('SAML_NAME_ID_FORMAT', PERSISTENT_NAME_ID_FORMAT),
          )
        rescue ArgumentError => ex
          raise ArgumentError,
            "#{ex.message} (check SAML_IDP_SSO_SERVICE_URL, SAML_IDP_ENTITY_ID, SAML_IDP_CERT, " \
            'SAML_NAME_ID_FORMAT, SAML_UID_ATTRIBUTE)'
        end

        route_name                               = ENV.fetch('SAML_ROUTE_NAME', 'saml')
        options[:sp_entity_id]                   = platform_sp_entity_id(route_name)
        options[:assertion_consumer_service_url] = platform_acs_url(route_name)
        options
      end

      # Is the platform provider not just SET but USABLE — the SAML_* vars
      # valid, an SP EntityID and ACS URL derivable, and the session cookie
      # SAML-compatible? The :vars_valid predicate (see the registry header
      # for why the advertised and registered provider sets need one shared
      # answer). Runs per request on the serializer and HttpOrigin paths; one
      # X.509 parse, no I/O.
      #
      # @return [Boolean]
      def self.platform_usable?
        platform_options
        true
      rescue ArgumentError
        false
      end

      DEFINITION = {
        key: :saml,
        label: 'SAML',
        strategy: :request_bound_saml,
        # Requires omniauth-saml itself, re-points ruby-saml's STDOUT logger,
        # and registers the :request_bound_saml camelization. lib/ is on the
        # load path.
        gem_require: 'onetime/sso_provider/request_bound_saml',
        issuer_capable: true,
        # SAML has no client credential: there is deliberately no
        # SAML_CLIENT_ID, and configure_provider logs 'client_id: (none)'.
        # The install-wide switch (#4604): consulted BEFORE required_vars by
        # both configure_provider (no route, no gem load) and
        # AuthConfig#provider_active? (no button, no admitted IdP origin), so
        # the registered and advertised sets agree the same way :vars_valid
        # makes them agree.
        enabled: -> { enabled? },
        enabled_var: ENABLED_VAR,
        required_vars: %w[SAML_IDP_SSO_SERVICE_URL SAML_IDP_ENTITY_ID SAML_IDP_CERT],
        vars_valid: -> { platform_usable? },
        route_var: 'SAML_ROUTE_NAME',
        route_default: 'saml',
        display_var: 'SAML_DISPLAY_NAME',
        display_default: 'SAML SSO',
        trust_var: 'SAML_TRUST_EMAIL_FOR_LINKING',
        trust_default: false,
        idp_origin_from: 'SAML_IDP_SSO_SERVICE_URL',

        # Registered when org-level SSO is on and the platform has no SAML
        # config, so the route exists for the OmniAuthTenant hook to inject a
        # tenant's trio + per-request SP identifiers into. The trust anchors
        # are BLANK on purpose, not 'placeholder': RequestBoundSAML refuses a
        # blank idp_entity_id / sp_entity_id at both phases
        # (:saml_misconfigured), so a request that reaches this route without
        # tenant injection fails closed instead of redirecting somewhere. No
        # :issuer key here either.
        placeholder_options: hardened_options.merge(
          security: SECURITY,
          idp_sso_service_url: 'https://placeholder.invalid/saml/sso',
          idp_entity_id: '',
          idp_cert: '',
          sp_entity_id: '',
        ).freeze,
        strategy_options: -> { platform_registration_options },
      }.freeze
    end
  end
end
