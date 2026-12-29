# apps/api/domains/logic/sso_config/serializers.rb
#
# frozen_string_literal: true

module DomainsAPI
  module Logic
    module SsoConfig
      # Shared serialization methods for Domain SSO config API responses.
      #
      # Provides consistent serialization across GET and PUT endpoints,
      # including proper field masking for sensitive credentials.
      #
      module Serializers
        # Serialize SSO config for API response with masked secrets.
        #
        # Field naming matches TypeScript schema contract:
        # - client_secret_masked (not client_secret)
        # - created_at/updated_at as Unix timestamps
        #
        # SAML (#4450). idp_sso_service_url / idp_entity_id / idp_cert are
        # returned in PLAINTEXT: none is a secret (an SSO URL, an EntityID and
        # a public certificate are what an IdP publishes). They are
        # encrypted_fields for integrity — bound to this domain through AAD —
        # which is why a value that will not decrypt must never be served as
        # a quiet null: a swapped or corrupted trust anchor is exactly what
        # the binding exists to catch. `unreadable_fields` names every
        # encrypted field whose reveal FAILED (as opposed to being unset), so
        # the UI can show an error state and demand the value be re-entered;
        # it is [] for a healthy record. It covers client_id / client_secret
        # too, which previously failed to null with only a log line.
        #
        # idp_metadata_url (the SAML IdP metadata URL the trio was imported
        # from) is served the same way: plaintext, an encrypted_field for
        # integrity, named in `unreadable_fields` when it will not decrypt.
        # null when unset (always, for a non-saml record).
        #
        # sp_entity_id / acs_url are read-only values for the admin to paste
        # into their IdP; null for non-saml records. See #saml_sp_identifiers.
        #
        # cert_expires_at / cert_expired describe the stored idp_cert's
        # validity window (ISO 8601 UTC / boolean). An expired certificate
        # stays advertised on the sign-in page — availability deliberately
        # ignores expiry (SsoConfig#idp_cert_not_after) — while every login
        # through it is refused as sso_config_unusable, so this is the one
        # place the admin learns WHY. null / false when there is no parseable
        # certificate (non-saml, unset, unreadable).
        #
        # @param config [Onetime::CustomDomain::SsoConfig] SSO config to serialize
        # @param viewer [Onetime::OrganizationMembership, nil] the caller's
        #   membership; a domain-scoped one limits the email domain proof to
        #   its own domains (see #email_domain_proof). nil for a colonel.
        # @return [Hash] Serialized config matching TypeScript schema
        def serialize_sso_config(config, viewer: nil)
          unreadable = []
          reveal     = ->(name) { reveal_field(config, name, unreadable) }
          sp         = saml_sp_identifiers(config)
          not_after  = config.idp_cert_not_after
          proof      = email_domain_proof(config, viewer: viewer)

          {
            domain_id: config.domain_id,
            provider_type: config.provider_type,
            display_name: config.display_name,
            enabled: config.enabled?,
            enforce_sso_only: config.enforce_sso_only?,
            grant_org_scope: config.grant_org_scope?,
            client_id: reveal.call(:client_id),
            client_secret_masked: mask_secret(config.client_secret, unreadable),
            tenant_id: config.tenant_id,
            issuer: config.issuer,
            token_endpoint_auth_method: token_endpoint_auth_method_or_nil(config),
            idp_sso_service_url: reveal.call(:idp_sso_service_url),
            idp_entity_id: reveal.call(:idp_entity_id),
            idp_cert: reveal.call(:idp_cert),
            idp_metadata_url: reveal.call(:idp_metadata_url).then { it.to_s.empty? ? nil : it },
            name_id_format: serialize_saml_policy(config, :name_id_format, unreadable) { config.saml_name_id_format },
            callback_origins: serialize_saml_policy(config, :callback_origins, unreadable) { config.callback_origins },
            sp_entity_id: sp[:sp_entity_id],
            acs_url: sp[:acs_url],
            cert_expires_at: not_after&.utc&.iso8601,
            cert_expired: !not_after.nil? && not_after <= Time.now,
            unreadable_fields: unreadable,
            allowed_domains: config.allowed_domains,
            require_verified_email_domain: config.require_verified_email_domain?,
            verified_email_domain_requirement: config.verified_email_domain_requirement&.to_s,
            verified_email_domains: proof[:verified_email_domains],
            unverified_allowed_domains: proof[:unverified_allowed_domains],
            requires_domain_filter: config.requires_domain_filter?,
            idp_controls_access: config.idp_controls_access?,
            last_sign_in: serialize_last_sign_in(config),
            created_at: config.created.to_i,
            updated_at: config.updated.to_i,
          }
        end

        # The organization's proven email namespaces and the allowlist entries
        # that lie outside every one of them (#4734, RISK-2026-10-10-01).
        #
        # Where the verified-email-domain rule is on for the domain
        # (`verified_email_domain_requirement` on the record: "install",
        # "domain", or null when it is off), tenant SSO creates an account
        # only for an address inside a custom domain whose ownership the
        # organization has proven, so an allowlist entry outside that set
        # creates no new accounts. With the rule off the two arrays are
        # still served and decide nothing; they show what turning the rule
        # on would admit. The proven set is
        # Organization#proven_email_domains_through: the config's own domain
        # plus the organization's verified domains, each counted only while
        # CustomDomain#ownership_proven?. The create-path gate applies the same
        # rule, but finds a domain through the domain name indexes, so it
        # refuses one that has no index entry
        # (Organization#verified_domains_covering).
        # Entries are judged by Organization#owns_email_domain? (A-label,
        # label boundary), so IDN spellings agree with the gate; the entry is
        # reported as stored.
        #
        # Read-only and advisory: both arrays are empty when the domain or its
        # organization cannot be loaded, except that without an organization
        # every allowlist entry is unverified. Never raises.
        #
        # The proven set names the organization's other custom domains. A
        # caller whose membership is scoped to one domain is shown only the
        # domains that membership can access, and the allowlist is judged
        # against that same subset, so an entry naming a sibling domain reads
        # as unverified to them and the list cannot be used to test whether a
        # name is one of the organization's domains.
        #
        # @param config [Onetime::CustomDomain::SsoConfig]
        # @param viewer [Onetime::OrganizationMembership, nil]
        # @return [Hash{Symbol => Array<String>}] :verified_email_domains sorted,
        #   :unverified_allowed_domains in allowlist order
        def email_domain_proof(config, viewer: nil)
          allowed      = Array(config.allowed_domains)
          domain       = config.custom_domain
          organization = domain&.primary_organization
          return { verified_email_domains: [], unverified_allowed_domains: allowed } if organization.nil?

          proven = organization.proven_email_domains_through(domain)
          proven = proven.select { |d| viewer.can_access_domain?(d) } if viewer&.domain_scoped?

          {
            verified_email_domains: proven.map { |d| d.display_domain.to_s }.reject(&:empty?).sort,
            unverified_allowed_domains: allowed.reject { |entry| organization.owns_email_domain?(entry, domains: proven) },
          }
        rescue StandardError => ex
          OT.lw '[SsoConfig::Serializers] Could not derive email domain proof for domain ' \
                "#{config.domain_id}: #{ex.class.name}"
          { verified_email_domains: [], unverified_allowed_domains: [] }
        end

        # The last tenant sign-in outcome recorded for the domain
        # (CustomDomain::SsoSigninOutcome#to_api_h): result, when, and for a
        # failure the stage and bounded code. nil when none is recorded or
        # the record cannot be read. Runtime state the hooks write, never part
        # of the configuration, so a save never changes it and a read never
        # writes it.
        def serialize_last_sign_in(config)
          Onetime::CustomDomain::SsoSigninOutcome.find_by_domain_id(config.domain_id, config: config)&.to_api_h
        rescue StandardError => ex
          OT.le "[SsoConfig::Serializers] last_sign_in unreadable for domain #{config.domain_id.to_s[0, 12]}: #{ex.class.name}"
          nil
        end

        # nil when unset or blank: the frontend contract is "nil = gem
        # default", never ''.
        def token_endpoint_auth_method_or_nil(config)
          value = config.token_endpoint_auth_method.to_s.strip
          value.empty? ? nil : value
        end

        def serialize_saml_policy(config, field, unreadable)
          return nil unless config.provider_type == 'saml'

          yield
        rescue StandardError
          unreadable << field.to_s
          nil
        end

        # Our SAML SP identifiers for this domain, as the tenant hook derives
        # them at login (Auth::Config::Hooks::OmniAuthTenant
        # .inject_saml_sp_identifiers — keep the path shapes in step):
        #
        #   acs_url      = <public origin>/auth/sso/<route>/callback
        #   sp_entity_id = <public origin>/auth/sso/<route>/metadata
        #
        # The hook has a request and uses strategy.full_host; this runs in the
        # API, usually on the canonical host, so the origin is composed from
        # the domain's display_domain and site.ssl. The two agree for a
        # verified custom domain served on the default port — the production
        # shape.
        #
        # Composed whether or not the domain is verified yet: these are the
        # values the admin registers at the IdP, and they go live once TXT
        # verification completes. Until then the tenant hook refuses SSO on
        # the domain (sso_domain_unverified, #4579) before any strategy runs,
        # so the IdP never receives a different value — Auth::PublicHost
        # roots tenant auth URLs on a verified domain only (#4517). The
        # settings form labels them as not live yet; hiding them would leave
        # the admin nothing to register ahead of verification, and would
        # blank the values a working domain registered if its verification
        # lapses.
        #
        # Both nil for a non-saml record, or when the domain cannot be loaded
        # or has no display_domain.
        #
        # @return [Hash{Symbol => String, nil}]
        def saml_sp_identifiers(config)
          blank = { sp_entity_id: nil, acs_url: nil }
          return blank unless config.provider_type == 'saml'

          host = config.custom_domain&.display_domain.to_s.strip
          return blank if host.empty?

          scheme = OT.conf.get('site.ssl') == false ? 'http' : 'https'
          base   = "#{scheme}://#{host}/auth/sso/#{config.platform_route_name}"

          { sp_entity_id: "#{base}/metadata", acs_url: "#{base}/callback" }
        rescue StandardError => ex
          OT.lw "[SsoConfig::Serializers] Could not derive SAML SP identifiers: #{ex.class.name}"
          blank
        end

        # Reveal one encrypted field, recording a FAILURE in `unreadable`.
        #
        # nil means "unset" only when `unreadable` does not name the field.
        # The log line carries scalars only — field name, domain id, exception
        # class (a decryption error message is not ours to vouch for).
        #
        # @param config [Onetime::CustomDomain::SsoConfig]
        # @param name [Symbol] encrypted field name
        # @param unreadable [Array<String>] collector, mutated
        # @return [String, nil] Plaintext value or nil
        def reveal_field(config, name, unreadable)
          concealed = config.public_send(name)
          return nil if concealed.nil?

          concealed.reveal { it }
        rescue StandardError => ex
          unreadable << name.to_s
          OT.lw "[SsoConfig::Serializers] Failed to reveal encrypted field #{name} " \
                "for domain #{config.domain_id}: #{ex.class.name}"
          nil
        end

        # Mask a secret value, showing only last 4 characters.
        #
        # Logs warnings for decryption failures to aid debugging.
        #
        # @param concealed [Familia::ConcealedString, nil] Encrypted secret
        # @param unreadable [Array<String>, nil] collector for a reveal failure
        # @return [String, nil] Masked secret (e.g., "••••••••abcd") or nil
        def mask_secret(concealed, unreadable = nil)
          return nil if concealed.nil?

          plaintext = concealed.reveal { it }
          return nil if plaintext.nil? || plaintext.empty?

          if plaintext.length <= 4
            '••••••••'
          else
            '••••••••' + plaintext[-4..]
          end
        rescue StandardError => ex
          unreadable&.push('client_secret')
          OT.lw "[SsoConfig::Serializers] Failed to mask secret: #{ex.class.name}"
          nil
        end
      end
    end
  end
end
