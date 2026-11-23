# apps/web/billing/operations/webhook_handlers/checkout_completed.rb
#
# frozen_string_literal: true

require_relative 'base_handler'
require 'onetime/utils/email_hash'
require_relative '../../metadata'
require_relative '../../lib/checkout_target_resolver'

module Billing
  module Operations
    module WebhookHandlers
      # Handles checkout.session.completed events.
      #
      # Creates or updates organization subscription when checkout completes.
      # Skips one-time payments (sessions without subscriptions).
      #
      # ## Federation: Email Hash in Stripe Metadata
      #
      # Bind cross-region federation to the verified account used at checkout.
      # Replayed completions reconcile metadata independently of plan activation.
      #
      # @see Onetime::Utils::EmailHash
      # @see SubscriptionFederation
      #
      class CheckoutCompleted < BaseHandler
        # UUID format: 8-4-4-4-12 hex chars (e.g., 019b1598-b0ec-760a-85ae-a1391283a1dc)
        UUID_PATTERN = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i

        # External ID format: 2-letter prefix + base36 (25 alphanumeric chars)
        # Derived deterministically from objid via Familia's ExternalIdentifier feature
        # e.g., urasakn4f2nl2ew0pq275ky8j3v
        EXTID_PATTERN = /\A[a-z]{2}[a-z0-9]{25}\z/i

        # Basic email format (legacy custid format, pre-v0.22)
        EMAIL_PATTERN = Onetime::Utils::EmailFormat::MINIMAL_FORMAT

        private_constant :UUID_PATTERN, :EXTID_PATTERN, :EMAIL_PATTERN

        LOG_LABEL = '[CheckoutCompleted]'

        def self.handles?(event_type)
          event_type == 'checkout.session.completed'
        end

        protected

        def process
          session = @data_object

          # Skip one-time payments
          unless session.subscription
            billing_logger.info 'Checkout session has no subscription (one-time payment)',
              {
                session_id: session.id,
                mode: session.mode,
              }
            return :skipped
          end

          # Expand subscription to get full details
          subscription = Stripe::Subscription.retrieve(session.subscription)
          metadata     = subscription.metadata

          customer_extid = metadata['customer_extid']
          unless customer_extid
            billing_logger.warn 'No customer_extid in subscription metadata',
              {
                subscription_id: subscription.id,
              }
            return :skipped
          end

          unless valid_identifier?(customer_extid)
            billing_logger.warn 'Invalid customer_extid format in subscription metadata',
              {
                subscription_id: subscription.id,
                customer_extid: customer_extid.to_s[0, 50], # Truncate for safety
              }
            return :skipped
          end

          customer = load_customer(customer_extid)
          return :not_found unless customer

          # Find the specific org that initiated checkout (from subscription metadata)
          # Fall back to customer's default org for legacy/manual subscriptions
          org = find_target_organization(customer, metadata)
          return :not_found unless org

          # Idempotency: Check if already processed (same org + same subscription)
          if org.stripe_subscription_id == subscription.id
            reconcile_federation_identity(org, customer, subscription)
            billing_logger.info 'Checkout already processed (idempotent replay)',
              {
                orgid: org.objid,
                subscription_id: subscription.id,
              }
            return :success
          end

          # Replacement detection (issue #2605).
          #
          # A DIFFERENT, non-empty stored subscription id means this completed
          # checkout is about to REPLACE an existing live subscription. Overwriting
          # org.stripe_subscription_id silently would orphan the previous Stripe
          # subscription (still live, still charging) — a duplicate-charge hazard.
          #
          # Distinguish a legitimate replacement (the stored subscription is
          # winding down — e.g. the currency-migration graceful path set
          # cancel_at_period_end before this new checkout) from an anomalous
          # duplicate (the stored subscription is still genuinely active, so a
          # second checkout produced a distinct, still-charging subscription).
          #
          # Policy for the anomalous case: STILL apply the update below so we do
          # not silently discard the state of the subscription the customer just
          # paid for, but log LOUDLY (error) with BOTH subscription ids and the
          # org id so the orphaned subscription can be reconciled (canceled /
          # refunded) by an operator.
          previous_subscription_id = org.stripe_subscription_id
          if previous_subscription_id.to_s.length.positive?
            if existing_subscription_winding_down?(previous_subscription_id)
              billing_logger.info 'Replacing winding-down subscription at checkout completion',
                {
                  orgid: org.objid,
                  previous_subscription_id: previous_subscription_id,
                  new_subscription_id: subscription.id,
                }
            else
              billing_logger.error 'Duplicate active subscription detected at checkout completion — orphaned subscription requires reconciliation',
                {
                  orgid: org.objid,
                  previous_subscription_id: previous_subscription_id,
                  new_subscription_id: subscription.id,
                  customer_extid: customer_extid,
                }
            end
          end

          org.update_from_stripe_subscription(subscription)

          reconcile_federation_identity(org, customer, subscription)

          billing_logger.info 'Checkout completed - organization subscription activated',
            {
              orgid: org.objid,
              subscription_id: subscription.id,
              customer_extid: customer_extid,
            }

          # Future: Send welcome notification unless skip_notifications?
          :success
        end

        private

        # Determine whether an existing (stored) subscription is winding down —
        # scheduled to cancel at period end, or already canceled/expired. Used to
        # tell a legitimate replacement (currency migration graceful path, or
        # resubscribe-after-cancel) apart from an anomalous duplicate where the
        # stored subscription is still genuinely active.
        #
        # On any Stripe error, returns false (treat as still-active) so the
        # caller takes the louder, safer "duplicate active" error path.
        #
        # @param subscription_id [String] The existing stored Stripe subscription id
        # @return [Boolean]
        def existing_subscription_winding_down?(subscription_id)
          existing = Stripe::Subscription.retrieve(subscription_id)
          existing.cancel_at_period_end == true ||
            %w[canceled incomplete_expired].include?(existing.status.to_s)
        rescue Stripe::StripeError => ex
          billing_logger.warn 'Could not retrieve existing subscription during replacement detection',
            {
              subscription_id: subscription_id,
              error: ex.message,
            }
          false
        end

        def valid_identifier?(value)
          return false unless value.is_a?(String) && value.length <= 255

          value.match?(UUID_PATTERN) || value.match?(EXTID_PATTERN) || value.match?(EMAIL_PATTERN)
        end

        def load_customer(customer_extid)
          customer = Onetime::Customer.find_by_extid(customer_extid)
          unless customer
            billing_logger.error 'Customer not found', { customer_extid: customer_extid }
          end
          customer
        end

        def reconcile_federation_identity(org, customer, subscription)
          desired = Onetime::Utils::EmailHash.for_account(org.owner)
          unless org.email_hash.to_s == desired.to_s
            org.compute_email_hash!
            org.save
          end

          stripe_id = subscription.customer
          return if stripe_id.to_s.empty?

          stripe_customer = Stripe::Customer.retrieve(stripe_id)
          metadata = stripe_customer.metadata
          # A new checkout carries the identity captured at creation. For
          # legacy subscriptions establish it once from the local account.
          snapshot = subscription.metadata['account_email_hash']
          identity = snapshot || metadata['account_email_hash'] || Onetime::Utils::EmailHash.for_account(customer)
          identity = nil unless /\A[0-9a-f]{32}\z/.match?(identity.to_s)
          return if metadata['account_email_hash'].to_s == identity.to_s && metadata['email_hash'].to_s.empty?

          # Stripe merges individual metadata keys; an empty value removes one.
          Stripe::Customer.update(stripe_id, metadata: { 'account_email_hash' => identity.to_s, 'email_hash' => '' })
        end

        # Find the target organization for this checkout
        #
        # All four steps live in Billing::CheckoutTargetResolver, shared with
        # Billing::Logic::Welcome::ProcessCheckoutSession, which processes the
        # same checkout and must not disagree about its target. That module
        # documents why ownership is required at step 3 and nowhere else, why
        # archived status is rejected at step 1 but not at step 2, and why
        # step 4 creates twice before giving up.
        #
        # Step 4 used to live here, and the redirect twin had its own — this
        # path ran Auth::Operations::EnsureDefaultWorkspace first and the
        # redirect never did, so the same checkout got a different workspace
        # name and a different federated-subscription outcome depending on
        # which surface handled it. Both now share
        # {CheckoutTargetResolver.create_checkout_workspace}, which declines
        # the federation claim on both rather than making it on both: this
        # handler is holding a paid local subscription it applies moments
        # later, so claiming the customer's cross-region pending record here
        # would destroy it to deliver a benefit they already have (#4212).
        #
        # @param customer [Onetime::Customer] The customer
        # @param metadata [Stripe::StripeObject] Subscription metadata
        # @return [Onetime::Organization, nil] The target organization
        # @raise [Onetime::Problem] from
        #   {CheckoutTargetResolver.create_checkout_workspace} when the winner
        #   of the stripe_customer_id claim cannot be loaded. Intentionally
        #   unrescued — it escapes process's [:skipped, :not_found, :success]
        #   return contract so the event is retried rather than this handler
        #   minting a duplicate workspace: a 500 to Stripe on the sync
        #   fallback path, a reject into BillingWorker's retry queue on the
        #   async path.
        def find_target_organization(customer, metadata)
          stripe_customer_id = @data_object&.customer

          org = ::Billing::CheckoutTargetResolver.resolve(
            customer: customer,
            metadata: metadata,
            stripe_customer_id: stripe_customer_id,
            logger: billing_logger,
            label: LOG_LABEL,
          )
          return org if org

          # 4. Create.
          billing_logger.warn "#{LOG_LABEL} Creating default org during checkout (unexpected)",
            { customer_extid: customer.extid }
          ::Billing::CheckoutTargetResolver.create_checkout_workspace(
            customer,
            logger: billing_logger,
            label: LOG_LABEL,
            stripe_customer_id: stripe_customer_id,
          )
        end
      end
    end
  end
end
