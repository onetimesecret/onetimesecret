# lib/onetime/models/custom_domain/sso_config.rb
#
# frozen_string_literal: true

require 'digest'
require_relative '../features/boolean_encoding'
require_relative '../features/guarded_config_writes'
require_relative '../../domain_validation/ascii_hostname'
# Configuration-only and gem-free (it never loads omniauth-saml/ruby-saml):
# the shared SAML validators and the single hardened-options builder (#4450).
require_relative '../../sso_provider/saml'
# The metadata-URL rule (#saml_validation_errors). Gem-free at load: it
# requires ruby-saml only when a document is parsed, which the model never
# does.
require_relative '../../sso_provider/idp_metadata'
# The token endpoint client-authentication mapping shared with the platform
# OIDC definition (#4764).
require_relative '../../sso_provider/oidc'
# The tenant ID format, shared with the connection test and the credential
# probe. Gem-free at load.
require_relative '../../sso_provider/entra'

#
# CustomDomain::SsoConfig - Per-domain SSO credential storage
#
# This model stores SSO credentials bound to a specific CustomDomain.
# This enables multi-IdP configurations where different domains owned
# by the same organization can use different identity providers.
#
# Use Cases:
#   - Regional compliance: secrets.acme.eu uses a regional OIDC IdP, secrets.acme.com uses Entra ID
#   - Gradual rollout: enable SSO on one domain before expanding to others
#   - Subsidiary isolation: different business units use different IdPs
#
# Credential Binding:
#   Credentials are encrypted with AAD (Additional Authenticated Data) bound
#   to domain_id, preventing credential swapping attacks between domains.
#
# See: apps/web/auth/config/hooks/omniauth_tenant.rb (tenant resolution)
#
class Onetime::CustomDomain::SsoConfig < Familia::Horreum
  include Familia::Features::Autoloader

  SCHEMA = 'models/domain-sso-config'

  # Supported SSO provider types.
  #
  # Tenant SSO is OIDC/Entra-only by design (#3902). Identity partitioning
  # is keyed (provider, issuer, uid), so a tenant provider must resolve a
  # tenant-distinguishing issuer. GitHub (plain OAuth2, no issuer) and
  # Google (single GLOBAL issuer accounts.google.com) both resolve to the
  # shared '' sentinel, which cannot partition identities per tenant —
  # their callbacks are refused on tenant surfaces (PR #3900,
  # refuse_issuerless_on_tenant?), so they are not configurable here.
  # PLATFORM/install-level SSO still supports them (separate surface,
  # registered from ENV in apps/web/auth/config/features/omniauth.rb).
  #
  # SAML (#4450) qualifies on the same rule: its issuer is the tenant's
  # own IdP EntityID (idp_entity_id), which
  # OmniAuth::Strategies::RequestBoundSAML proves byte-equal to the single
  # Issuer of every validated response before an identity is keyed on it.
  PROVIDER_TYPES = %w[oidc entra_id saml].freeze

  # Provider types that authenticate to the IdP with an OAuth client
  # credential. SAML has none — its trust anchor is the IdP's signing
  # certificate — so client_id / client_secret are neither required nor
  # stored for it. The ONE list the model, the API logic
  # (put/patch/test_connection) and the contract test read, so "is
  # client_id required?" has a single answer per provider type.
  CLIENT_CREDENTIAL_PROVIDER_TYPES = %w[oidc entra_id].freeze

  # The SAML IdP trio. All three are encrypted_fields (below) and all
  # three are required for provider_type 'saml'.
  SAML_FIELDS = [:idp_sso_service_url, :idp_entity_id, :idp_cert].freeze

  # Accepted values of token_endpoint_auth_method (oidc only, #4764). Blank
  # means "gem default". The symbol each one maps to lives with the
  # platform definition, which reads the same names from
  # OIDC_CLIENT_AUTH_METHOD.
  TOKEN_ENDPOINT_AUTH_METHODS = Onetime::SsoProvider::Oidc::CLIENT_AUTH_METHODS.keys.freeze

  # Longest value of each text field, in characters for display_name (the
  # settings form has the same limit) and in bytes for the others.
  #
  # An administrator of an organization chooses these values, and the record is
  # loaded for each page of the domain, before anybody is signed in. Without a
  # limit, one saved value sets the cost of every page load.
  #
  # The limits are well above what a provider issues. An issuer of more than
  # 1280 bytes could not be stored with a new identity
  # (Auth::Config::Features::OmniAuth::IDENTITY_ISSUER_MAX_BYTES), and SAML
  # limits an EntityID to 1024. idp_cert has its own limit
  # (Saml::MAX_CERT_BYTES). provider_type, token_endpoint_auth_method and
  # name_id_format accept only fixed values.
  #
  # They apply to a saved record as well (#validation_errors): a record with a
  # longer value keeps working and can be disabled, and any other edit has to
  # replace that value.
  DISPLAY_NAME_MAX_LENGTH = 100
  FIELD_MAX_BYTES         = {
    tenant_id: 255,
    client_id: 1024,
    client_secret: 4096,
    issuer: 1280,
    idp_sso_service_url: 2048,
    idp_entity_id: 1024,
    idp_metadata_url: 2048,
  }.freeze

  # Largest list, in bytes of the JSON it is stored as. For allowed_domains
  # that is room for more than a thousand domains of ordinary length.
  LIST_MAX_BYTES = {
    allowed_domains: 32 * 1024,
    callback_origins: 8 * 1024,
  }.freeze

  # Provider metadata for UI filtering logic
  #
  # :requires_domain_filter - When true, UI should show domain filter config
  #   prominently because the IdP doesn't restrict access by default.
  #   When false, IdP controls access via user/app assignment.
  #
  # :idp_controls_access - When true, the IdP is the source of truth for
  #   which users can access the app. When false, anyone with valid IdP
  #   credentials could potentially authenticate.
  #
  # Neither flag says anything about the domain of the asserted `email`
  # claim. On every provider type, tenant SSO creates an account only for
  # an address inside a custom domain the organization has proven, by TXT
  # check or Colonel override (Organization#owns_email_domain?,
  # CustomDomain#ownership_proven?, #4734); the allowlist selects among
  # those domains and an empty list admits all of them.
  #
  PROVIDER_METADATA = {
    'oidc' => {
      requires_domain_filter: true,
      idp_controls_access: false,
      description: 'Generic OpenID Connect provider - domain filtering recommended',
    },
    'entra_id' => {
      requires_domain_filter: false,
      idp_controls_access: true,
      description: 'Microsoft Entra ID - app assignment controls who may sign in; accounts are created only for addresses in domains your organization has proven',
    },
    # Treated like generic OIDC, not like Entra: "SAML" names a protocol,
    # not an IdP, so nothing here can promise that the IdP restricts who
    # may reach this application. Recommending the domain filter is the
    # conservative default; an operator whose IdP does app assignment
    # simply leaves the allowlist empty.
    'saml' => {
      requires_domain_filter: true,
      idp_controls_access: false,
      description: 'Generic SAML 2.0 identity provider - domain filtering recommended',
    },
  }.freeze

  # Map provider_type to platform route name ENV var and default.
  # Must match platform registration in omniauth.rb.
  # Tenant requests reuse platform-registered strategies, so the
  # route_name sent to frontend must match the registered route.
  PROVIDER_ROUTE_MAP = {
    'oidc' => { env_var: 'OIDC_ROUTE_NAME', default: 'oidc' },
    'entra_id' => { env_var: 'ENTRA_ROUTE_NAME', default: 'entra' },
    'saml' => { env_var: 'SAML_ROUTE_NAME', default: 'saml' },
  }.freeze

  prefix :custom_domain__sso_config

  feature :encrypted_fields

  # domain_id is the CustomDomain's identifier (objid), used as our key.
  # This creates a 1:1 relationship: one SSO config per domain.
  identifier_field :domain_id
  field :domain_id

  # Core configuration fields
  field :provider_type   # One of PROVIDER_TYPES
  field :enabled         # Boolean string ('true'/'false')
  field :display_name    # Human-readable name for UI

  # Provider-specific fields
  #
  # Required fields vary by provider_type:
  #   - entra_id: requires tenant_id
  #   - oidc:     requires issuer
  #   - saml:     requires idp_sso_service_url, idp_entity_id, idp_cert
  #
  # Every provider carries a tenant-distinguishing issuer — the reason
  # issuerless OAuth2 providers were removed from this surface (#3902,
  # see PROVIDER_TYPES).
  #
  # Universal required fields (all providers):
  #   - provider_type
  # client_id is required for the OAuth-family types only
  # (CLIENT_CREDENTIAL_PROVIDER_TYPES); SAML has no client credential.
  # client_secret is required for entra_id only — OIDC public clients
  # (PKCE) may omit it. display_name is optional.
  #
  # See: validation_errors method for enforcement
  #
  field :tenant_id       # Entra ID: Azure AD tenant ID (required for entra_id only)
  field :issuer          # OIDC: Issuer URL for discovery (required for oidc only)
  # OIDC: how the client secret reaches the token endpoint — one of
  # TOKEN_ENDPOINT_AUTH_METHODS, or blank for the gem default (#4764).
  # Optional, oidc only; the API clears it for the other provider types.
  field :token_endpoint_auth_method

  # Encrypted credential storage with domain-bound AAD
  encrypted_field :client_id, aad_fields: [:domain_id]
  encrypted_field :client_secret, aad_fields: [:domain_id]

  # SAML IdP trio (#4450; SAML_FIELDS). None of the three is a SECRET —
  # an SSO URL, an EntityID and a PUBLIC certificate are all things the
  # IdP publishes, and the API serializer returns them in plaintext. They
  # are encrypted_fields for INTEGRITY: together they are the tenant's
  # whole trust anchor (whose signature is accepted, and which issuer the
  # identities are keyed on), and the domain_id-bound AAD means a value
  # copied from — or swapped with — another domain's record fails to
  # decrypt instead of silently re-pointing this domain's logins at a
  # different IdP. Every reader must therefore treat a reveal FAILURE as
  # an error state, never as "unset" (see #reveal_saml_field).
  #
  # There is deliberately no fingerprint field. Fingerprint-only trust
  # accepts whatever certificate the RESPONSE embeds (ruby-saml, SHA1 by
  # default); trust here is a pinned PEM certificate or nothing.
  encrypted_field :idp_sso_service_url, aad_fields: [:domain_id]
  encrypted_field :idp_entity_id, aad_fields: [:domain_id]
  encrypted_field :idp_cert, aad_fields: [:domain_id]
  encrypted_field :name_id_format, aad_fields: [:domain_id]
  encrypted_field :callback_origins_json, aad_fields: [:domain_id]

  # Where the admin last imported the trio from: the SAML IdP metadata URL
  # (docs/specs/sso/saml-idp-metadata-consumption.md, Phase 1). Optional,
  # saml only (the API clears it for every other provider type). Like the
  # trio it is not a SECRET, and the serializer returns it in plaintext; it
  # is an encrypted_field for the same INTEGRITY reason, bound to domain_id
  # through AAD: once a scheduled refresh reads it (Phase 2), it is the
  # source the trust anchor is updated from, and a value swapped in from
  # another domain's record must fail to decrypt rather than quietly point
  # this domain's refresh at another IdP. Declared this way now so that
  # change needs no field migration.
  #
  # It is NOT a login input and NOT a trio field: it is outside SAML_FIELDS,
  # #saml_trio, #credential_fingerprint and #build_saml_options, which never
  # reveal it, so an unreadable or malformed value cannot stop a sign-in. It
  # is checked structurally, only when present (#saml_validation_errors).
  encrypted_field :idp_metadata_url, aad_fields: [:domain_id]

  def saml_name_id_format
    value = name_id_format&.reveal { it }.to_s
    value.empty? ? Onetime::SsoProvider::Saml::PERSISTENT_NAME_ID_FORMAT : value
  end

  def callback_origins
    value   = callback_origins_json&.reveal { it }.to_s
    origins = value.empty? ? [] : JSON.parse(value)
    problem = Onetime::SsoProvider::Saml.callback_origins_problem(origins)
    raise ArgumentError, problem if problem

    origins
  end

  def callback_origins=(origins)
    problem = Onetime::SsoProvider::Saml.callback_origins_problem(origins)
    raise ArgumentError, problem if problem

    self.callback_origins_json = JSON.generate(origins)
  end

  # Domain allowlist (JSON array string)
  field :allowed_domains_json

  # Timestamps (Unix epoch integers)
  field :created
  field :updated

  # Stable across edits, fresh on delete/recreate (including within one second).
  field :outcome_generation

  def signin_outcome_generation
    return outcome_generation unless outcome_generation.to_s.empty?

    # Pre-existing configs have no generation. Their creation stamp is stable;
    # every replacement created by this version gets a random generation.
    "legacy:#{created}" unless created.to_s.empty?
  end

  # Enforcement settings
  field :enforce_sso_only  # Boolean string ('true'/'false')
  field :grant_org_scope   # Boolean string ('true'/'false')

  # Opt-in: create accounts only for addresses inside a domain the
  # organization has proven it owns (#4734). Boolean string
  # ('true'/'false'). See #verified_email_domain_requirement.
  field :require_verified_email_domain

  # Field encoding specs consumed by the boolean_encoding feature (below)
  # and the registry's load-time setter check. SSO is not colonel-editable
  # (ConfigRegistry KINDS `editable: false`), so these do not enter the
  # registry's composed FIELD_SPECS (#3951).
  FIELD_SPECS = {
    'enabled' => { type: :boolean, storage: :string },
    'enforce_sso_only' => { type: :boolean, storage: :string },
    'grant_org_scope' => { type: :boolean, storage: :string },
    'require_verified_email_domain' => { type: :boolean, storage: :string },
  }.freeze

  # Tolerant predicates + normalizing setters for the boolean fields in
  # FIELD_SPECS above (#3951). Must come after both the field
  # declarations and the constant.
  feature :boolean_encoding
  feature :guarded_config_writes

  def init
    self.enabled          ||= 'false'
    self.provider_type    ||= 'oidc'
    self.enforce_sso_only ||= 'false'
    self.grant_org_scope  ||= 'false'

    self.require_verified_email_domain ||= 'false'
  end

  # Which setting requires a verified email domain for new accounts created
  # through SSO on this domain (RISK-2026-10-10-01, #4734).
  #
  # The install setting (auth: full.sso.require_verified_email_domain) wins
  # and applies to every domain; otherwise this record's own
  # require_verified_email_domain decides. Both default to off, so a record
  # that never set the field, including every record saved before the field
  # existed, answers nil unless the install setting is on.
  #
  # The one definition of "the rule is on" for the create-path gate, the
  # sign-in log line, the settings API and the audit command.
  #
  # @return [Symbol, nil] :install, :domain, or nil when the rule is off
  def verified_email_domain_requirement
    return :install if Onetime.auth_config.sso_require_verified_email_domain?

    require_verified_email_domain? ? :domain : nil
  end

  # Returns metadata for the current provider type.
  #
  # @return [Hash] Provider metadata
  def provider_metadata
    PROVIDER_METADATA.fetch(provider_type, {})
  end

  # Whether domain filtering is recommended for this provider.
  #
  # @return [Boolean]
  def requires_domain_filter?
    provider_metadata.fetch(:requires_domain_filter, false)
  end

  # Whether the IdP controls access via user/app assignment.
  #
  # @return [Boolean]
  def idp_controls_access?
    provider_metadata.fetch(:idp_controls_access, true)
  end

  # Returns the platform route name for this provider.
  #
  # Tenant requests reuse platform-registered OmniAuth strategies.
  # This method resolves the route name that matches the platform's
  # registered route, ensuring the frontend constructs valid URLs.
  #
  # The route name is determined by ENV vars (e.g., ENTRA_ROUTE_NAME)
  # that control platform strategy registration in omniauth.rb.
  #
  # @return [String] Platform route name (e.g., 'entra' for entra_id)
  def platform_route_name
    mapping = PROVIDER_ROUTE_MAP[provider_type]
    return provider_type unless mapping

    ENV.fetch(mapping[:env_var], mapping[:default])
  end

  # Whether a sign-in through this configuration resolves to `issuer`, the
  # issuer stored with an identity. Always false for SAML, whose stored issuer
  # names the domain, so an identity of another domain never matches it.
  #
  # @param issuer [String]
  # @return [Boolean]
  def accepts_issuer?(issuer)
    case provider_type
    when 'oidc'
      self.issuer.to_s == issuer.to_s
    when 'entra_id'
      !tenant_id.to_s.empty? && issuer.to_s.downcase.include?(tenant_id.to_s.downcase)
    else
      false
    end
  end

  # Enable SSO for this domain.
  # @return [void]
  def enable!
    update_stored!(enabled: 'true')
  end

  # Disable SSO for this domain.
  # @return [void]
  def disable!
    update_stored!(enabled: 'false')
  end

  # Fields that decide whether a sign-in through this record can work.
  # display_name, allowed domains, the enforcement flags and timestamps
  # are left out: editing them does not change what a check proved.
  CREDENTIAL_PLAIN_FIELDS     = [:provider_type, :tenant_id, :issuer, :token_endpoint_auth_method].freeze
  CREDENTIAL_ENCRYPTED_FIELDS = [:client_id, :client_secret, *SAML_FIELDS, :name_id_format, :callback_origins_json].freeze

  # Digest of the stored credential fields, to tell whether a record is
  # still the one a check ran against.
  #
  # Encrypted fields contribute their stored ciphertext, never a revealed
  # value. Each write encrypts with a fresh nonce, so re-saving the same
  # secret changes the digest: a false "changed", never a false "same".
  # `updated` cannot serve here; it has one-second resolution, and a save
  # and a check can fall in the same second.
  #
  # @return [String] hex SHA-256
  def credential_fingerprint
    values  = CREDENTIAL_PLAIN_FIELDS.map { public_send(it).to_s }
    values += CREDENTIAL_ENCRYPTED_FIELDS.map { public_send(it)&.encrypted_value.to_s }
    Digest::SHA256.hexdigest(JSON.generate(values))
  end

  # Get the list of allowed email domains.
  #
  # @return [Array<String>] Lowercase domain names
  def allowed_domains
    return [] if allowed_domains_json.to_s.empty?

    JSON.parse(allowed_domains_json)
  rescue JSON::ParserError
    []
  end

  # Set the list of allowed email domains.
  #
  # Validates each domain using PublicSuffix to ensure it has a valid TLD.
  # Supports internationalized domain names (IDN): an entry is stored as
  # typed (so the UI shows "bücher.de", not its A-label) and compared by its
  # A-label (see matching_allowed_domain). Entries that name the same domain
  # in different forms ("bücher.de", "xn--bcher-kva.de") collapse to the
  # first one given. A Unicode entry with no exact A-label form is rejected
  # (AsciiHostname.comparison_key), since it could never match an address.
  #
  # @param domains [Array<String>] Domain names to allow
  # @return [void]
  # @raise [Onetime::Problem] if any domain is invalid
  def allowed_domains=(domains)
    normalized                = self.class.normalize_allowed_domains(domains)
    self.allowed_domains_json = normalized.empty? ? nil : JSON.generate(normalized)
  end

  # The list allowed_domains= stores for the given input: stripped,
  # downcased, blanks dropped, duplicates (including two forms of one IDN)
  # collapsed to the first given. Exposed so a caller that needs to know
  # what a write will persist (the PATCH audit log) reads the same answer
  # as the setter.
  #
  # @param domains [Array<String>, nil]
  # @return [Array<String>]
  # @raise [Onetime::Problem] if any domain is invalid
  def self.normalize_allowed_domains(domains)
    normalized = Array(domains).map { it.to_s.strip.downcase }.uniq.reject(&:empty?)

    # Validate each domain using PublicSuffix (handles IDN, validates TLD)
    keys = normalized.to_h do |domain|
      Onetime::Utils::DomainParser.cached_parse(domain)
      key = Onetime::DomainValidation::AsciiHostname.comparison_key(domain)
      raise Onetime::Problem, "Invalid domain: #{domain} (no exact IDNA A-label form)" unless key

      [domain, key]
    rescue PublicSuffix::Error => ex
      raise Onetime::Problem, "Invalid domain: #{domain} (#{ex.message})"
    end

    # Two forms of one name keep the first given.
    normalized.uniq { keys[it] }
  end

  # Whether allowed_domains_json holds something we cannot read as a
  # domain list.
  #
  # allowed_domains (above) swallows JSON::ParserError and returns [], and
  # valid_email_domain? reads an empty list as "no allowlist configured →
  # allow all". That pairing is right for display surfaces — a corrupt
  # value must not 500 the config UI — but on the AUTHENTICATION path it
  # inverts the operator's intent: a hand-edited or truncated value would
  # silently disable the very restriction it encodes. Callers that gate
  # sign-in consult this first and deny when it is true, so a value we
  # cannot parse fails closed instead of opening the door.
  #
  # An absent/empty value is NOT corrupt — that is the legitimate "no
  # allowlist" state written by allowed_domains= when the list is empty.
  # A well-formed empty array ("[]") is likewise not corrupt. A
  # whitespace-only value IS corrupt: no app write path produces one
  # (allowed_domains= writes nil or valid JSON), and allowed_domains
  # above — whose blank guard does not strip — would degrade it to
  # allow-all, the exact silent failure this predicate exists to catch.
  # JSON.parse tolerates surrounding whitespace, so a padded-but-valid
  # value still reads as well-formed.
  #
  # @return [Boolean] true when a value is present but unreadable as an Array
  def allowed_domains_corrupt?
    raw = allowed_domains_json.to_s
    return false if raw.empty?

    !JSON.parse(raw).is_a?(Array)
  rescue JSON::ParserError
    true
  end

  # Validate an email address against the allowed domains list.
  #
  # NOTE: returns true when the list is empty — an unconfigured allowlist
  # means "allow every domain the IdP will authenticate", which is the
  # intended state for providers that control access themselves (Entra ID,
  # see PROVIDER_METADATA). Authentication callers must therefore pair this
  # with allowed_domains_corrupt? so an unreadable list is not mistaken for
  # an unconfigured one.
  #
  # @param email [String] Email address to validate
  # @return [Boolean] true if email domain is allowed
  def valid_email_domain?(email)
    domains = allowed_domains
    domains.empty? || !matching_allowed_domain(email, domains: domains).nil?
  end

  # The allowlist entry an address's domain matches, as stored, or nil.
  #
  # An exact match wins, so every address that matched byte for byte still
  # does. Otherwise the two are compared by A-label
  # (AsciiHostname.comparison_key): an entry typed as "bücher.de" matches an
  # IdP asserting "xn--bcher-kva.de" and the reverse (RISK-2026-10-10-03,
  # #4736). The result differs from the address's domain exactly when only
  # the forms differed, which the tenant callback logs.
  #
  # Does not treat an empty list as allow-all; valid_email_domain? does.
  #
  # @param email [String] Email address to match
  # @param domains [Array<String>] the list, when the caller has already
  #   read it (saves a second parse of allowed_domains_json)
  # @return [String, nil] the matching entry
  def matching_allowed_domain(email, domains: allowed_domains)
    email_domain = email.to_s.split('@').last&.downcase
    return nil if email_domain.nil? || email_domain.empty?

    return email_domain if domains.include?(email_domain)

    key = Onetime::DomainValidation::AsciiHostname.comparison_key(email_domain)
    return nil unless key

    domains.find { Onetime::DomainValidation::AsciiHostname.comparison_key(it) == key }
  end

  # Generate OmniAuth strategy options for runtime injection.
  #
  # @return [Hash] OmniAuth provider options
  # @raise [Onetime::Problem] if provider_type is unsupported
  def to_omniauth_options
    case provider_type
    when 'oidc'
      build_oidc_options
    when 'entra_id'
      build_entra_id_options
    when 'saml'
      build_saml_options
    else
      raise Onetime::Problem, "Unsupported SSO provider type: #{provider_type}"
    end
  end

  # Load the associated CustomDomain record.
  #
  # @return [CustomDomain, nil] The domain or nil if not found
  def custom_domain
    Onetime::CustomDomain.find_by_identifier(domain_id)
  end

  # Load the owning Organization via the CustomDomain.
  #
  # @return [Organization, nil] The organization or nil if not found
  def organization
    domain = custom_domain
    return nil unless domain

    Onetime::Organization.load(domain.org_id)
  end

  # Validate that all required fields are present for the provider type.
  #
  # @return [Array<String>] List of validation error messages
  def validation_errors
    errors = []

    errors << 'domain_id is required' if domain_id.to_s.empty?
    errors << 'provider_type is required' if provider_type.to_s.empty?
    errors << "provider_type must be one of: #{PROVIDER_TYPES.join(', ')}" unless PROVIDER_TYPES.include?(provider_type)

    # Check encrypted values for presence
    client_id_val     = begin
                      client_id&.reveal { it }
    rescue StandardError
                      nil
    end
    client_secret_val = begin
                          client_secret&.reveal { it }
    rescue StandardError
                          nil
    end

    # Client credentials belong to the OAuth-family types only. SAML has
    # none (CLIENT_CREDENTIAL_PROVIDER_TYPES), so requiring one there
    # would force operators to invent a value that nothing reads. A
    # missing or unknown provider_type keeps the requirement: the only
    # exemption is a type KNOWN to have no client credential.
    if !PROVIDER_TYPES.include?(provider_type) || self.class.client_credentials?(provider_type)
      errors << 'client_id is required' if client_id_val.to_s.empty?
      errors << 'client_secret is required' if client_secret_val.to_s.empty? && provider_type != 'oidc'
    end

    errors.concat(
      [
        self.class.length_problem(:display_name, display_name),
        self.class.length_problem(:tenant_id, tenant_id),
        self.class.length_problem(:issuer, issuer),
        self.class.length_problem(:client_id, client_id_val),
        self.class.length_problem(:client_secret, client_secret_val),
        self.class.list_length_problem(:allowed_domains, allowed_domains),
      ].compact,
    )

    # Provider-specific field requirements:
    #
    #   | provider_type | tenant_id | issuer   | client_id | client_secret | SAML trio |
    #   |---------------|-----------|----------|-----------|---------------|-----------|
    #   | entra_id      | UUID      | -        | required  | required      | -         |
    #   | oidc          | -         | required | required  | optional      | -         |
    #   | saml          | -         | -        | -         | -             | required  |
    #
    # OIDC supports public clients (PKCE flow) without a client secret.
    # Every tenant provider requires an issuer-bearing field (issuer,
    # tenant_id or idp_entity_id) — issuerless providers are not
    # configurable (#3902).
    #
    case provider_type
    when 'oidc'
      errors << 'issuer is required for OIDC provider' if issuer.to_s.empty?
      errors.concat(token_endpoint_auth_method_errors)
    when 'entra_id'
      if tenant_id.to_s.empty?
        errors << 'tenant_id is required for Entra ID provider'
      elsif !Onetime::SsoProvider::Entra.tenant_id?(tenant_id)
        errors << 'tenant_id must be a valid UUID for Entra ID provider'
      end
    when 'saml'
      errors.concat(saml_validation_errors)
    end

    # Only oidc reads token_endpoint_auth_method (build_oidc_options); on any
    # other type a stored value is a defect the API's clearing should have
    # prevented, not a setting waiting for a provider switch.
    if provider_type != 'oidc' && !token_endpoint_auth_method.to_s.strip.empty?
      errors << 'token_endpoint_auth_method is only supported for OIDC provider'
    end

    errors
  end

  # @return [Array<String>] empty when blank or one of TOKEN_ENDPOINT_AUTH_METHODS
  def token_endpoint_auth_method_errors
    value = token_endpoint_auth_method.to_s.strip
    return [] if value.empty? || TOKEN_ENDPOINT_AUTH_METHODS.include?(value)

    ["token_endpoint_auth_method must be one of: #{TOKEN_ENDPOINT_AUTH_METHODS.join(', ')}"]
  end

  # Plaintext of one SAML trio field ('' when unset).
  #
  # RAISES on a reveal failure, on purpose: for an AAD-bound trust anchor
  # "cannot decrypt" means the value was corrupted, swapped in from
  # another domain's record, or encrypted under a key this process does
  # not hold — exactly what the binding exists to catch. Callers choose
  # the failure direction explicitly (the serializer flags it, the
  # OmniAuth path refuses the login, validation reports the field as
  # unreadable); nothing gets to read it as "unset" by accident.
  #
  # @param name [Symbol] one of SAML_FIELDS
  # @return [String]
  # @raise [ArgumentError] for a field outside SAML_FIELDS
  # @raise [StandardError] whatever Familia raises when reveal fails
  def reveal_saml_field(name)
    raise ArgumentError, "Not a SAML field: #{name}" unless SAML_FIELDS.include?(name)

    concealed = public_send(name)
    return '' if concealed.nil?

    concealed.reveal { it }.to_s
  end

  # Plaintext of the stored metadata URL ('' when unset). RAISES on a
  # reveal failure, for the reason #reveal_saml_field does: "cannot
  # decrypt" is corruption or a swapped value, never "unset".
  #
  # @return [String]
  # @raise [StandardError] whatever Familia raises when reveal fails
  def reveal_idp_metadata_url
    concealed = idp_metadata_url
    return '' if concealed.nil?

    concealed.reveal { it }.to_s
  end

  # The metadata URL's share of #saml_validation_errors: structural, and only
  # when a value is stored. Public because RunDiagnostics subtracts it from
  # the stored_configuration check: the URL is not a login input, so an
  # unreadable or malformed value is the form's to report and repair and
  # must not refuse activation.
  #
  # @return [Array<String>] empty, or one problem description
  def idp_metadata_url_errors
    value = begin
      reveal_idp_metadata_url
    rescue StandardError
      nil
    end
    return ['idp_metadata_url cannot be read (re-enter or clear the value)'] if value.nil?
    return [] if value.strip.empty?

    [
      self.class.length_problem(:idp_metadata_url, value) ||
        Onetime::SsoProvider::IdpMetadata.metadata_url_problem(value),
    ].compact
  end

  # The revealed trio, keyed the way
  # Onetime::SsoProvider::Saml.strategy_options_for takes it.
  #
  # @return [Hash{Symbol => String}]
  # @raise [StandardError] when any field cannot be revealed
  def saml_trio
    SAML_FIELDS.to_h { |name| [name, reveal_saml_field(name)] }
  end

  # Expiry of the stored IdP signing certificate, for the API to surface
  # to the admin (#4450). Informational only: this is deliberately NOT a
  # rung of tenant_sso_unavailable_reason, whose verdict feeds the
  # restrict_to pin — an expiry rung there could re-open password
  # sign-in on an SSO-only host. Expiry is enforced where the certificate
  # is used (#build_saml_options, which refuses the login).
  #
  # @return [Time, nil] nil for a non-saml record, an unset or unreadable
  #   certificate, or one OpenSSL cannot parse
  def idp_cert_not_after
    return nil unless provider_type == 'saml'

    pem = reveal_saml_field(:idp_cert)
    return nil if pem.strip.empty?

    Onetime::SsoProvider::Saml.parse_cert(pem)&.not_after
  rescue StandardError
    nil
  end

  # Check if the configuration is valid.
  #
  # @return [Boolean] true if no validation errors
  def valid?
    validation_errors.empty?
  end

  class << self
    # A stored display name as a page shows it before sign-in: cut at the
    # limit, because a record saved before the limit can have a longer one.
    #
    # @param name [String, nil]
    # @return [String, nil]
    def public_display_name(name)
      name&.to_s&.slice(0, DISPLAY_NAME_MAX_LENGTH)
    end

    # Whether a text value is longer than its field allows.
    #
    # @param name [Symbol] :display_name or a key of FIELD_MAX_BYTES
    # @param value [String, nil] the plaintext
    # @return [String, nil] the problem, without the value
    def length_problem(name, value)
      text = value.to_s
      if name == :display_name
        return if text.length <= DISPLAY_NAME_MAX_LENGTH

        return "display_name is longer than #{DISPLAY_NAME_MAX_LENGTH} characters"
      end

      limit = FIELD_MAX_BYTES.fetch(name)
      "#{name} is longer than #{limit} bytes" if text.bytesize > limit
    end

    # Whether a list is larger than its field allows. The size is that of the
    # JSON array: each entry with its quotes and separator.
    #
    # @param name [Symbol] a key of LIST_MAX_BYTES
    # @param values [Array, nil]
    # @return [String, nil] the problem, without the values
    def list_length_problem(name, values)
      limit = LIST_MAX_BYTES.fetch(name)
      size  = Array(values).sum(1) { it.to_s.bytesize + 3 }
      "#{name} is longer than #{limit} bytes in total" if size > limit
    end

    # Whether this provider type authenticates with an OAuth client
    # credential (client_id, and for non-OIDC types client_secret).
    #
    # @param provider_type [String]
    # @return [Boolean]
    def client_credentials?(provider_type)
      CLIENT_CREDENTIAL_PROVIDER_TYPES.include?(provider_type.to_s)
    end

    # Returns provider metadata for all supported providers.
    #
    # @return [Hash] Provider type => metadata hash
    def provider_metadata
      PROVIDER_METADATA
    end

    # Returns metadata for a specific provider type.
    #
    # @param provider_type [String] One of PROVIDER_TYPES
    # @return [Hash] Provider metadata or empty hash
    def metadata_for(provider_type)
      PROVIDER_METADATA.fetch(provider_type.to_s, {})
    end

    # Find SSO config by domain ID.
    #
    # @param domain_id [String] CustomDomain identifier (objid)
    # @return [CustomDomain::SsoConfig, nil] The config or nil if not found
    def find_by_domain_id(domain_id)
      return nil if domain_id.to_s.empty?

      load(domain_id)
    end

    # Why tenant SSO is NOT an available sign-in path for a custom domain,
    # or nil when it IS available.
    #
    # This method owns the availability ladder; tenant_sso_available_for? is
    # the boolean face of it, so there is exactly one implementation of the
    # decision. Callers that only branch use the predicate; callers that
    # must also report WHY (the omniauth runtime hook logs the rejection
    # cause on :omniauth_tenant_sso_not_enabled, and refuses outright when
    # the domain is only awaiting verification) use this one.
    #
    # Available only when the domain has its OWN enabled SsoConfig
    # (credentials store), verified ownership, AND
    # SigninConfig.sso_permitted_for? allows SSO — the same conditions
    # ConfigSerializer#resolve_tenant_sso_config uses to hand back the
    # tenant provider. Domain-id-only (no request
    # context), so it is the single source of truth shared by the
    # branded-masthead link gate
    # (Core::Views::DomainSerializer#effective_signin_enabled?) and the
    # /signin page gate (via resolve_tenant_sso_config), keeping the masthead
    # Sign In link and the /signin page in agreement for an SSO-only tenant
    # (enabled SsoConfig, no SigninConfig) — the case the link previously hid
    # while the page it points to worked.
    #
    # Scope: TENANT SsoConfig only, not the operator's platform-SSO fallback
    # (allow_platform_fallback_for_tenants?). A branded front door advertises
    # what the DOMAIN OWNER opted into, not a global operator fallback, so a
    # platform-fallback-only domain keeps its /signin page (resolve_signin
    # honors fallback) without lighting up a masthead link. See
    # ConfigSerializer#build_sso_config.
    #
    # Master-switch gate (#3901 follow-up): AUTH_ENABLED=false resolves
    # :auth_disabled before the credential checks. With the master switch
    # off, sessionauth is never registered and every session reads as
    # unauthenticated, so an SSO sign-in could only mint a session the
    # app ignores — display surfaces must not advertise it and the
    # omniauth runtime hook must not inject tenant credentials for it.
    # AUTH_SIGNIN is deliberately NOT consulted: it retires only the
    # password/email path (see SigninConfig.global_signin_enabled).
    #
    # Reasons (rung order matches the checks below):
    #   :auth_disabled             - AUTH_ENABLED master switch is off
    #   :no_sso_config             - no SsoConfig record for the domain
    #   :sso_config_disabled       - record present, its enabled switch is off
    #   :unsupported_provider_type - record's provider_type is not in
    #                                PROVIDER_TYPES (pre-#3902 legacy data;
    #                                see BackfillTenantIssuer)
    #   :saml_disabled             - a saml record while the install-wide
    #                                SAML_ENABLED switch is off (#4604):
    #                                no saml route is registered, so the
    #                                button must not be shown and the
    #                                omniauth hook must not inject the
    #                                record. Existing configs are refused
    #                                here, not deleted or disabled: the
    #                                operator flips the switch back and
    #                                they resume. Above the SigninConfig
    #                                rungs so an SSO-only domain running
    #                                SAML has NO sign-in method while
    #                                the switch is off (documented trade)
    #   :domain_unverified         - custom-domain ownership is not verified.
    #                                When the next rung would pass, this
    #                                is SigninConfig
    #                                .tenant_sso_awaiting_verification?:
    #                                the omniauth hook refuses SSO on the
    #                                host (sso_domain_unverified) instead
    #                                of falling back to platform SSO (#4579)
    #   :sso_not_permitted         - SigninConfig withholds SSO for the domain
    #
    # @param domain_id [String] CustomDomain identifier (objid)
    # @param sso_config [Onetime::CustomDomain::SsoConfig, nil] the caller's
    #   already-loaded record for domain_id, skipping the redundant lookup
    #   (the omniauth request hook loads it anyway for credential
    #   injection). A record whose domain_id does not match is ignored and
    #   the lookup runs — the availability verdict must never be computed
    #   from another domain's record.
    # @param custom_domain [Onetime::CustomDomain, nil] the caller's already-
    #   loaded domain record. A record whose identifier does not match is
    #   ignored and resolved through the SsoConfig association instead.
    # @return [Symbol, nil] the failing rung, or nil when tenant SSO is available
    def tenant_sso_unavailable_reason(domain_id, sso_config: nil, custom_domain: nil)
      return :auth_disabled unless Onetime::CustomDomain::SigninConfig.global_auth_enabled

      config = sso_config&.domain_id == domain_id ? sso_config : find_by_domain_id(domain_id)
      return :no_sso_config if config.nil?
      return :sso_config_disabled unless config.enabled?
      # Defense-in-depth against pre-#3902 stored records: google/github
      # configs predate the OIDC/Entra-only surface and would otherwise
      # reach to_omniauth_options, which raises Onetime::Problem — this
      # rung fails the SAME record closed here instead, so the masthead
      # link and /signin page (both reading this ladder) never advertise
      # a route that would 500.
      return :unsupported_provider_type unless PROVIDER_TYPES.include?(config.provider_type)
      return :saml_disabled if config.provider_type == 'saml' && !Onetime::SsoProvider::Saml.enabled?

      domain   = custom_domain if custom_domain&.identifier == domain_id
      domain ||= config.custom_domain
      return :domain_unverified unless domain&.verified
      return :sso_not_permitted unless Onetime::CustomDomain::SigninConfig.sso_permitted_for?(domain_id)

      nil
    end

    # Whether tenant SSO is an available sign-in path for a custom domain.
    #
    # Boolean face of tenant_sso_unavailable_reason — see that method for
    # the full semantics (gate ladder, scope, master switch, and the
    # sso_config: pass-through contract). Identical parameters.
    #
    # @param domain_id [String] CustomDomain identifier (objid)
    # @param sso_config [Onetime::CustomDomain::SsoConfig, nil] caller's
    #   already-loaded record for domain_id (mismatched records ignored)
    # @param custom_domain [Onetime::CustomDomain, nil] caller's already-
    #   loaded domain record (mismatched records ignored)
    # @return [Boolean] true if tenant SSO can be used to sign in
    def tenant_sso_available_for?(domain_id, sso_config: nil, custom_domain: nil)
      tenant_sso_unavailable_reason(domain_id, sso_config: sso_config, custom_domain: custom_domain).nil?
    end

    # Why a sign-in that ran with `used` must not go on, or nil when it may.
    #
    # The callback of an OAuth provider talks to that provider before anybody
    # is signed in, and the provider decides how long that takes. An
    # administrator can disable, replace or delete the configuration in the
    # meantime. So the sign-in asks again afterwards, and the stored records
    # decide: nothing here comes from a copy that the request already had.
    #
    # A configuration that was saved with other credentials, or deleted and
    # created again, is another trust anchor than the one that vouched for the
    # person. #credential_fingerprint tells them apart. It also changes when
    # the same credentials are saved again, and then the person has to try
    # again. The settings form saves the client ID with every change to an OIDC
    # or Entra ID configuration, so each of those counts. A change that writes no
    # credential (the enabled flags, the allowed domains) keeps it: the caller
    # applies such a setting from `stored`.
    #
    # @param domain_id [String] CustomDomain identifier (objid)
    # @param used [Onetime::CustomDomain::SsoConfig, nil] the copy the sign-in
    #   ran with; nil, or a copy of another domain, is refused
    # @param stored [Onetime::CustomDomain::SsoConfig, nil] the record as it
    #   is stored now, when the caller needs it as well
    # @return [Symbol, nil] a reason of tenant_sso_unavailable_reason, or
    #   :sso_config_changed
    def sign_in_refusal_reason(domain_id, used:, stored: find_by_domain_id(domain_id))
      return :no_sso_config if stored.nil?

      # No custom_domain: here, so that its verification is read again too.
      unavailable = tenant_sso_unavailable_reason(domain_id, sso_config: stored)
      return unavailable if unavailable
      return :sso_config_changed unless used&.domain_id == domain_id
      return :sso_config_changed unless used.credential_fingerprint == stored.credential_fingerprint

      nil
    end

    # Whether ANY SSO sign-in path is offered on a CUSTOM DOMAIN host —
    # the domain's own credentials, or the operator's platform providers
    # when tenants are allowed to fall back to them.
    #
    # Wider than tenant_sso_available_for? by exactly the platform-fallback
    # arm, and that is the point: it answers the question
    # ConfigSerializer#build_sso_config answers for the rendered page
    # ("will this host show SSO buttons?"), so the `restrict_to` SSO pin —
    # display (ConfigSerializer#effective_global_restrict_to) and runtime
    # (Auth::RestrictTo.global_restrict_to) — can be computed from ONE
    # predicate on both sides.
    #
    # Why the pin converges HERE rather than on the narrower tenant ladder
    # (ADR-034#restrict-to-is-an-access-control-not-a-display-preference,
    # #4139): with allow_platform_fallback_for_tenants? on and
    # no tenant SsoConfig, the page renders platform SSO buttons and
    # nothing else — password/email default OFF on custom domains — while
    # the narrower predicate left the gate unpinned and therefore MORE
    # permissive than the page, accepting crafted password POSTs on a host
    # that offers only SSO. Converging on the display's answer is the
    # narrowing direction and locks out nobody: the methods it restricts
    # away are ones that host never offered.
    #
    # The masthead link gate deliberately keeps the NARROW predicate (a
    # branded front door advertises what the domain owner opted into, not
    # an operator fallback) — that asymmetry is unchanged.
    #
    # No fallback arm for a domain whose tenant SSO waits only on
    # verification (SigninConfig.tenant_sso_awaiting_verification?,
    # #4579): the omniauth hook refuses every SSO route on that host with
    # sso_domain_unverified, platform providers included, so offering
    # them here would advertise buttons the runtime refuses.
    #
    # @param domain_id [String, nil] CustomDomain identifier (objid)
    # @return [Boolean] true if the host offers some SSO sign-in path
    def sso_available_for_tenant_host?(domain_id)
      return true if domain_id && tenant_sso_available_for?(domain_id)
      return false unless Onetime.auth_config.allow_platform_fallback_for_tenants? && Onetime.auth_config.sso_enabled?
      return false unless Onetime::CustomDomain::SigninConfig.global_auth_enabled
      return false if domain_id && Onetime::CustomDomain::SigninConfig.tenant_sso_awaiting_verification?(domain_id)

      Onetime.auth_config.sso_providers.any? do |provider|
        route_name = provider['route_name'].to_s
        !route_name.empty? && Onetime::SsoProvider::Registry.platform_route_available_on_host?(
          route_name, platform_host: false
        )
      end
    end

    # Check if a domain has SSO configured.
    #
    # @param domain_id [String] CustomDomain identifier
    # @return [Boolean] true if SSO config exists
    def exists_for_domain?(domain_id)
      return false if domain_id.to_s.empty?

      exists?(domain_id)
    end

    # Queues the deletion of a domain's config and of its sign-in outcome in
    # the MULTI the caller has open (CustomDomain::IdentityGuard
    # #start_new_ownership). Outside of one the commands run one by one: use
    # remove_for_domain! there.
    #
    # Deletes whatever is stored at EXEC, a config saved after the caller's
    # last read included.
    #
    # @param domain_id [String] CustomDomain identifier
    # @return [void]
    def queue_removal(domain_id)
      config = new(domain_id: domain_id)
      config.dbclient.del(config.dbkey)
      instances.remove(domain_id)
      outcome = Onetime::CustomDomain::SsoSigninOutcome.new(domain_id: domain_id)
      outcome.dbclient.del(outcome.dbkey)
      nil
    end

    # Create a new SSO config for a domain.
    #
    # @param domain_id [String] CustomDomain identifier
    # @param attrs [Hash] Configuration attributes
    # @return [CustomDomain::SsoConfig] The created config
    # @raise [Onetime::Problem] if config already exists or validation fails
    def create!(domain_id:, **attrs)
      raise Onetime::Problem, 'domain_id is required' if domain_id.to_s.empty?

      exists_message = 'SSO config already exists for this domain'
      refuse_existing_config!(domain_id, exists_message)

      config = new(domain_id: domain_id, outcome_generation: SecureRandom.uuid)

      # Set simple fields
      config.provider_type    = attrs[:provider_type] if attrs.key?(:provider_type)
      config.display_name     = attrs[:display_name] if attrs.key?(:display_name)
      config.tenant_id        = attrs[:tenant_id] if attrs.key?(:tenant_id)
      config.issuer           = attrs[:issuer] if attrs.key?(:issuer)
      if attrs.key?(:token_endpoint_auth_method)
        config.token_endpoint_auth_method = attrs[:token_endpoint_auth_method]
      end
      config.enabled          = attrs[:enabled].to_s if attrs.key?(:enabled)
      config.enforce_sso_only = attrs[:enforce_sso_only].to_s if attrs.key?(:enforce_sso_only)
      config.grant_org_scope  = attrs[:grant_org_scope].to_s if attrs.key?(:grant_org_scope)
      if attrs.key?(:require_verified_email_domain)
        config.require_verified_email_domain = attrs[:require_verified_email_domain].to_s
      end

      # Set encrypted fields. BEFORE save is correct: Familia's AAD is
      # built from the class name, field name, identifier and the
      # aad_fields VALUES (encrypted_field_type.rb build_aad) — domain_id
      # is assigned by `new` above, and nothing in the AAD depends on
      # whether the record exists yet. The opposite ordering in
      # MailerConfig.create! (set after save, with a comment about
      # record.exists?) describes an older Familia; both orderings
      # round-trip on Familia 2.12. Pinned against the real datastore in
      # try/unit/models/custom_domain/sso_config_saml_try.rb — RE-VERIFY on
      # a Familia bump.
      config.client_id     = attrs[:client_id] if attrs.key?(:client_id)
      config.client_secret = attrs[:client_secret] if attrs.key?(:client_secret)
      SAML_FIELDS.each do |name|
        config.public_send(:"#{name}=", attrs[name]) if attrs.key?(name)
      end

      config.name_id_format   = attrs[:name_id_format] if attrs.key?(:name_id_format)
      config.callback_origins = attrs[:callback_origins] if attrs.key?(:callback_origins)
      config.idp_metadata_url = attrs[:idp_metadata_url] if attrs.key?(:idp_metadata_url)

      # Set allowed domains
      config.allowed_domains = attrs[:allowed_domains] if attrs.key?(:allowed_domains)

      # Initialize timestamps
      now            = Familia.now.to_i
      config.created = now
      config.updated = now

      unless config.valid?
        raise Onetime::Problem, config.validation_errors.join('; ')
      end

      # Save using Horreum's built-in method
      save_new_config!(config, exists_message)

      config
    end

    # List all domain SSO configs.
    #
    # @return [Array<CustomDomain::SsoConfig>] All configs (newest first)
    def all
      instances.revrangeraw(0, -1).filter_map { |identifier| load(identifier) }
    end

    # Count of domains with SSO configured.
    #
    # @return [Integer] Number of SSO configs
    def count
      instances.size
    end
  end

  private

  def strategy_name
    domain = custom_domain
    raise Onetime::RecordNotFound, "CustomDomain #{domain_id} not found" unless domain

    domain.extid
  end

  # client_auth_method is ALWAYS present, nil included (same reason as
  # uid_attribute in build_saml_options): tenant options are merged over
  # the platform-registered strategy key by key
  # (OmniAuthTenant.merge_strategy_options), so an omitted key would let a
  # platform OIDC_CLIENT_AUTH_METHOD decide how THIS tenant's secret is
  # sent. nil is the gem default (:basic). Pinned in
  # omniauth_tenant_helpers_spec.
  def build_oidc_options
    {
      strategy: :openid_connect,
      name: strategy_name,
      scope: [:openid, :email, :profile],
      response_type: :code,
      issuer: issuer,
      discovery: true,
      pkce: true,
      client_options: {
        identifier: client_id&.reveal { it },
        secret: client_secret&.reveal { it },
      },
      client_auth_method: oidc_client_auth_method,
    }
  end

  # The strategy option for the stored token_endpoint_auth_method (nil when
  # blank or whitespace). Raises on a value outside
  # TOKEN_ENDPOINT_AUTH_METHODS — validation_errors refuses those at save
  # time, so this only fires for a record written around the model.
  #
  # @return [Symbol, nil]
  def oidc_client_auth_method
    Onetime::SsoProvider::Oidc.client_auth_method_for(token_endpoint_auth_method)
  rescue ArgumentError => ex
    raise Onetime::Problem, "SSO config for domain #{domain_id}: #{ex.message}"
  end

  # Same transport as the platform registration (Onetime::SsoProvider::Entra,
  # #4764): the secret goes in the token request body, never in a Basic
  # header that oauth2 encodes without form-escaping. The tenant hook
  # merges client_options key by key (OmniAuthTenant.merge_strategy_options),
  # so this key reaches the strategy alongside the Entra URLs it sets itself.
  #
  # RAISES Onetime::Problem when tenant_id is not a UUID. The strategy puts
  # it into the path of the authorize and token URLs as it is, and skips the
  # issuer check for 'common' and 'adfs'. validation_errors refuses such a
  # value at save time, so this fires for a record saved before that rule;
  # the tenant hook turns it into a refusal (sso_config_unusable), as for SAML.
  def build_entra_id_options
    unless Onetime::SsoProvider::Entra.tenant_id?(tenant_id)
      raise Onetime::Problem, "Entra ID SSO config for domain #{domain_id} is unusable: tenant_id is not a valid UUID"
    end

    {
      strategy: :entra_id,
      name: strategy_name,
      client_id: client_id&.reveal { it },
      client_secret: client_secret&.reveal { it },
      tenant_id: tenant_id,
      scope: 'openid profile email',
      client_options: { auth_scheme: :request_body },
    }
  end

  # The tenant's IdP trio + the SAME hardened options the platform
  # definition registers with. Onetime::SsoProvider::Saml.strategy_options_for
  # is the single builder for both surfaces — the security hash is not
  # restated here, and must never be.
  #
  # RAISES Onetime::Problem when the trio is unreadable or unusable (blank
  # field, non-https URL, unparseable / multi-block / EXPIRED certificate).
  # A SAML strategy without a proven trust anchor must not run, and
  # ruby-saml answers a blank EntityID by SKIPPING issuer validation, so
  # there is no "inject what we have" fallback. The OmniAuth tenant hook
  # rescues this into a refusal (omniauth_tenant.rb
  # inject_tenant_credentials).
  #
  # What is deliberately NOT in this hash:
  #   - sp_entity_id / assertion_consumer_service_url. They are derived
  #     per request from strategy.full_host by the tenant hook: one record
  #     can be reached through more than one public host shape, and the
  #     model has no request.
  #   - :issuer. In ruby-saml `issuer` is a deprecated alias for OUR SP
  #     EntityID (settings.rb:121-122) and resolve_issuer's precedence #1
  #     reads strategy option :issuer — see lib/onetime/sso_provider/saml.rb.
  #   - any fingerprint option (see the field declarations).
  #
  # uid_attribute is set to nil EXPLICITLY rather than omitted. Tenant
  # options are merged over the platform-registered strategy's options
  # (merge_strategy_options), so an omitted key would let a platform
  # SAML_UID_ATTRIBUTE leak into every tenant's login and change which
  # value their identities are keyed on. Tenants have no uid_attribute
  # setting: the uid is the NameID, and a transient NameID is refused —
  # as a POLICY at save time (name_id_format_problem with no uid
  # attribute, in #saml_validation_errors and the API), and here for a
  # record that predates that rule (strategy_options_for raises).
  def build_saml_options
    trio = begin
      policy_format = saml_name_id_format
      saml_trio
    rescue StandardError => ex
      # Class name only: a decryption error message is not ours to vouch for.
      raise Onetime::Problem, "SAML SSO config for domain #{domain_id} is unreadable (#{ex.class.name})"
    end

    options = begin
      Onetime::SsoProvider::Saml.strategy_options_for(**trio, name_id_format: policy_format)
    rescue ArgumentError => ex
      # The builder's messages are fixed strings naming the field (plus a
      # certificate expiry date); they never carry field content.
      raise Onetime::Problem, "SAML SSO config for domain #{domain_id} is unusable: #{ex.message}"
    end

    options.merge(strategy: :request_bound_saml, name: strategy_name, uid_attribute: nil)
  end

  # Model-level invariants for the SAML trio: each field present,
  # readable and STRUCTURALLY valid. The validators are the platform
  # definition's own (Onetime::SsoProvider::Saml), so the two surfaces
  # cannot disagree about what a usable trio looks like.
  #
  # The trio checks run with stored: true (Saml's "A SAVED RECORD IS CHECKED
  # FOR STRUCTURE ONLY"): a certificate's validity window and key type, and
  # an EntityID template placeholder, are not invariants here. A
  # certificate expires without anyone writing to the record, the other two
  # rules are newer than some saved records, and the API re-validates the
  # whole record on every PATCH, so any of them here would make such a
  # config impossible to disable or edit. They are enforced where a value is
  # accepted (API write path, metadata preview) and where it is used
  # (#build_saml_options, and ruby-saml's check_idp_cert_expiration at
  # login).
  #
  # The SSO URL gets no SSRF host check anywhere (the server never fetches
  # it; see DomainsAPI::Logic::SsoConfig::SamlFields); this method does no
  # I/O.
  #
  # The optional idp_metadata_url is checked the same way, structurally and
  # only when present: the server DOES fetch it, so the API write path adds
  # the SSRF host check, but that resolves DNS and does not belong in a
  # model invariant. An unreadable value is reported like a trio field.
  def saml_validation_errors
    saml = Onetime::SsoProvider::Saml

    policy_errors = begin
      origins = callback_origins
      [
        saml.name_id_format_problem(saml_name_id_format),
        saml.callback_origins_problem(origins),
        self.class.list_length_problem(:callback_origins, origins),
      ].compact
    rescue StandardError
      ['SAML policy cannot be read (re-enter the value)']
    end

    trio_errors = SAML_FIELDS.filter_map do |name|
      value = begin
        reveal_saml_field(name)
      rescue StandardError
        next "#{name} cannot be read (re-enter the value)"
      end
      next "#{name} is required for SAML provider" if value.strip.empty?

      too_long = self.class.length_problem(name, value) if FIELD_MAX_BYTES.key?(name)
      next too_long if too_long

      case name
      when :idp_sso_service_url then saml.sso_url_problem(value)
      when :idp_entity_id       then saml.entity_id_problem(value, stored: true)
      when :idp_cert            then saml.cert_problem(value, stored: true)
      end
    end

    policy_errors + trio_errors + idp_metadata_url_errors
  end
end
