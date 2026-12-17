# apps/web/billing/initializers/stripe_setup.rb
#
# frozen_string_literal: true

module Billing
  module Initializers
    # Configure Stripe API client
    #
    # Sets up the Stripe SDK with API key and version from billing configuration.
    class StripeSetup < Onetime::Boot::Initializer
      # No dependencies - OT.conf is available before initializers run
      @depends_on = [:logging]
      @provides   = [:stripe]

      def should_skip?
        !Onetime.billing_config.enabled?
      end

      def execute(_context)
        # Fail the deploy — not a future customer's checkout — on a malformed
        # custom Checkout host. Runs before Stripe setup so the message is
        # about config, not an obscure downstream navigation failure.
        Onetime.billing_config.validate_checkout_host!

        # Touching the accessor validates it: an unrecognized
        # STRIPE_AUTOMATIC_TAX token raises here at boot instead of at a
        # customer's first checkout (apply_tax_policy!). Validation only
        # catches a *malformed* token; the accessor defaults to false, so an
        # unset var silently disables tax collection. Surface the resolved
        # policy at boot — parallel to the skip_paths boot-log (boot.rb) —
        # so a deployment that isn't collecting VAT/GST is visible instead of
        # silent (security-audit-2026-08-06 finding #1).
        automatic_tax_source = if ENV['STRIPE_AUTOMATIC_TAX'].nil?
                                 "billing.yaml 'automatic_tax'"
                               else
                                 'ENV STRIPE_AUTOMATIC_TAX'
                               end
        Onetime.billing_logger.info 'Stripe automatic tax policy',
          {
            enabled: Onetime.billing_config.automatic_tax?,
            source: automatic_tax_source,
          }

        # Fail the deploy on a malformed payment method configuration (a
        # set value must be a pmc_... ID); also warn — without failing —
        # when a blank STRIPE_PAYMENT_METHOD_CONFIGURATION masks any
        # billing.yaml pin (checkout silently reverts to the Dashboard
        # default).
        Onetime.billing_config.validate_payment_method_configuration!

        # Fail the deploy when a real Stripe API key is configured but the
        # webhook signing secret is unset, blank or a placeholder everybody
        # knows; only warn when there is no real key.
        Onetime.billing_config.validate_webhook_signing_secret!

        # Don't bring Stripe into this unless billing is enabled
        require 'stripe'

        stripe_key         = Onetime.billing_config.stripe_key
        stripe_api_version = Onetime.billing_config.stripe_api_version

        # Secure debug logging - log key presence and prefix, never the full key
        key_status = if stripe_key.nil?
                       'nil'
                     elsif stripe_key.to_s.strip.empty?
                       'empty'
                     else
                       "present (prefix: #{stripe_key[0..7]}..., length: #{stripe_key.length})"
                     end

        Onetime.billing_logger.debug '[StripeSetup] Checking Stripe configuration',
          {
            stripe_key_status: key_status,
            env_key_present: !ENV['STRIPE_API_KEY'].to_s.strip.empty?,
            config_enabled: Onetime.billing_config.enabled?,
          }

        if Onetime::BillingConfig.placeholder?(stripe_key)
          Onetime.billing_logger.warn(
            'Billing is enabled without a Stripe API key. ' \
            'Stripe checkout is unavailable and plan entitlements still apply. ' \
            'Organizations need the custom_domains entitlement to manage custom domains. ' \
            'Configure STRIPE_API_KEY for Stripe billing or set BILLING_ENABLED=false for standalone mode.',
          )
        else
          Stripe.api_key     = stripe_key
          Stripe.api_version = stripe_api_version if stripe_api_version
          Onetime.billing_logger.info 'Stripe API configured',
            {
              api_version: stripe_api_version || 'default',
              key_prefix: stripe_key[0..7],
            }
        end
      end
    end
  end
end
