# apps/api/domains/logic/sso_config/patch_sso_config.rb
#
# frozen_string_literal: true

require 'onetime/models/custom_domain/sso_config'
require_relative 'base'
require_relative 'serializers'
require_relative 'change_logger'
require_relative 'ssrf_protection'
require_relative 'saml_fields'

module DomainsAPI
  module Logic
    module SsoConfig
      # PATCH Domain SSO Configuration (partial update)
      #
      # @api Partially updates the SSO configuration for a custom domain.
      #   Uses PATCH semantics: only provided fields are updated, empty values
      #   preserve existing data.
      #   Requires the requesting user to be an organization owner with manage_sso.
      #
      # Request body:
      # - provider_type: Required for create, optional for update (uses existing if empty)
      # - client_id: Required for create, optional for update (uses existing if
      #   empty). Not used by saml (no client credential).
      # - client_secret: Required for create (except OIDC public clients and
      #   saml), optional for update (preserves existing if empty). Switching to
      #   entra_id requires a secret — from the request or already stored. A
      #   stored secret that cannot be decrypted (GET names it in
      #   unreadable_fields) must be replaced before ordinary edits are accepted,
      #   oidc included. A flag-only disable preserves unreadable ciphertext.
      # - idp_sso_service_url, idp_entity_id, idp_cert: Required for saml on
      #   create (#4450; see SamlFields); each preserves its existing value if
      #   empty. idp_cert_fingerprint (and its ruby-saml siblings) is refused
      #   for every provider type.
      # - idp_metadata_url: Optional, saml only. Omitted keeps the stored
      #   value; present and blank ("" or null) clears it; a new value must
      #   be a public https URL (see SamlFields#validate_idp_metadata_url!).
      #   Cleared on a switch to any other provider type.
      # - tenant_id: A UUID. Required for entra_id provider on create (preserves existing if empty)
      # - issuer: Required for oidc provider on create (preserves existing if empty)
      # - display_name: Optional. Human-readable name (preserves existing if empty)
      # - allowed_domains: Optional. Array of allowed email domains (preserves existing if omitted)
      # - enabled: Optional. Boolean to enable/disable SSO (default: false, preserves existing if omitted)
      #
      # Response includes the updated config with masked client_secret_masked.
      #
      class PatchSsoConfig < Base
        include Serializers
        include ChangeLogger
        include SsrfProtection
        include SamlFields

        VALID_PROVIDER_TYPES = Onetime::CustomDomain::SsoConfig::PROVIDER_TYPES.freeze

        attr_reader :sso_config, :existing_config

        def process_params
          @domain_id                = sanitize_identifier(params['extid'])
          @provider_type            = sanitize_plain_text(params['provider_type'])
          @display_name             = sanitize_plain_text(params['display_name'])
          @client_id                = params['client_id'].to_s.strip
          @client_secret            = params['client_secret'].to_s.strip
          @tenant_id                = sanitize_plain_text(params['tenant_id'])
          @issuer                   = sanitize_url(params['issuer'])
          process_saml_params

          # Key presence, not value: a blank clears the method back to the gem
          # default, unlike issuer where blank means "keep stored" (#4764).
          @token_endpoint_auth_method_provided = params.key?('token_endpoint_auth_method')
          @token_endpoint_auth_method          = normalize_token_endpoint_auth_method(params['token_endpoint_auth_method'])

          # Track whether allowed_domains was explicitly provided (for PATCH semantics)
          @allowed_domains_provided = params.key?('allowed_domains')
          @allowed_domains          = parse_allowed_domains(params['allowed_domains'])

          # Track whether enabled was explicitly provided (for PATCH semantics)
          @enabled_provided = !params['enabled'].nil?
          @enabled          = parse_boolean(params['enabled'])

          # Track whether enforce_sso_only was explicitly provided (for PATCH semantics)
          @enforce_sso_only_provided = !params['enforce_sso_only'].nil?
          @enforce_sso_only          = parse_boolean(params['enforce_sso_only'])

          # Track whether grant_org_scope was explicitly provided (for PATCH semantics)
          @grant_org_scope_provided = !params['grant_org_scope'].nil?
          @grant_org_scope          = parse_boolean(params['grant_org_scope'])

          # Track whether require_verified_email_domain was explicitly provided
          # (for PATCH semantics): an absent key keeps the stored setting.
          @require_verified_email_domain_provided = !params['require_verified_email_domain'].nil?
          @require_verified_email_domain          = parse_boolean(params['require_verified_email_domain'])
        end

        def raise_concerns
          # Require authenticated user
          raise_form_error('Authentication required', field: :user_id, error_type: :authentication_required) if cust.anonymous?

          # Validate domain_id parameter
          raise_form_error('Domain ID required', field: :domain_id, error_type: :missing) if @domain_id.to_s.empty?

          # Load domain and organization, verify ownership and entitlement
          authorize_domain_sso!(@domain_id)
          refuse_domain_scoped_sso_change!

          # Check if config already exists
          @existing_config = Onetime::CustomDomain::SsoConfig.find_by_domain_id(@custom_domain.identifier)

          validate_against_stored_config
        end

        def process
          OT.ld "[PatchSsoConfig] Patching SSO config for domain #{@domain_id} by user #{cust.extid}"

          if @existing_config
            # Audit from the state this write replaced, not from the config
            # raise_concerns loaded (see update_existing_config)
            previous    = update_existing_config
            was_enabled = previous[:was_enabled]
            log_name_id_format_change_if_rekeyed(previous[:name_id_format], was_enabled)
            log_sso_change_event(
              event: :domain_sso_config_updated,
              domain: @custom_domain,
              org: @organization,
              actor: cust,
              provider_type: @provider_type,
              changes: previous[:changes],
            )
          else
            was_enabled = nil
            guarded_config_write { create_new_config }
            log_sso_change_event(
              event: :domain_sso_config_created,
              domain: @custom_domain,
              org: @organization,
              actor: cust,
              provider_type: @provider_type,
            )
          end

          # Log enabled state change if it occurred
          # Use actual state after update (which may be unchanged if enabled wasn't provided)
          current_enabled = @sso_config.enabled?
          log_enabled_state_change(was_enabled, current_enabled)

          success_data
        end

        def success_data
          {
            user_id: cust.extid,
            record: serialize_sso_config(@sso_config, viewer: membership_in(@organization)),
          }
        end

        def form_fields
          {
            domain_id: @domain_id,
            provider_type: @provider_type,
            display_name: @display_name,
            tenant_id: @tenant_id,
            issuer: @issuer,
            token_endpoint_auth_method: @token_endpoint_auth_method,
            idp_sso_service_url: @idp_sso_service_url,
            idp_entity_id: @idp_entity_id,
            idp_metadata_url: @idp_metadata_url,
            allowed_domains: @allowed_domains,
            enabled: @enabled,
            enforce_sso_only: @enforce_sso_only,
            grant_org_scope: @grant_org_scope,
            require_verified_email_domain: @require_verified_email_domain,
          }
        end

        private

        # The checks that read the stored record. update_existing_config runs
        # them again on the record it re-reads under WATCH, which is the one
        # the write applies to.
        def validate_against_stored_config
          # Validate provider_type
          validate_provider_type

          # Decided before the saml switch check below, which exempts exactly
          # this request shape.
          @disable_only = disable_only_request?

          # A saml config cannot be introduced or edited while the
          # install-wide switch is off (#4604; see SamlFields). The
          # effective provider_type covers both a switch to saml and an edit
          # of a stored saml record; a disable-only PATCH on that record is
          # the tenant's own way of switching it off and stays accepted.
          reject_saml_disabled! if @provider_type == 'saml' && !@disable_only

          # Never accepted, whatever the provider type (see SamlFields)
          reject_forbidden_saml_params!

          # The flags the persisted result will carry (PATCH semantics: the
          # parsed request value when the key is present and non-null, else
          # the stored one). apply_patch writes exactly these.
          @effective_enabled = @enabled_provided ? @enabled : @existing_config&.enabled?
          effective_enforce  = @enforce_sso_only_provided ? @enforce_sso_only : @existing_config&.enforce_sso_only?

          unless @disable_only
            validate_field_lengths!
            validate_client_credentials
            validate_provider_specific_fields
          end

          # Validate enforce_sso_only requires enabled (using effective values for PATCH semantics)
          validate_enforce_sso_requires_enabled(@effective_enabled, effective_enforce)
        end

        # Recovery is existing-record, literal-false, flag-only; metadata is not an edit.
        # Enforcement must be explicitly cleared if set. Never rewrite encrypted fields.
        def disable_only_request?
          @existing_config && params['enabled'].equal?(false) &&
            (!params.key?('enforce_sso_only') || params['enforce_sso_only'].equal?(false)) &&
            (params.keys - %w[enabled enforce_sso_only extid shrimp]).empty?
        end

        # Validates and resolves provider_type with PATCH semantics.
        #
        # For new configs: provider_type is required
        # For updates: falls back to existing config value when not provided
        def validate_provider_type
          from_request = !@provider_type.to_s.empty?

          unless from_request
            if @existing_config
              @provider_type = @existing_config.provider_type
            else
              raise_form_error('Provider type is required', field: :provider_type, error_type: :missing)
            end
          end

          return if VALID_PROVIDER_TYPES.include?(@provider_type)

          if from_request
            raise_form_error(
              "Invalid provider type. Must be one of: #{VALID_PROVIDER_TYPES.join(', ')}",
              field: :provider_type,
              error_type: :invalid,
            )
          end

          # The invalid type came from the stored record, not the request:
          # pre-#3902 legacy data (google/github). Still fail closed — even a
          # bare `{enabled: false}` PATCH cannot resurrect a record the model
          # no longer accepts — but blame the record, not a field the caller
          # never sent. DELETE and full PUT remain the escape hatches.
          raise_form_error(
            "This configuration uses provider type '#{@provider_type}', which is no longer supported. " \
            "Delete it, or replace it with a full update (PUT) using one of: #{VALID_PROVIDER_TYPES.join(', ')}",
            field: :provider_type,
            error_type: :invalid,
          )
        end

        # Validates and resolves client credentials with PATCH semantics.
        #
        # For new configs: client_id and client_secret are required
        # For updates: falls back to existing values when not provided
        def validate_client_credentials
          # SAML has no client credential (#4450); apply_patch
          # clears any stored one on a switch to saml.
          return unless Onetime::CustomDomain::SsoConfig.client_credentials?(@provider_type)

          if @client_id.to_s.empty?
            # A record switching AWAY from saml has no stored client_id to
            # fall back on; name the field instead of letting the model's
            # catch-all report it after the fact.
            if @existing_config && stored_credential(:client_id) == :present
              @client_id = @existing_config.client_id
            else
              raise_form_error('Client ID is required', field: :client_id, error_type: :missing)
            end
          end

          return unless @client_secret.to_s.empty?

          # An omitted secret on update falls back to the stored one — so a
          # provider switch from a secretless OIDC config to entra_id has
          # nothing to fall back to and must supply a secret, or token
          # exchange fails at the IdP. OIDC supports public clients (PKCE)
          # without one, but that exemption covers an ABSENT secret only: a
          # stored secret that will not decrypt (the one GET names in
          # unreadable_fields) is corrupt ciphertext, and preserving it would
          # report success on a record whose strategy cannot be built. Fail
          # closed for every provider type until it is replaced.
          stored = @existing_config ? stored_credential(:client_secret) : :absent
          return if stored == :present
          return if stored == :absent && @provider_type == 'oidc'

          raise_form_error('Client secret is required', field: :client_secret, error_type: :missing)
        end

        # State of one stored client credential, as the GET serializer sees
        # it (Serializers#reveal_field): :absent (unset / empty), :present, or
        # :unreadable (a value exists but cannot be decrypted — never to be
        # carried forward as if it were set).
        #
        # @param name [Symbol] :client_id or :client_secret
        # @return [Symbol]
        def stored_credential(name)
          unreadable = []
          value      = reveal_field(@existing_config, name, unreadable)
          return :unreadable if unreadable.any?

          value.to_s.empty? ? :absent : :present
        end

        def validate_provider_specific_fields
          case @provider_type
          when 'oidc'
            # For PATCH: require issuer if creating new config or if existing config has no issuer
            stored_issuer  = @existing_config&.issuer.to_s
            missing_issuer = @issuer.to_s.empty? && stored_issuer.empty?
            if missing_issuer
              raise_form_error('Issuer URL is required for OIDC provider', field: :issuer, error_type: :missing)
            end

            # SSRF prevention: validate issuer URL host is not internal/private.
            # Runs on a submitted issuer, and on the STORED one when the
            # record is switching into oidc: only an oidc record's issuer was
            # validated at save time, so a value left dormant on a saml /
            # entra_id record (pre-#4450 create path) must not go live
            # unchecked. An oidc-to-oidc PATCH that omits issuer keeps the
            # already-validated value without re-resolving it.
            switching_to_oidc = !@existing_config.nil? && @existing_config.provider_type != 'oidc'
            effective_issuer  = @issuer.to_s.empty? ? stored_issuer : @issuer
            if (!@issuer.to_s.empty? || switching_to_oidc) && !valid_issuer_host?(effective_issuer)
              raise_form_error(
                'Issuer URL must be a valid HTTPS URL pointing to a public host',
                field: :issuer,
                error_type: :invalid,
              )
            end

            validate_token_endpoint_auth_method!(@token_endpoint_auth_method) if @token_endpoint_auth_method_provided
          when 'entra_id'
            # The value the record ends up with: the submitted one, else the
            # stored one. A stored value is checked too, because it can be
            # older than the UUID rule or left on an oidc record, where
            # nothing checks it.
            effective_tenant_id = @tenant_id.to_s.empty? ? @existing_config&.tenant_id : @tenant_id
            validate_entra_tenant_id!(effective_tenant_id)
          when 'saml'
            # Each blank field falls back to the stored value — but only when
            # the stored record IS a saml record. On a switch to saml the
            # whole trio must arrive with the request.
            stored = @existing_config&.provider_type == 'saml' ? @existing_config : nil
            validate_saml_fields!(stored: stored, enabled: @effective_enabled)
            validate_idp_metadata_url!(stored: stored)
          end
        end

        # Mirrors PutSsoConfig#replacement_attributes: a saml record stores
        # NONE of the OAuth-family fields, however the request arrived. Only
        # the side the provider type uses was validated, and an unvalidated
        # issuer must not sit dormant on the record for a later provider_type
        # flip to make live (see validate_provider_specific_fields).
        def create_new_config
          @sso_config = Onetime::CustomDomain::SsoConfig.create!(
            domain_id: @custom_domain.identifier,
            provider_type: @provider_type,
            display_name: @display_name,
            **provider_attributes,
            allowed_domains: @allowed_domains,
            enabled: @enabled,
            enforce_sso_only: @enforce_sso_only,
            grant_org_scope: @grant_org_scope,
            require_verified_email_domain: @require_verified_email_domain,
          )
        end

        # Updates an existing SSO config with PATCH semantics.
        #
        # PATCH Semantics:
        # - Optional fields are preserved when omitted, allowing partial updates.
        # - A provider switch clears the outgoing provider's field (issuer for
        #   oidc, tenant_id for entra_id) unless the request supplies it,
        #   matching the end state a full PUT would produce.
        # - The SAML trio and the client credentials are mutually exclusive by
        #   provider type (#4450): a saml record never keeps client_id /
        #   client_secret / issuer / tenant_id, and a non-saml record never
        #   keeps the trio — whatever the request carried. Only the side the
        #   type uses was validated.
        #
        # allowed_domains behavior:
        # - When omitted: preserves existing domains (true PATCH semantics)
        # - When provided as []: explicitly clears all existing domains
        # - When provided with values: replaces with new values
        #
        # The record raise_concerns loaded can be stale by now, and writing it
        # back would revert fields a concurrent writer committed since.
        # update_for_domain! re-reads it under WATCH and retries when it
        # changes before the commit (GuardedConfigWrites). The request is
        # resolved and validated again against that record, and the audit
        # values come from it.
        #
        # @return [Hash] :changes, :was_enabled and :name_id_format of the
        #   record before this write
        def update_existing_config
          @sso_config, previous = guarded_config_write do
            Onetime::CustomDomain::SsoConfig.update_for_domain!(@custom_domain.identifier) do |stored|
              # raise_concerns filled some request values from the record it
              # loaded; start again from the request.
              process_params
              @existing_config = stored
              validate_against_stored_config
              state            = {
                changes: compute_sso_changes(stored, normalized_change_params),
                was_enabled: stored.enabled?,
                name_id_format: stored_name_id_format(stored),
              }
              apply_patch(stored)
              state
            end
          end
          previous
        end

        # @param config [Onetime::CustomDomain::SsoConfig] the stored record
        def apply_patch(config)
          if @disable_only
            config.enabled          = 'false'
            config.enforce_sso_only = 'false' if @enforce_sso_only_provided
            config.updated          = Familia.now.to_i
            # Credential validation cannot gate recovery.
            return
          end

          provider_switched = @provider_type != @existing_config.provider_type

          # PATCH semantics: only update fields that are provided (non-empty)
          config.provider_type    = @provider_type
          config.display_name     = @display_name unless @display_name.to_s.empty?
          config.client_id        = @client_id unless @provider_type == 'saml'
          config.tenant_id        = @tenant_id unless @tenant_id.to_s.empty?
          config.issuer           = @issuer unless @issuer.to_s.empty?
          config.enabled          = @enabled.to_s if @enabled_provided
          config.enforce_sso_only = @enforce_sso_only.to_s if @enforce_sso_only_provided
          config.grant_org_scope  = @grant_org_scope.to_s if @grant_org_scope_provided
          if @require_verified_email_domain_provided
            config.require_verified_email_domain = @require_verified_email_domain.to_s
          end

          # A provider switch clears the outgoing provider's field so the
          # record matches what a full PUT would produce — an entra_id record
          # must not carry a stale oidc issuer, nor an oidc record a stale
          # tenant_id. Request-supplied values are never discarded.
          if provider_switched
            config.issuer    = '' if @provider_type == 'entra_id' && @issuer.to_s.empty?
            config.tenant_id = '' if @provider_type == 'oidc' && @tenant_id.to_s.empty?
          end

          apply_token_endpoint_auth_method(config)

          # Only update client_secret if provided (preserves existing otherwise)
          config.client_secret = @client_secret unless @client_secret.to_s.empty?

          apply_saml_exclusivity(config, partial: !(provider_switched && @provider_type == 'saml'))

          # Only update allowed_domains if explicitly provided in the request.
          config.allowed_domains = @allowed_domains if @allowed_domains_provided

          # Update timestamp for partial update
          config.updated = Familia.now.to_i

          # Fail closed if the request validators above missed a field
          # combination: the model owns the invariants (SsoConfig#validation_errors)
          # and nothing invalid may be committed.
          errors = config.validation_errors
          raise_form_error(errors.join('; '), error_type: :invalid) if errors.any?
        end

        # token_endpoint_auth_method (#4764): key sent (even blank) sets it,
        # key absent keeps the stored value. Only oidc reads it, so any other
        # type clears it, whatever the request carried.
        def apply_token_endpoint_auth_method(config)
          return unless @token_endpoint_auth_method_provided || @provider_type != 'oidc'

          config.token_endpoint_auth_method = persisted_token_endpoint_auth_method
        end

        # The token_endpoint_auth_method value the record ends up with when
        # it is written: the normalized request value for oidc, '' for every
        # other provider type. Single source for the writer and the audit
        # input, so the two cannot drift.
        #
        # @return [String]
        def persisted_token_endpoint_auth_method
          @provider_type == 'oidc' ? @token_endpoint_auth_method : ''
        end

        # Input for compute_sso_changes: the SAFE_FIELDS values
        # apply_patch will actually write, keyed as the change
        # detector expects. The detector diffs only the keys it finds, so
        # this hash mirrors the write path's own conditions rather than
        # echoing the request:
        #
        # - provider_type is always written (resolved to the stored type when
        #   the request omits it, so that case diffs as unchanged).
        # - display_name, tenant_id and issuer are written when non-blank
        #   AFTER sanitizing. Auditing the raw value would log the padding
        #   and markup sanitize_plain_text strips, and an issuer that
        #   sanitize_url refuses (non-https) as a change the record never
        #   took.
        # - The three flags are written on key presence as the parsed boolean.
        # - allowed_domains is written on key presence, and the model setter
        #   normalizes what it stores (case, padding, blanks, duplicates, two
        #   forms of one IDN), so the audit value is the setter's own answer
        #   for the parsed list rather than the list as sent.
        # - token_endpoint_auth_method and the provider-switch clears come
        #   from implicit_write_values.
        #
        # SENSITIVE_FIELDS are logged as `changed: true` with no value, which
        # means "the request named this field", so those come through as the
        # request sent them. A disable-only PATCH writes just the two flags.
        #
        # @return [Hash{String => Object}]
        def normalized_change_params
          return disable_only_change_params if @disable_only

          values = SENSITIVE_FIELDS.each_with_object({}) do |field, hash|
            hash[field] = params[field] if params.key?(field)
          end

          values['provider_type']    = @provider_type
          values['display_name']     = @display_name unless @display_name.to_s.empty?
          values['tenant_id']        = @tenant_id unless @tenant_id.to_s.empty?
          values['issuer']           = @issuer unless @issuer.to_s.empty?
          values['enabled']          = @enabled if @enabled_provided
          values['enforce_sso_only'] = @enforce_sso_only if @enforce_sso_only_provided
          values['grant_org_scope']  = @grant_org_scope if @grant_org_scope_provided
          if @require_verified_email_domain_provided
            values['require_verified_email_domain'] = @require_verified_email_domain
          end
          if @allowed_domains_provided
            values['allowed_domains'] = Onetime::CustomDomain::SsoConfig.normalize_allowed_domains(@allowed_domains)
          end

          values.merge(implicit_write_values)
        end

        # The disable-only branch of apply_patch writes enabled
        # and, when the request carried it, enforce_sso_only, both false.
        #
        # @return [Hash{String => false}]
        def disable_only_change_params
          values                     = { 'enabled' => false }
          values['enforce_sso_only'] = false if @enforce_sso_only_provided
          values
        end

        # The SAFE_FIELDS values apply_patch will write that the
        # request did not name, keyed as the change detector expects. Mirrors
        # the write path exactly: the conditions here are the ones used by
        # apply_token_endpoint_auth_method, the provider-switch block, and
        # apply_saml_exclusivity (which blanks every OAuth field for saml).
        #
        # token_endpoint_auth_method is persisted normalized (stripped; see
        # persisted_token_endpoint_auth_method), so a whitespace-padded
        # resend of the stored method diffs as unchanged. A provider switch
        # blanks the outgoing provider's fields without the request naming
        # them (issuer on a move off oidc, tenant_id on a move off entra_id,
        # token_endpoint_auth_method on any move off oidc); without these the
        # log would show the provider changing while the fields it orphaned
        # silently vanished.
        #
        # @return [Hash{String => String}]
        def implicit_write_values
          values = {}

          if @token_endpoint_auth_method_provided || @provider_type != 'oidc'
            values['token_endpoint_auth_method'] = persisted_token_endpoint_auth_method
          end

          # saml blanks both OAuth fields on every write, request or not.
          if @provider_type == 'saml'
            return values.merge('issuer' => '', 'tenant_id' => '')
          end

          return values unless @existing_config && @provider_type != @existing_config.provider_type

          values['issuer']    = '' if @provider_type == 'entra_id' && @issuer.to_s.empty?
          values['tenant_id'] = '' if @provider_type == 'oidc' && @tenant_id.to_s.empty?
          values
        end

        # See the PATCH-semantics note on update_existing_config. Runs last so
        # it wins over the field-by-field assignments above.
        def apply_saml_exclusivity(config, partial: true)
          provider_attributes(partial: partial).each do |name, value|
            config.public_send(:"#{name}=", value)
          end
        end

        # Log enabled/disabled state change if it occurred.
        #
        # @param was_enabled [Boolean, nil] Previous enabled state (nil if new config)
        # @param is_enabled [Boolean] New enabled state
        def log_enabled_state_change(was_enabled, is_enabled)
          # Skip if no change (both false, or both true)
          return if was_enabled == is_enabled

          # Log when SSO is enabled (new config or was disabled)
          if is_enabled && (was_enabled.nil? || was_enabled == false)
            log_sso_change_event(
              event: :domain_sso_config_enabled,
              domain: @custom_domain,
              org: @organization,
              actor: cust,
              provider_type: @provider_type,
            )
          elsif was_enabled == true && !is_enabled
            log_sso_change_event(
              event: :domain_sso_config_disabled,
              domain: @custom_domain,
              org: @organization,
              actor: cust,
              provider_type: @provider_type,
            )
          end
        end
      end
    end
  end
end
