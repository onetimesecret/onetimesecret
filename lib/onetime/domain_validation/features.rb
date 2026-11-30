# lib/onetime/domain_validation/features.rb
#
# frozen_string_literal: true

require 'resolv'

module Onetime
  module DomainValidation
    # Features - Unified configuration accessor for domain validation.
    #
    # Design Decision: Class with class-level state (mutable accessors).
    #
    # Centralized configuration accessor for domain validation features.
    # but centralizes all domain-related config in one place. The class-level
    # state is set once at boot by the ConfigureDomains initializer.
    #
    # For testing, you can stub the class methods directly or use the
    # `configure` class method to set all values atomically.
    #
    # Configuration source: features.domains (OT.conf.get('features.domains.validation_strategy'), ...)
    #
    # Usage:
    #   # At boot (via initializer)
    #   Onetime::DomainValidation::Features.configure(
    #     strategy_name: 'approximated',
    #     api_key: 'xxx',
    #     proxy_ip: '1.2.3.4',
    #     ...
    #   )
    #
    #   # At runtime
    #   Features.api_key         # => 'xxx'
    #   Features.strategy_name   # => 'approximated'
    #   Features.safe_dump       # => Hash for API responses
    #
    class Features
      # Strategy used when validation_strategy is unset, or is not a name
      # Strategy.for_config knows (outside strict mode).
      DEFAULT_STRATEGY = 'passthrough'

      # Every spelling validation_strategy accepts (after strip + downcase),
      # mapped to the canonical strategy name. Strategy.for_config picks the
      # strategy class from the canonical name, and the same name is what
      # goes out in API payloads, so clients only ever match canonical names.
      STRATEGY_ALIASES = {
        'approximated' => 'approximated',
        'passthrough' => 'passthrough',
        'external' => 'passthrough',
        'caddy_on_demand' => 'caddy_on_demand',
        'caddy' => 'caddy_on_demand',
      }.freeze

      # Strategies a single domain may be set to, overriding the install's
      # validation_strategy (CustomDomain#validation_strategy, ADR-015). Both
      # check the TXT record, so an override can never lower the ownership
      # bar for a domain. passthrough is deliberately not in the list: it
      # checks nothing, and per-domain it would let one stored field switch
      # ownership proof off for that name.
      OVERRIDABLE_STRATEGIES = %w[approximated caddy_on_demand].freeze

      # Class-level state - set once at boot, read many times
      @strategy_name = nil
      @api_key       = nil
      @proxy_ip      = nil
      @proxy_host    = nil
      @proxy_name    = nil
      @vhost_target  = nil
      # Where a custom domain points when this install terminates its own
      # traffic (any strategy other than approximated). Both optional.
      @dns_target_host = nil
      @dns_target_ip   = nil

      class << self
        attr_accessor :strategy_name,
          :api_key,
          :proxy_ip,
          :proxy_host,
          :proxy_name,
          :vhost_target,
          :dns_target_host,
          :dns_target_ip

        # Atomic configuration - sets all values at once.
        # Useful for initializers and testing.
        #
        # @param strategy_name [String, nil] Validation strategy (approximated, passthrough, caddy_on_demand)
        # @param api_key [String, nil] Approximated API key
        # @param proxy_ip [String, nil] IP address of the Approximated proxy
        # @param proxy_host [String, nil] Hostname of the Approximated proxy
        # @param proxy_name [String, nil] Human-readable proxy name
        # @param vhost_target [String, nil] Target address for vhost creation
        # @param dns_target_host [String, nil] Hostname customers CNAME to when
        #   this install terminates custom-domain traffic itself
        # @param dns_target_ip [String, nil] Address for an apex domain's A
        #   record in the same case
        #
        def configure(strategy_name: nil, api_key: nil, proxy_ip: nil,
                      proxy_host: nil, proxy_name: nil, vhost_target: nil,
                      dns_target_host: nil, dns_target_ip: nil)
          @strategy_name   = strategy_name
          @api_key         = api_key
          @proxy_ip        = proxy_ip
          @proxy_host      = proxy_host
          @proxy_name      = proxy_name
          @vhost_target    = vhost_target
          @dns_target_host = presence(dns_target_host)
          @dns_target_ip   = ipv4_address(dns_target_ip)
        end

        # Reset all configuration to nil.
        # Primarily for testing isolation.
        #
        def reset!
          configure(
            strategy_name: nil,
            api_key: nil,
            proxy_ip: nil,
            proxy_host: nil,
            proxy_name: nil,
            vhost_target: nil,
            dns_target_host: nil,
            dns_target_ip: nil,
          )
        end

        # Load configuration from features.domains in the application config.
        #
        # @return [void]
        #
        def load_from_config
          strategy   = OT.conf.get('features.domains.validation_strategy', 'passthrough')
          api_key    = OT.conf.get('features.domains.approximated.api_key', nil)
          proxy_host = OT.conf.get('features.domains.approximated.proxy_host', nil)
          target     = OT.conf.get('features.domains.approximated.vhost_target', nil)

          OT.ld "[DomainValidation::Features] Loading config: strategy=#{strategy} " \
                "vhost_target=#{target.inspect} api_key_present=#{!api_key.to_s.empty?} " \
                "proxy_host=#{proxy_host.inspect}"

          configure(
            strategy_name: strategy,
            api_key: api_key,
            proxy_ip: OT.conf.get('features.domains.approximated.proxy_ip', nil),
            proxy_host: proxy_host,
            proxy_name: OT.conf.get('features.domains.approximated.proxy_name', nil),
            vhost_target: target,
            dns_target_host: OT.conf.get('features.domains.dns_target.host', nil),
            dns_target_ip: OT.conf.get('features.domains.dns_target.ip', nil),
          )
        end

        # Check if the Approximated API is configured.
        #
        # @return [Boolean] true if api_key is present
        #
        def api_configured?
          !api_key.to_s.empty?
        end

        # Canonical name for a configured validation_strategy value.
        #
        # @param raw [String, nil] the value as configured ("Caddy", "external")
        # @return [String, nil] canonical name; nil for a blank or unknown value
        #
        def canonical_strategy_name(raw)
          STRATEGY_ALIASES[raw.to_s.strip.downcase]
        end

        # Canonical name of the strategy in effect for a configured value:
        # what Strategy.for_config resolves it to outside strict mode, where
        # a blank or unknown value runs as passthrough.
        #
        # @param raw [String, nil] defaults to the loaded strategy_name
        # @return [String] one of STRATEGY_ALIASES' canonical names
        #
        def effective_strategy_name(raw = strategy_name)
          canonical_strategy_name(raw) || DEFAULT_STRATEGY
        end

        # Canonical name of a domain's own strategy override, or nil.
        #
        # nil for a record with no override and for a stored value that is
        # not one of OVERRIDABLE_STRATEGIES (unknown, or passthrough): such a
        # value is ignored and the install's strategy applies.
        #
        # Also nil whenever the install's own strategy is not one of
        # OVERRIDABLE_STRATEGIES (passthrough, or a value that cannot be
        # built). The override exists to move domains between the two edges
        # that check ownership. On a passthrough install the customer pages
        # have no verification screen to offer, and an install whose strategy
        # cannot be built must fail closed for every domain alike.
        #
        # @param custom_domain [Onetime::CustomDomain, nil]
        # @return [String, nil]
        #
        def override_strategy_name(custom_domain)
          name = stored_override_name(custom_domain)
          return nil if name.nil?

          install_allows_override? ? name : nil
        end

        # The stored per-domain value as a canonical overridable name,
        # whether or not the install honors it. For tooling that reports or
        # clears the stored value; decisions go through
        # #override_strategy_name.
        #
        # @param custom_domain [Onetime::CustomDomain, nil]
        # @return [String, nil]
        #
        def stored_override_name(custom_domain)
          return nil unless custom_domain.respond_to?(:validation_strategy)

          name = canonical_strategy_name(custom_domain.validation_strategy)
          OVERRIDABLE_STRATEGIES.include?(name) ? name : nil
        end

        # Whether per-domain strategies are honored on this install: only
        # when its own strategy is one of OVERRIDABLE_STRATEGIES. Reads the
        # loaded strategy_name, else the config Strategy.for_config reads.
        #
        # @return [Boolean]
        #
        def install_allows_override?
          raw = strategy_name
          raw = OT.conf&.get('features.domains.validation_strategy', nil) if raw.to_s.strip.empty?
          OVERRIDABLE_STRATEGIES.include?(canonical_strategy_name(raw))
        rescue StandardError
          false
        end

        # Canonical name of the strategy in effect for one domain: its
        # override when it has one, otherwise the install's.
        #
        # @param custom_domain [Onetime::CustomDomain, nil]
        # @return [String]
        #
        def effective_strategy_name_for(custom_domain)
          override_strategy_name(custom_domain) || effective_strategy_name
        end

        # Check if using Approximated strategy.
        #
        # @return [Boolean]
        #
        def approximated?
          canonical_strategy_name(strategy_name) == 'approximated'
        end

        # Safe dump of configuration for API responses.
        # Excludes sensitive data (api_key).
        #
        # The strategy goes out under its canonical name whatever spelling
        # was configured ("caddy", "Approximated"): the frontend keys its
        # strategy capabilities on the canonical names only.
        #
        # dns_target_host / dns_target_ip are where a domain points under
        # every strategy other than approximated. They are public by nature:
        # the customer publishes them in DNS.
        #
        # @return [Hash] Configuration data safe for client exposure
        #
        def safe_dump
          {
            # Legacy field name for compatibility; nil while no strategy is loaded
            type: strategy_name.nil? ? nil : effective_strategy_name,
            proxy_ip: customer_proxy_ip,
            proxy_name: proxy_name,
            proxy_host: proxy_host,
            vhost_target: vhost_target,
            dns_target_host: dns_target_host,
            dns_target_ip: dns_target_ip,
            validation_strategy: effective_strategy_name,
          }
        end

        # The proxy address shown to customers as an A record value: the
        # first single address in proxy_ip. After a move off approximated the
        # setting may be widened to a list or CIDR ranges for the cleanup
        # chore, while a domain kept on approximated still shows its pages.
        #
        # @return [String, nil]
        #
        def customer_proxy_ip
          proxy_ip.to_s.split(/[\s,]+/).find { |entry| !entry.empty? && !entry.include?('/') }
        end

        # #safe_dump for one domain's API response: the strategy fields
        # name the strategy in effect for that domain, so the pages show the
        # DNS target and status of the edge that serves it.
        #
        # @param custom_domain [Onetime::CustomDomain, nil]
        # @return [Hash]
        #
        def safe_dump_for(custom_domain)
          override = override_strategy_name(custom_domain)
          return safe_dump if override.nil?

          safe_dump.merge(type: override, validation_strategy: override)
        end

        # Returns non-empty configuration keys for logging.
        #
        # @return [Array<Symbol>] List of configured (non-nil, non-empty) settings
        #
        def configured_settings
          settings = {
            strategy_name: strategy_name,
            api_key: api_key,
            proxy_ip: proxy_ip,
            proxy_host: proxy_host,
            proxy_name: proxy_name,
            vhost_target: vhost_target,
            dns_target_host: dns_target_host,
            dns_target_ip: dns_target_ip,
          }

          settings.reject { |_k, v| v.to_s.empty? }.keys
        end

        private

        # A blank setting (DOMAINS_DNS_TARGET_HOST= in an env file) is unset.
        def presence(value)
          text = value.to_s.strip
          text.empty? ? nil : text
        end

        # dns_target.ip is shown to customers as the value of an A record, so
        # only one IPv4 address is usable. Anything else (an IPv6 address, a
        # list, a CIDR range, a hostname) is ignored with an error in the
        # log, and the pages fall back to ALIAS/ANAME for an apex domain.
        def ipv4_address(value)
          text = presence(value)
          return nil if text.nil?
          return text if text.match?(Resolv::IPv4::Regex)

          OT.le "[DomainValidation::Features] features.domains.dns_target.ip ignored: " \
                "#{text[0, 64].inspect} is not a single IPv4 address"
          nil
        end
      end
    end
  end
end
