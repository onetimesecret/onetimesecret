# lib/onetime/incoming/recipient_resolver.rb
#
# frozen_string_literal: true

require_relative '../models/custom_domain/incoming_config'
require_relative '../secret_lifetime_policy'
require_relative '../secret_sharing_policy'

module Onetime
  module Incoming
    # Domain-aware recipient resolution for incoming secrets.
    #
    # Enforces the "no fallback" rule: canonical domains use global
    # boot-time recipients; custom domains use per-domain Redis config.
    # The two systems never intermix.
    #
    # @example Canonical domain
    #   resolver = RecipientResolver.new(domain_strategy: :canonical)
    #   resolver.enabled?           # => true (if enabled with boot-time recipients)
    #   resolver.public_recipients  # => global boot-time list
    #
    # @example Custom domain
    #   resolver = RecipientResolver.new(domain_strategy: :custom, display_domain: "secrets.acme.com")
    #   resolver.enabled?           # => true (if domain has recipients configured)
    #   resolver.public_recipients  # => per-domain hashed list
    #
    class RecipientResolver
      def initialize(domain_strategy:, display_domain: nil, lookup: nil)
        @domain_strategy = domain_strategy&.to_sym
        @display_domain  = display_domain
        @lookup          = lookup
      end

      # Check if incoming secrets are enabled for this domain context
      #
      # Canonical domains require the feature flag and at least one recipient
      # retained by SetupIncomingRecipients after mailbox validation.
      #
      # For custom domains:
      # - Uses IncomingConfig.ready? (enabled toggle AND at least one
      #   recipient). Absence of an IncomingConfig record means not enabled.
      #   An enabled config with zero recipients has nowhere to deliver, so
      #   it reports disabled here rather than serving an unsubmittable form
      #   (GET /api/incoming/config consumers render their disabled state).
      # - Verifies site_secret is configured (without it, recipient hashes cannot be computed).
      #
      # @return [Boolean]
      def enabled?
        case @domain_strategy
        when :canonical, nil
          OT.conf.get('features.incoming.enabled', false) && OT.incoming_public_recipients.any?
        when :custom
          is_enabled = incoming_config&.ready? || false

          return false unless is_enabled

          # Fail closed if site_secret is missing - can't compute hashes
          if site_secret.nil? || site_secret.to_s.strip.empty?
            OT.lw "[RecipientResolver] site_secret missing but custom domain #{@display_domain} has incoming enabled"
            return false
          end

          true
        else
          false
        end
      end

      # Returns hashed recipients list for frontend display.
      #
      # Custom domains delegate to IncomingConfig#public_recipients, which
      # returns string-keyed hashes ({ 'digest' => ..., 'display_name' => ... })
      # matching the canonical-domain shape from SetupIncomingRecipients.
      #
      # @return [Array<Hash>] Array of { 'digest' => ..., 'display_name' => ... }
      def public_recipients
        case @domain_strategy
        when :canonical, nil
          OT.incoming_public_recipients # Global boot-time hashed list
        when :custom
          return [] if site_secret.nil? || site_secret.to_s.strip.empty?

          incoming_config&.public_recipients || []
        else
          []
        end
      rescue OT::Problem
        # IncomingConfig#public_recipients raises if site.secret is missing.
        # Treat as fail-closed (empty list) for callers that don't already
        # guard via enabled?.
        []
      end

      # Look up email from recipient hash
      #
      # @param hash_key [String] The recipient hash
      # @return [String, nil] Email address if found
      def lookup(hash_key)
        case @domain_strategy
        when :canonical, nil
          OT.lookup_incoming_recipient(hash_key) # Global boot-time lookup
        when :custom
          return nil if site_secret.nil? || site_secret.to_s.strip.empty?

          incoming_config&.lookup_recipient_email(hash_key)
        end
      rescue OT::Problem
        nil
      end

      # Require that the domain-owning org has a specific entitlement.
      #
      # On canonical domains, this is a no-op (global config controls).
      # On custom domains, resolves the org that owns the domain and
      # checks its entitlements. Fails closed if no owning org can be
      # resolved for a custom domain (orphaned domain).
      #
      # @param entitlement [String] The entitlement to check
      # @param error_key [String, nil] Optional dotted i18n key for the raised
      #   EntitlementRequired. Defaults to
      #   "api.entitlements.errors.#{entitlement}_required" so locale entries
      #   can be added per-entitlement without code changes.
      # @raise [Onetime::EntitlementRequired] If org lacks the entitlement
      # @raise [OT::Forbidden] If custom domain has no resolvable owner
      # @return [true]
      def require_domain_entitlement!(entitlement, error_key: nil)
        return true unless @domain_strategy == :custom

        entitlement = entitlement.to_s
        error_key ||= "api.entitlements.errors.#{entitlement}_required"

        owning_org = owning_organization

        if owning_org.nil?
          raise OT::Forbidden.new(
            'Custom domain organization could not be resolved',
            error_key: 'api.incoming.errors.custom_domain_unresolved',
          )
        end

        return true if owning_org.can?(entitlement)

        current_plan = owning_org.planid
        upgrade_to   = if defined?(Billing::PlanHelpers)
                         Billing::PlanHelpers.upgrade_path_for(entitlement, current_plan)
                       end

        raise Onetime::EntitlementRequired.new(
          entitlement,
          current_plan: current_plan,
          upgrade_to: upgrade_to,
          error_key: error_key,
          args: { entitlement: entitlement },
        )
      end

      # Returns full config data for GetConfig API response.
      #
      # No cross-system fallback: custom domains use their own config
      # or defaults; canonical domains use global YAML config.
      #
      # @return [Hash] Config data for API response
      def config_data
        defaults = Onetime::CustomDomain::IncomingConfig::DEFAULTS
        if @domain_strategy == :custom
          settings = incoming_config&.settings || Onetime::CustomDomain::IncomingConfig::SETTING_DEFAULTS
          ttl      = defaults[:default_ttl]
          memo_max = defaults[:memo_max_length]
        else
          settings = {}
          ttl      = OT.conf.get('features.incoming.default_ttl', defaults[:default_ttl])
          memo_max = OT.conf.get('features.incoming.memo_max_length', defaults[:memo_max_length])
        end

        policy             = Onetime::SecretSharingPolicy.new(organizations: [owning_organization].compact, domains: [custom_domain_record].compact)
        ceiling            = [guest_ceiling, settings[:max_ttl]].compact.min
        required           = settings[:passphrase_required] || policy.passphrase_required?
        default_passphrase = OT.conf.get('features.incoming.default_passphrase', nil)
        # The form shows this lifetime and creation stores it, so in demo mode
        # it is the lifetime the share gets (Onetime::DemoMode#cap_lifetime).
        lifetime           = policy.clamp_ttl(ttl || defaults[:default_ttl], ceiling: ceiling)
        {
          enabled: enabled?,
          memo_max_length: memo_max,
          **settings.slice(:memo_label, :memo_prompt, :memo_required),
          secret_max_length: secret_max_length,
          default_ttl: Onetime.demo_mode.cap_lifetime(lifetime),
          passphrase_input_required: required && !default_passphrase.to_s.match?(/[^[:space:]]/),
          recipients: public_recipients,
        }
      end

      private

      def guest_ceiling
        instance_max = Array(OT.conf.get('site.secret_options.ttl_options', nil)).max
        if owning_organization
          return Onetime::SecretLifetimePolicy.organization_guest_ceiling(
            config_max: instance_max, organization: owning_organization,
          )
        end
        Onetime::SecretLifetimePolicy.guest_ceiling(
          config_max: instance_max, domain_strategy: :canonical, display_domain: nil,
        )
      end

      def owning_organization
        return @owning_organization if defined?(@owning_organization)

        @owning_organization = custom_domain_record&.primary_organization
      end

      def incoming_config
        return @incoming_config if defined?(@incoming_config)

        @incoming_config = custom_domain_record&.incoming_config
      end

      # Server-enforced secret-content ceiling, shared by the regular and
      # incoming secret paths. Lives under site.secret_options.content (not
      # per-domain), so both domain strategies read the same global value.
      # Surfaced in the GetConfig response as the client-side textarea hint.
      def secret_max_length
        # to_i guards against a Float slipping through (unquoted YAML/ERB),
        # which would violate the frontend response's int() contract.
        OT.conf.get('site.secret_options.content.maximum_length', 10_000).to_i
      end

      def site_secret
        OT.conf.get('site.secret')
      end

      def custom_domain_record
        return unless @domain_strategy == :custom && @display_domain
        return @lookup.record! if @lookup && @lookup.host == @display_domain

        @custom_domain_record ||= Onetime::CustomDomain.from_display_domain(@display_domain)
      end
    end
  end
end
