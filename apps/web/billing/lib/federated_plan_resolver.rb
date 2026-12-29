# apps/web/billing/lib/federated_plan_resolver.rb
#
# frozen_string_literal: true

require 'stripe'

require_relative '../metadata'
require_relative '../models/plan'
require_relative 'plan_resolver'

module Billing
  # FederatedPlanResolver - The plan a cross-region subscription currently pays for
  #
  # A subscription bought in another region has a price that is not in the
  # local catalog, so PlanValidator.resolve_plan_id cannot name its plan. The
  # plan_id in the subscription's own metadata is not a substitute: it is
  # written when the subscription is set up and by the app's plan change, and a
  # change made in the Stripe customer portal or the Stripe Dashboard moves the
  # price and leaves that metadata as it was.
  #
  # The price does follow every change, and it names its product. All regions
  # that federate read the same Stripe account (the webhook retrieves the
  # Stripe customer from it), so the product and its plan_id metadata, which
  # the catalog is built from, can be read from any of them. The account can
  # hold products of other applications too, so a product counts only when it
  # carries this application's marker (Billing::Plan.valid_ots_product?). Its
  # region is not compared: it is another region's by design.
  #
  # The metadata still decides WHETHER a subscription gives other regions a
  # plan; the price only decides WHICH. A subscription without a valid plan_id
  # in its metadata resolves to nil here, so it gives them no more than it did
  # when the metadata was the only source.
  #
  module FederatedPlanResolver
    extend self
    include Onetime::LoggerMethods

    # Resolve the canonical plan ID from the subscription's current price.
    #
    # Calls the Stripe API when the price is not in the local catalog, so call
    # it before taking the federation lock.
    #
    # @param subscription [Stripe::Subscription]
    # @return [String, nil] plan ID, or nil when the subscription metadata has
    #   no canonical plan_id, or the price's product is not one of ours or
    #   has none. Callers then apply their rule for the subscription metadata.
    # @raise [Stripe::StripeError] when the product cannot be read. Not
    #   rescued: the event is retried rather than applied with a plan that
    #   may be out of date.
    def resolve_from_price(subscription)
      return nil unless metadata_names_plan?(subscription)

      item  = subscription.items&.data&.first
      price = item && item[:price]
      return nil unless price

      local_plan = Billing::Plan.find_by_stripe_price_id(price.id)
      return local_plan.plan_id if local_plan

      plan_id_from_product(price, subscription)
    end

    private

    def metadata_names_plan?(subscription)
      plan_id = subscription.metadata&.[](Billing::Metadata::FIELD_PLAN_ID).to_s.strip
      Billing::PlanResolver.canonical_plan_id?(plan_id)
    end

    def plan_id_from_product(price, subscription)
      product_id = product_id_of(price)
      return nil if product_id.empty?

      product = Stripe::Product.retrieve(product_id)
      plan_id = product.metadata&.[](Billing::Metadata::FIELD_PLAN_ID).to_s.strip
      ours    = Billing::Plan.valid_ots_product?(product)
      return plan_id if ours && Billing::PlanResolver.canonical_plan_id?(plan_id)

      billing_logger.warn '[FederatedPlanResolver] Product names no plan, using subscription metadata',
        reason: ours ? 'no canonical plan_id' : 'app is not onetimesecret',
        product_id: product_id,
        price_id: price.id,
        product_plan_id: plan_id,
        subscription_id: subscription.id
      nil
    end

    # price.product is an ID in webhook payloads, an object when expanded.
    def product_id_of(price)
      product = price[:product]
      product = product.id if product.respond_to?(:id)
      product.to_s
    end
  end
end
