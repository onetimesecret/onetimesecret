# apps/web/billing/lib/currency_migration_service.rb
#
# frozen_string_literal: true

require 'stripe'
require_relative 'stripe_client'
require_relative '../operations/create_checkout_link'

module Billing
  # CurrencyMigrationService - Handles Stripe currency conflict resolution
  #
  # When a customer's Stripe account has an existing subscription in one currency
  # and attempts to check out a plan priced in a different currency, Stripe raises:
  #   "You cannot combine currencies on a single customer. This customer has had
  #    a subscription or payment in <old>, but you are trying to pay in <new>."
  #
  # Stripe retains the customer's currency until all subscriptions, invoices, and
  # pending items are cleared. SubscriptionSchedule cannot change currency either.
  #
  # Two migration paths:
  # - Graceful: cancel at period end → store intent → user completes new checkout after
  # - Immediate: cancel now → refund prorated amount → void open invoices → new checkout
  #
  module CurrencyMigrationService
    extend self

    class SubscriptionChanged < StandardError; end

    # Same charge units as the plan card (src/types/billing.ts). Stripe still
    # represents ISK and UGX in hundredths. https://docs.stripe.com/currencies#zero-decimal
    STRIPE_ZERO_DECIMAL_CURRENCIES = %w[
      bif clp djf gnf jpy kmf krw mga pyg rwf vnd vuv xaf xof xpf
    ].freeze

    # Regex to extract currencies from Stripe's currency conflict error message.
    #
    # Stripe uses two formats depending on what's locking the currency:
    #
    # Old format (past payment/subscription):
    #   "...This customer has had a subscription or payment in eur, but you are
    #    trying to pay in cad."
    #   → captures existing in group 1, requested in group 2
    #
    # New format (active objects — checkout sessions, subscriptions, etc.):
    #   "You cannot combine currencies on a single customer. This customer has
    #    an active subscription, subscription schedule, discount, quote, invoice
    #    item or active subscription mode checkout session with currency cad."
    #   → captures existing in group 3; requested currency is NOT in the message
    #     and must be supplied via requested_currency_hint in parse_currency_conflict
    CURRENCY_CONFLICT_PATTERN = /
      (?:
        has\s+had\s+a.*?(?:subscription|payment)\s+in\s+(\w{3})\b
        .*?
        (?:pay|charge)\s+in\s+(\w{3})\b
      |
        You\s+cannot\s+combine\s+currencies.*?with\s+currency\s+(\w{3})\b
      )
    /ix

    # =========================================================================
    # Detection
    # =========================================================================

    # Check if a Stripe error is a currency conflict
    #
    # @param error [Stripe::InvalidRequestError] The Stripe error
    # @return [Boolean] True if the error is a currency conflict
    def currency_conflict?(error)
      return false unless error.is_a?(Stripe::InvalidRequestError)

      error.message.match?(CURRENCY_CONFLICT_PATTERN)
    end

    # Parse currency pair from Stripe error message
    #
    # @param error [Stripe::InvalidRequestError] The Stripe error
    # @param requested_currency_hint [String, nil] Fallback for the requested currency
    #   when the new Stripe error format omits it (pass plan.currency from the call site)
    # @return [Hash, nil] { existing_currency: 'eur', requested_currency: 'cad' } or nil
    def parse_currency_conflict(error, requested_currency_hint: nil)
      match = error.message.match(CURRENCY_CONFLICT_PATTERN)
      return nil unless match

      # Old format: group 1 = existing, group 2 = requested
      # New format: group 3 = existing, groups 1 & 2 are nil
      existing  = (match[1] || match[3])&.downcase
      requested = match[2]&.downcase || requested_currency_hint&.downcase

      return nil unless existing

      {
        existing_currency: existing,
        requested_currency: requested,
      }
    end

    # Pre-check for currency mismatch without hitting Stripe errors
    #
    # Compares the subscription's currency with the target plan's currency
    # from the catalog. Returns nil if no mismatch.
    #
    # @param org [Onetime::Organization] Organization with active subscription
    # @param target_price_id [String] Stripe price ID for the target plan
    # @return [Hash, nil] Currency pair if mismatch, nil if currencies match
    def check_currency_mismatch(org, target_price_id)
      return nil unless org.stripe_subscription_id

      # Get current subscription currency
      subscription     = Stripe::Subscription.retrieve(org.stripe_subscription_id)
      current_currency = subscription.currency

      # Get target plan currency from catalog
      target_plan = ::Billing::Plan.find_by_stripe_price_id(target_price_id)
      return nil unless target_plan

      target_currency = target_plan.currency.to_s.downcase
      return nil if target_currency.empty?
      return nil if current_currency == target_currency

      {
        existing_currency: current_currency,
        requested_currency: target_currency,
      }
    end

    # =========================================================================
    # Diagnostics
    # =========================================================================

    # Assess customer state for currency migration
    #
    # Builds the detailed 409 response body with current plan info,
    # requested plan info, and warning flags.
    #
    # @param org [Onetime::Organization] Organization
    # @param existing_currency [String] Current currency (e.g., 'eur')
    # @param requested_currency [String] Target currency (e.g., 'cad')
    # @param requested_price_id [String] Stripe price ID for the target plan
    # @return [Hash] Assessment for frontend display
    def assess_migration(org, existing_currency, requested_currency, requested_price_id)
      result = {
        existing_currency: existing_currency,
        requested_currency: requested_currency,
        can_migrate: true,
        blockers: [],
        warnings: [],
        current_plan: nil,
        requested_plan: nil,
      }

      customer_id = org.stripe_customer_id

      # Single retrieve shared with the coupon check below. Discounts come
      # back as bare ID strings unless expanded.
      subscription = nil
      if org.stripe_subscription_id
        begin
          subscription = Stripe::Subscription.retrieve(
            id: org.stripe_subscription_id,
            expand: ['discounts'],
          )
        rescue Stripe::InvalidRequestError => ex
          # Subscription deleted between mismatch check and retrieve —
          # assess as if there were none. Any other failure must surface
          # rather than report a clean can_migrate: true
          raise unless ex.code == 'resource_missing'
        end
      end

      # Build current plan info from active subscription
      if subscription
        first_item = subscription.items.data.first

        if subscription.status == 'past_due'
          result[:blockers] << 'Subscription is past_due — resolve payment before migrating'
          result[:can_migrate] = false
        end

        price                 = first_item&.price
        recurring             = price&.recurring
        result[:current_plan] = {
          name: resolve_plan_name(price&.id),
          price_formatted: format_price(price&.unit_amount, existing_currency, recurring&.interval),
          current_period_end: first_item&.current_period_end,
          cancel_at_period_end: subscription.cancel_at_period_end,
        }
      end

      # Build requested plan info from catalog
      target_plan = ::Billing::Plan.find_by_stripe_price_id(requested_price_id)
      if target_plan
        # Find which interval this price_id belongs to
        target_interval = nil
        target_amount   = nil
        target_plan.prices_hash.each do |interval, price_data|
          next unless price_data['stripe_price_id'] == requested_price_id

          target_interval = interval
          target_amount   = price_data['amount'].to_i
          break
        end

        result[:requested_plan] = {
          name: target_plan.name,
          price_formatted: format_price(target_amount, requested_currency, target_interval.to_s),
          price_id: requested_price_id,
        }
      end

      # Warning flags
      warnings          = check_migration_warnings(customer_id, existing_currency, subscription)
      result[:warnings] = warnings

      result
    end

    # =========================================================================
    # Migration Execution
    # =========================================================================

    # Execute graceful migration: cancel at period end + store intent
    #
    # The user keeps their current subscription until period end. After the
    # subscription.deleted webhook fires, the frontend detects the pending
    # migration intent and prompts user to complete checkout in new currency.
    #
    # @param org [Onetime::Organization] Organization
    # @param new_price_id [String] Stripe price ID for the new plan
    # @return [Hash] Migration result
    def execute_graceful_migration(org, new_price_id)
      subscription = Stripe::Subscription.retrieve(org.stripe_subscription_id)
      customer_id  = org.stripe_customer_id

      # Pre-flight
      expire_open_checkout_sessions(customer_id)

      # Cancel at period end (no proration — user keeps full period)
      Stripe::Subscription.update(
        subscription.id,
        {
          cancel_at_period_end: true,
          metadata: {
            currency_migration: 'graceful',
            migration_target_price: new_price_id,
          },
        },
      )

      first_item = subscription.items.data.first
      period_end = first_item.current_period_end

      # Store migration intent on org so frontend knows to prompt for new checkout
      org.set_currency_migration_intent!(new_price_id, period_end)

      {
        success: true,
        migration: {
          mode: 'graceful',
          cancel_at: period_end,
        },
      }
    end

    # Execute immediate migration: cancel + refund + new checkout
    #
    # 1. Expire orphaned checkout sessions
    # 2. Void pending invoice items in old currency
    # 3. Void open invoices
    # 4. Cancel subscription immediately
    # 5. Issue refund for unused time
    # 6. Create new checkout session
    #
    # @param org [Onetime::Organization] Organization
    # @param new_price_id [String] Stripe price ID
    # @param success_url [String] Checkout success redirect URL
    # @param cancel_url [String] Checkout cancel redirect URL
    # @param checkout_only [Boolean] Reject a newly attached subscription before any changes
    # @raise [SubscriptionChanged] if checkout alone is no longer possible
    # @return [Hash] Migration result with checkout URL
    def execute_immediate_migration(org, new_price_id, success_url:, cancel_url:, checkout_only: false)
      # Check the same subscription we would cancel, before expiring any sessions.
      subscription_id = org.stripe_subscription_id
      raise SubscriptionChanged if checkout_only && subscription_id

      customer_id     = org.stripe_customer_id
      prorated_credit = 0
      credit_note     = nil
      subscription    = nil

      # Pre-flight: clean up
      expire_open_checkout_sessions(customer_id)

      if subscription_id
        subscription = Stripe::Subscription.retrieve(subscription_id)
        old_currency = subscription.currency

        # Void pending invoice items in old currency
        void_pending_invoice_items(customer_id, old_currency)

        # Void any open invoices (prevents currency lock)
        void_open_invoices(customer_id)

        # Calculate prorated refund before canceling
        prorated_credit = calculate_prorated_credit(subscription)

        # Cancel immediately
        Stripe::Subscription.cancel(
          subscription.id,
          {
            metadata: {
              currency_migration: 'immediate',
              migration_target_price: new_price_id,
            },
          },
        )

        # Issue refund for prorated unused time if applicable
        if prorated_credit.positive?
          credit_note = issue_prorated_refund(customer_id, subscription.id, prorated_credit)
        end
      end

      # Create new checkout session
      stripe_client = Billing::StripeClient.new

      owner          = org.federation_owner
      session_params = {
        mode: 'subscription',
        customer: customer_id,
        line_items: [{ price: new_price_id, quantity: 1 }],
        success_url: success_url,
        cancel_url: cancel_url,
        subscription_data: {
          metadata: {
            orgid: org.objid,
            currency_migration: 'immediate',
            customer_extid: owner&.extid,
            account_email_hash: Onetime::Utils::EmailHash.checkout_identity(owner),
          },
        },
      }

      # Deployment tax policy + payment-method-configuration pin: shared with
      # every other checkout path (see Plans#checkout_redirect). Applied after
      # :customer is bound because customer_update requires a customer id.
      Billing::Operations::CreateCheckoutLink.apply_tax_policy!(session_params)

      pmc                                           = Onetime.billing_config.payment_method_configuration
      session_params[:payment_method_configuration] = pmc if pmc

      checkout_session = stripe_client.create(
        Stripe::Checkout::Session,
        session_params,
      )

      # Clear any pending migration intent (immediate path completes in one step)
      org.clear_currency_migration_intent!

      # Report the credit note's actual amount, not the computed credit —
      # a nil credit note means no money moved
      refund_failed = prorated_credit.positive? && credit_note.nil?
      if refund_failed
        OT.le "[CurrencyMigrationService] Prorated refund of #{prorated_credit} failed for #{customer_id} — reporting refund_amount 0"
      end
      refund_amount = credit_note ? credit_note.amount : 0

      {
        success: true,
        migration: {
          mode: 'immediate',
          checkout_url: checkout_session.url,
          refund_amount: refund_amount,
          refund_formatted: format_amount(refund_amount, subscription&.currency || Onetime.billing_config.currency),
          refund_failed: refund_failed,
        },
      }
    end

    private

    # Check for migration warnings (non-blocking conditions)
    #
    # @param customer_id [String] Stripe customer ID
    # @param existing_currency [String] Current currency
    # @param subscription [Stripe::Subscription, nil] Current subscription,
    #   retrieved with expand: ['discounts'] (nil when the org has none)
    # @return [Hash] Warning flags
    def check_migration_warnings(customer_id, existing_currency, subscription)
      warnings = {
        has_credit_balance: false,
        credit_balance_amount: 0,
        has_pending_invoice_items: false,
        has_incompatible_coupons: false,
      }

      # Credit balance check
      customer = Stripe::Customer.retrieve(customer_id)
      balance  = customer.balance || 0
      if balance != 0
        warnings[:has_credit_balance]    = true
        warnings[:credit_balance_amount] = balance
      end

      # Pending invoice items
      begin
        invoice_items                        = Stripe::InvoiceItem.list(
          customer: customer_id,
          pending: true,
          limit: 100,
        )
        old_items                            = invoice_items.data.select { |ii| ii.currency == existing_currency }
        warnings[:has_pending_invoice_items] = old_items.any?
      rescue Stripe::InvalidRequestError
        # May fail if customer has no invoices
      end

      # Amount-off coupon check (currency-specific; percentage coupons are fine)
      if subscription
        discount = subscription.discounts&.first
        # Unexpanded discounts are bare ID strings — coupon data requires
        # the subscription retrieved with expand: ['discounts']
        if discount.respond_to?(:coupon) && discount.coupon&.amount_off &&
           discount.coupon.currency == existing_currency
          warnings[:has_incompatible_coupons] = true
        end
      end

      warnings
    end

    # Expire all open checkout sessions for a customer
    #
    # @param customer_id [String] Stripe customer ID
    # @return [Integer] Number of sessions expired
    def expire_open_checkout_sessions(customer_id)
      sessions = Stripe::Checkout::Session.list(
        customer: customer_id,
        status: 'open',
        limit: 20,
      )

      count = 0
      sessions.data.each do |session|
        Stripe::Checkout::Session.expire(session.id)
        count += 1
      rescue Stripe::InvalidRequestError => ex
        OT.lw "[CurrencyMigrationService] Could not expire session #{session.id}: #{ex.message}"
      end

      count
    end

    # Void/delete pending invoice items in the old currency
    #
    # @param customer_id [String] Stripe customer ID
    # @param old_currency [String] Currency to match (e.g., 'eur')
    # @return [Integer] Number of items voided
    def void_pending_invoice_items(customer_id, old_currency)
      invoice_items = Stripe::InvoiceItem.list(
        customer: customer_id,
        pending: true,
        limit: 100,
      )

      count = 0
      invoice_items.data.each do |item|
        next unless item.currency == old_currency

        Stripe::InvoiceItem.delete(item.id)
        count += 1
      rescue Stripe::InvalidRequestError => ex
        OT.lw "[CurrencyMigrationService] Could not delete invoice item #{item.id}: #{ex.message}"
      end

      count
    end

    # Void open invoices to release currency lock
    #
    # @param customer_id [String] Stripe customer ID
    # @return [Integer] Number of invoices voided
    def void_open_invoices(customer_id)
      invoices = Stripe::Invoice.list(
        customer: customer_id,
        status: 'open',
        limit: 20,
      )

      count = 0
      invoices.data.each do |invoice|
        Stripe::Invoice.void_invoice(invoice.id)
        count += 1
      rescue Stripe::InvalidRequestError => ex
        OT.lw "[CurrencyMigrationService] Could not void invoice #{invoice.id}: #{ex.message}"
      end

      count
    end

    # Calculate prorated credit for unused subscription time
    #
    # Uses Stripe's invoice preview API to get accurate proration that
    # accounts for taxes, discounts, and Stripe's own proration logic.
    # Falls back to manual calculation if the API call fails.
    #
    # @param subscription [Stripe::Subscription] Active subscription
    # @return [Integer] Prorated amount in smallest currency unit
    def calculate_prorated_credit(subscription)
      first_item = subscription.items.data.first
      return 0 unless first_item

      # Basil (2025-03-31) moved item changes into subscription_details
      invoice = Stripe::Invoice.create_preview(
        customer: subscription.customer,
        subscription: subscription.id,
        subscription_details: {
          items: [{
            id: first_item.id,
            deleted: true,
          }],
          proration_behavior: 'create_prorations',
          proration_date: Time.now.to_i,
        },
      )

      # Credit lines have negative amounts
      invoice.lines.data.select { |line| line.amount < 0 }.sum(&:amount).abs
    rescue Stripe::StripeError => ex
      OT.lw "[CurrencyMigrationService] Invoice preview failed (#{ex.message}), falling back to manual calculation"
      manual_prorated_credit(subscription)
    end

    # Manual prorated credit calculation (fallback)
    #
    # Simple time-proportional estimate. Does not account for taxes,
    # discounts, or Stripe's proration logic.
    #
    # @param subscription [Stripe::Subscription] Active subscription
    # @return [Integer] Prorated amount in smallest currency unit
    def manual_prorated_credit(subscription)
      first_item = subscription.items.data.first
      return 0 unless first_item

      period_end   = first_item.current_period_end
      period_start = first_item.current_period_start
      return 0 unless period_end && period_start

      total_period = period_end - period_start
      return 0 if total_period <= 0

      remaining = period_end - Time.now.to_i
      return 0 if remaining <= 0

      amount = first_item.price.unit_amount || 0
      (amount * remaining.to_f / total_period).round
    end

    # Issue refund for prorated unused time
    #
    # Finds the migrated subscription's latest paid invoice and issues a
    # credit note with refund_amount against it. A credit note (rather than a
    # raw Stripe::Refund) adjusts Stripe Tax reporting so collected tax is not
    # overstated after the partial refund. Customer credit balance is not used
    # (credit is currency-specific and won't transfer to the new currency).
    #
    # @param customer_id [String] Stripe customer ID
    # @param subscription_id [String] Stripe subscription ID being migrated
    # @param amount [Integer] Refund amount in smallest currency unit
    # The refund is best-effort: any Stripe failure (invalid params, rate
    # limits, connectivity) returns nil so the migration checkout can still
    # proceed — the caller reports refund_failed instead of stranding the
    # customer with a cancelled subscription and no new checkout. Non-Stripe
    # errors still raise (programming bugs must surface).
    #
    # @return [Stripe::CreditNote, nil] The credit note, or nil if there is no
    #   eligible invoice or any Stripe error occurred
    def issue_prorated_refund(customer_id, subscription_id, amount)
      # Scope to the migrated subscription — the customer's latest paid
      # invoice may be an unrelated one
      invoices = Stripe::Invoice.list(
        customer: customer_id,
        subscription: subscription_id,
        status: 'paid',
        limit: 1,
      )

      invoice = invoices.data.first
      return nil unless invoice

      # amount defines the note total (one of amount/lines/shipping_cost is
      # required); refund_amount controls how much of it is refunded. Both
      # must reconcile against the invoice's post-payment amount; Stripe
      # raises InvalidRequestError otherwise
      Billing::StripeClient.new.create(
        Stripe::CreditNote,
        {
          invoice: invoice.id,
          amount: amount,
          refund_amount: amount,
          memo: 'Prorated refund for unused time (currency migration)',
          metadata: {
            reason: 'currency_migration_proration',
          },
        },
      )
    rescue Stripe::StripeError => ex
      OT.lw "[CurrencyMigrationService] Could not issue prorated refund (#{ex.class}): #{ex.message}"
      nil
    end

    # Resolve plan name from price ID via catalog
    #
    # @param price_id [String] Stripe price ID
    # @return [String] Plan name or 'Unknown'
    def resolve_plan_name(price_id)
      return 'Unknown' unless price_id

      plan = ::Billing::Plan.find_by_stripe_price_id(price_id)
      plan&.name || 'Unknown'
    end

    # Format price for display
    #
    # @param amount [Integer] Amount in Stripe API units
    # @param currency [String] Currency code
    # @param interval [String] Billing interval ('month' or 'year')
    # @return [String] Formatted price (e.g., "$25.00/mo")
    def format_price(amount, currency, interval)
      return '' unless amount

      suffix = interval == 'year' ? '/yr' : '/mo'
      "#{format_amount(amount, currency)}#{suffix}"
    end

    # @param amount [Integer] Amount in Stripe API units
    # @param currency [String] Currency code
    # @return [String] Formatted amount
    def format_amount(amount, currency)
      symbol = currency_symbol(currency)
      return "#{symbol}#{amount}" if STRIPE_ZERO_DECIMAL_CURRENCIES.include?(currency.to_s.downcase)

      "#{symbol}#{format('%.2f', amount / 100.0)}"
    end

    # Get currency symbol
    #
    # @param currency [String] ISO currency code
    # @return [String] Currency symbol
    def currency_symbol(currency)
      case currency.to_s.downcase
      when 'cad' then 'CA$'
      when 'eur' then "\u20AC"
      when 'gbp' then "\u00A3"
      when 'jpy' then "\u00A5"
      when 'aud' then 'A$'
      when 'chf' then 'CHF '
      else "#{currency.to_s.upcase} "
      end
    end
  end
end
