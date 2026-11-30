# lib/onetime/domain_validation/strategy.rb
#
# frozen_string_literal: true

#
# Domain Validation Strategy Pattern
#
# Provides an abstraction layer for different domain validation and certificate
# management approaches. This allows the system to work with various backends:
# - Approximated (custom-domains-as-a-service)
# - Caddy on-demand TLS
# - External/manual certificate management
# - Custom implementations
#
# Usage:
#   strategy = Onetime::DomainValidation::Strategy.for(custom_domain)
#   result = strategy.validate_ownership(custom_domain)
#
# Strategy.for_config, with no domain, is the install's strategy.
#   cert_status = strategy.request_certificate(custom_domain)
#

require_relative 'features'
require_relative 'approximated_client'
require_relative 'txt_verifier'
require_relative 'base_strategy'
require_relative 'approximated_strategy'
require_relative 'passthrough_strategy'
require_relative 'caddy_on_demand_strategy'

module Onetime
  module DomainValidation
    # Factory class for creating domain validation strategies
    class Strategy
      # Factory method to create the strategy in effect for a domain
      # (ADR-015).
      #
      # A domain whose validation_strategy field names one of
      # Features::OVERRIDABLE_STRATEGIES gets that strategy. Every other
      # domain, and a call with no domain, gets the one features.domains
      # selects, exactly as before the field existed.
      #
      # @param custom_domain [Onetime::CustomDomain, nil]
      # @return [BaseStrategy] Appropriate strategy instance
      # @raise [ArgumentError] If the install's strategy is unknown and strict
      #   mode is enabled
      def self.for_config(custom_domain = nil)
        override = Features.override_strategy_name(custom_domain)
        return build(override) unless override.nil?

        strategy_name = OT.conf.get('features.domains.validation_strategy', Features::DEFAULT_STRATEGY)
        strict_mode   = OT.conf.get('features.domains.strict_strategy', false) == true

        # Spellings and aliases live in Features::STRATEGY_ALIASES, the same
        # table API payloads take the strategy name from.
        strategy = build(Features.canonical_strategy_name(strategy_name)) ||
                   handle_unknown_strategy(strategy_name, strict_mode)

        OT.ld "[DomainValidation] Using strategy: #{strategy.class.name}" # reduce 'info' noise
        strategy
      end

      # The strategy in effect for one domain. Reads as a sentence at call
      # sites that always have a record.
      #
      # @param custom_domain [Onetime::CustomDomain]
      # @return [BaseStrategy]
      def self.for(custom_domain)
        for_config(custom_domain)
      end

      # @param canonical_name [String, nil] a Features::STRATEGY_ALIASES value
      # @return [BaseStrategy, nil] nil for a name that is not a strategy
      def self.build(canonical_name)
        case canonical_name
        when 'approximated'
          ApproximatedStrategy.new
        when 'passthrough'
          PassthroughStrategy.new
        when 'caddy_on_demand'
          CaddyOnDemandStrategy.new
        end
      end

      # Handles unknown strategy configuration
      #
      # @param strategy_name [String] The unknown strategy name
      # @param strict_mode [Boolean] Whether to raise error or fall back
      # @return [BaseStrategy] Fallback strategy instance
      # @raise [ArgumentError] If strict mode is enabled
      def self.handle_unknown_strategy(strategy_name, strict_mode)
        if strict_mode
          raise ArgumentError,
            "Unknown domain validation strategy: '#{strategy_name}'. " \
            'Valid options: approximated, passthrough, caddy_on_demand'
        end

        OT.le "[DomainValidation] Unknown strategy: '#{strategy_name}', " \
              'falling back to passthrough mode. Set strict_strategy: true to fail instead.'
        PassthroughStrategy.new
      end
    end
  end
end
