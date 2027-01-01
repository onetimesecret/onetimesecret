# apps/web/billing/operations/webhook_handlers/subscription_federation.rb
#
# frozen_string_literal: true

require 'onetime/utils/email_hash'
require_relative '../../metadata'
require_relative '../../lib/federated_plan_resolver'
require_relative '../../models/pending_federated_subscription'
require_relative '../apply_subscription_to_org'
require_relative 'federation_support'

module Billing
  module Operations
    module WebhookHandlers
      # SubscriptionFederation - Mixin for cross-region subscription federation
      #
      # Provides two-path matching for webhook handlers:
      #
      # Path 1 (Owner): Match by stripe_customer_id
      #   - Organization has direct link to Stripe customer
      #   - Authoritative source, always updated
      #
      # Path 2 (Federated): Match by email_hash
      #   - Organization has matching hash but no stripe_customer_id
      #   - Receives subscription benefits passively
      #   - Marked with subscription_federated_at for UX notification
      #
      # Federation uses the account identity recorded by checkout or reconciled
      # by the local backfill for a legacy subscription.
      #
      # @see https://github.com/onetimesecret/onetimesecret/issues/2471
      #
      module SubscriptionFederation
        include Onetime::LoggerMethods
        include FederationSupport

        # How long a webhook waits for the per-hash federation lock while a
        # claim or another webhook has it. On timeout the handler raises,
        # and the billing worker retries the event with backoff.
        FEDERATION_LOCK_WAIT = 5.0

        private

        # Path 1: Find owner organization by direct stripe_customer_id link
        #
        # @param stripe_customer_id [String] Stripe customer ID
        # @return [Onetime::Organization, nil] Owner organization or nil
        #
        def find_owner_org(stripe_customer_id)
          return nil if stripe_customer_id.to_s.empty?

          Onetime::Organization.find_by_stripe_customer_id(stripe_customer_id)
        end

        # Path 2: Find organizations with matching email_hash that don't own a subscription
        #
        # These are "federated" orgs - they have the same billing email as the
        # subscription owner in a different region, but don't have a direct
        # Stripe customer link.
        #
        # @param email_hash [String] HMAC hash of email from Stripe metadata
        # @param exclude_org [Onetime::Organization, nil] Organization to exclude (typically owner)
        # @return [Array<Onetime::Organization>] Non-owner orgs with matching hash
        #
        def find_federated_orgs(email_hash, exclude_org: nil)
          return [] if email_hash.to_s.empty?

          # Use the dedicated finder that only returns non-owner orgs
          orgs = Onetime::Organization.find_federated_by_email_hash(email_hash)
          return [] unless orgs.is_a?(Array)

          # Exclude the specified org if provided (typically the owner, but should
          # already be filtered out by find_federated_by_email_hash)
          if exclude_org
            orgs.reject { |org| org.objid == exclude_org.objid }
          else
            orgs
          end
        end

        # Update federated organization with subscription data
        #
        # IMPORTANT: Federated orgs do NOT get stripe_customer_id or stripe_subscription_id.
        # They only receive subscription status/plan fields. The absence of stripe_customer_id
        # is what distinguishes federated orgs from owners.
        #
        # Marks the organization as federated (if first time) and updates
        # subscription status fields from the Stripe subscription.
        #
        # Also records an internal note on the Stripe Customer for visibility
        # into cross-region federation events.
        #
        # A workspace whose owner must prove mailbox control first
        # (#federation_deferred_for?) receives nothing: the subscription is
        # stored as the pending record instead, for the claim that runs once
        # the owner is verified (#4754 review, F3).
        #
        # @param org [Onetime::Organization] Organization to update
        # @param subscription [Stripe::Subscription] Stripe subscription
        # @return [Boolean] True if this was the first federation (for notification)
        #
        def update_federated_org(org, subscription)
          # A lapse is not deferred for a workspace that already has the plan:
          # its status is no longer an eligible one by now (#record_lapse), and
          # a downgrade that comes with it must still reach the workspace. The
          # owner's mailbox was proven when the workspace was matched
          # (Organization.find_federated_by_email_hash).
          lapse_of_own_plan = !delivers_benefit?(subscription) && federated_plan?(org)

          if !lapse_of_own_plan && federation_deferred_for?(org)
            defer_federated_update(org, subscription)
            return false
          end

          first_federation = !org.subscription_federated?

          # Delegate field-setting to shared operation (federated path:
          # status + plan + complimentary, but NOT stripe IDs).
          # save: false because we set additional fields below before saving.
          # The override is the plan of the current price, resolved before the
          # lock was taken. nil leaves the plan to the subscription metadata.
          Billing::Operations::ApplySubscriptionToOrg.call(
            org,
            subscription,
            owner: false,
            save: false,
            planid_override: @federation_plan_id,
          )

          # Mark as federated if first time
          org.mark_subscription_federated! if first_federation

          # This event's state is now applied in full (the call above
          # materialized the entitlements). The marker lets a later re-claim
          # recognise a pending record stored before this sync as stale
          # even when retiring it below fails (#4735 review, F8).
          mark_federated_sync!(org)

          org.save

          # The org now carries this event's state directly, so a pending
          # record for the same hash is a stale snapshot (left when a claim
          # saved the org but failed to destroy it, or written by a webhook
          # that looked the org up before it existed). Retire it here rather
          # than let a later re-claim replay it over this update (#4735).
          discard_superseded_pending(org)

          # Record federation event on Stripe Customer for visibility
          queue_federation_note(subscription, org, first_federation)

          first_federation
        end

        # Does the subscription's status still deliver its plan?
        def delivers_benefit?(subscription)
          Billing::PendingFederatedSubscription::BENEFIT_STATUSES.include?(subscription.status.to_s)
        end

        # Record a status that delivers no plan (unpaid, paused, ...) before
        # the plan is looked up, so that neither Stripe nor a plan missing from
        # the catalog can delay the loss of eligibility.
        #
        # The event then continues as any other and applies the plan too: a
        # lapse can be the first event after a downgrade. If that fails the
        # event is retried, and because it is recorded here, an earlier event
        # cannot restore the eligible status in the meantime.
        def record_lapse(subscription, email_hash, owner_org)
          return if email_hash.to_s.empty? || delivers_benefit?(subscription)

          with_federation_lock(email_hash) do
            next if federated_event_superseded?(subscription, email_hash)
            # A lapse already recorded in this second has removed eligibility.
            # Keep its price marker until the second event wins the tie.
            next if Billing::PendingFederatedSubscription.lapse_recorded?(subscription.id, @event&.created)

            find_federated_orgs(email_hash, exclude_org: owner_org).each do |org|
              next unless federated_plan?(org)

              org.subscription_status = subscription.status
              mark_federated_sync!(org)
              org.save
            end

            pending = Billing::PendingFederatedSubscription.find_by_email_hash(email_hash)
            if pending
              pending.subscription_status = subscription.status
              pending.save
            end

            record_federated_event(subscription, email_hash)
          end
        end

        # Has the workspace a plan from a shared subscription, whether or not
        # its status is still an eligible one?
        def federated_plan?(org)
          org.subscription_federated? &&
            !org.planid.to_s.empty? &&
            org.planid.to_s != Billing::Metadata::FREE_PLAN_ID
        end

        # Record the direct sync just applied to org: the time, and a fresh
        # position in the federation sync order, so every pending record
        # stored before it reads as superseded.
        #
        # @param org [Onetime::Organization]
        def mark_federated_sync!(org)
          org.mark_subscription_synced!(version: Billing::PendingFederatedSubscription.next_sync_version)
        end

        # Must this workspace wait for its owner's mailbox proof before it
        # receives a federated subscription? Without this check a workspace
        # whose claim was deferred received the same subscription here as
        # soon as it had an email_hash, from the backfill command or from
        # creation on an earlier release (#4754 review, F3). The rule is
        # Billing::PendingFederatedSubscription.awaiting_mailbox_proof?,
        # which the claim's retire step reads too.
        #
        # @param org [Onetime::Organization]
        # @return [Boolean]
        def federation_deferred_for?(org)
          Billing::PendingFederatedSubscription.awaiting_mailbox_proof?(org)
        end

        # Keep the subscription for a deferred workspace as the pending record
        # (newest state wins) instead of applying it. The org is not written.
        #
        # @param org [Onetime::Organization] the deferred workspace
        # @param subscription [Stripe::Subscription]
        def defer_federated_update(org, subscription)
          email_hash = @federation_email_hash.to_s
          email_hash = org.email_hash.to_s if email_hash.empty?
          store_pending_federation(email_hash, subscription, @federation_stripe_customer)

          billing_logger.info '[SubscriptionFederation] Federated subscription deferred until the workspace owner proves mailbox control',
            org: org.extid,
            subscription_id: subscription.id,
            status: subscription.status
        end

        # Best-effort: the org update is the record of truth and has already
        # been saved; a failure here is logged, never raised.
        #
        # Retires only a record the org now supersedes (stored before this
        # sync) and only the copy that was read. Runs under the federation
        # lock, as every pending writer does.
        #
        # @param org [Onetime::Organization] Federated organization just synced
        # @param keep_for_deferred [Boolean] leave the record when another
        #   workspace for the hash is deferred (see
        #   Billing::PendingFederatedSubscription#retire_for!). A cancellation
        #   passes false: it ends the subscription for every workspace,
        #   deferred or not.
        def discard_superseded_pending(org, keep_for_deferred: true)
          pending = Billing::PendingFederatedSubscription.find_by_email_hash(org.email_hash)
          return unless pending
          return unless pending.superseded_by?(org)
          return unless pending.retire_for!(org, keep_for_deferred: keep_for_deferred)

          billing_logger.info '[SubscriptionFederation] Retired pending record superseded by direct sync',
            org: org.extid,
            email_hash: org.email_hash
        rescue StandardError => ex
          billing_logger.warn '[SubscriptionFederation] Failed to retire superseded pending record',
            org: org.extid,
            error: ex.message
        end

        # Send the federation note after the federation lock is released
        # when called from #process_with_federation (it is a Stripe API call,
        # and the lock should be held for local writes only); right away
        # otherwise.
        def queue_federation_note(subscription, org, first_federation)
          if @queued_federation_notes
            @queued_federation_notes << [subscription, org, first_federation]
          else
            record_federation_note(subscription, org, first_federation)
          end
        end

        # Record federation event on Stripe Customer via metadata
        #
        # Adds metadata to the Stripe Customer record documenting the cross-region
        # federation. This provides visibility for support and debugging.
        #
        # ## Why metadata instead of "internal notes"?
        #
        # Stripe does not provide an API endpoint for adding internal notes to
        # customer records. The Dashboard's "Internal notes" feature is UI-only.
        # Updating metadata via `Stripe::Customer.update` is the recommended
        # programmatic approach for attaching custom data.
        #
        # ## Visibility
        #
        # - **Events/Webhooks**: Metadata changes fire `customer.updated` events
        #   with `previous_attributes` showing what changed. Fully captured in
        #   webhooks and the Events API.
        # - **Dashboard caveat**: Metadata changes via API may not appear in the
        #   Dashboard's "Recent activity" feed the same way manually-added notes
        #   do. The Dashboard activity feed and API events are different systems.
        #
        # @see https://docs.stripe.com/changelog/clover/2025-11-17/thin-events-changes
        #
        # @param subscription [Stripe::Subscription] Stripe subscription
        # @param org [Onetime::Organization] Federated organization
        # @param first_federation [Boolean] Whether this was the initial federation
        #
        def record_federation_note(subscription, org, first_federation)
          stripe_customer_id = subscription.customer
          return if stripe_customer_id.to_s.empty?

          local_region = Billing::Metadata.current_region
          plan_id      = org.planid || 'unresolved'
          event_type   = first_federation ? 'initial' : 'update'

          # Build federation note with key details for future debugging
          note = {
            'last_federation_region' => local_region,
            'last_federation_org' => org.extid,
            'last_federation_plan' => plan_id,
            'last_federation_type' => event_type,
            'last_federation_at' => Time.now.utc.iso8601,
          }

          # Stripe's Customer.update merges provided keys with existing
          # metadata server-side — no need to retrieve first.
          Stripe::Customer.update(stripe_customer_id, metadata: note)

          billing_logger.info '[SubscriptionFederation] Recorded federation note on Stripe Customer',
            stripe_customer_id: stripe_customer_id,
            federation_note: note
        rescue Stripe::StripeError => ex
          # Don't fail the federation if note recording fails - it's informational
          billing_logger.warn '[SubscriptionFederation] Failed to record federation note',
            stripe_customer_id: stripe_customer_id,
            error: ex.message
        end

        # Process subscription event with two-path matching
        #
        # Convenience method that implements the common pattern for subscription
        # handlers: find owner, update owner, then find and update federated orgs.
        #
        # @param subscription [Stripe::Subscription] Stripe subscription object
        # @param ended [Boolean] The event ends the subscription. It is always
        #   applied, needs no plan, and no other event of the subscription is
        #   after it.
        # @yield [org, is_owner] Block called for each matching org
        # @yieldparam org [Onetime::Organization] Matching organization
        # @yieldparam is_owner [Boolean] True if this is the owner org
        # @return [Symbol] :success, :owner_only, :federated_only,
        #   :pending_stored, :superseded or :stripe_error
        #
        def process_with_federation(subscription, ended: false, &)
          stripe_customer_id = subscription.customer
          stripe_customer    = retrieve_stripe_customer(stripe_customer_id)
          return :stripe_error unless stripe_customer

          email_hash = Onetime::Utils::EmailHash.subscription_identity(subscription, stripe_customer)

          found_any = false

          # Path 1: Owner (direct link)
          owner_org = find_owner_org(stripe_customer_id)
          if owner_org
            found_any = true
            yield owner_org, true if block_given?
          end

          # Path 2 runs under the per-hash federation lock that the deferred
          # claim also takes (#4754 review, F1/F2). The lookup, the writes
          # and the no-match store happen together: a claim cannot complete
          # between this webhook finding no workspace and storing its
          # snapshot, and cannot write over an org this webhook just synced.
          @federation_stripe_customer = stripe_customer
          @federation_email_hash      = email_hash
          @queued_federation_notes    = []
          @federation_event_ended     = ended

          # Also checked under the lock, which is what decides. Here it saves
          # an outdated event the Stripe call, and the retries if that fails.
          return superseded_outcome(subscription, owner_org) if federated_event_superseded?(subscription, email_hash)

          record_lapse(subscription, email_hash, owner_org) unless ended

          # Resolved after the owner path, which must not depend on it, and
          # before the lock, because it can call the Stripe API. Without an
          # email_hash there is no federated org or pending record to write.
          @federation_plan_id = if !ended && !email_hash.to_s.empty?
                                  Billing::FederatedPlanResolver.resolve_from_price(subscription)
                                end

          outcome = with_current_federated_price(subscription, email_hash, owner_org) do
            result = process_federated_orgs(subscription, stripe_customer, email_hash, owner_org, found_any, &)
            record_federated_event(subscription, email_hash)
            result
          end

          flush_federation_notes
          outcome
        ensure
          @queued_federation_notes = nil
        end

        # Has a later event for this subscription been applied to the federated
        # workspaces and the pending record? An event that failed on the
        # product lookup is retried with the state it was sent with, and must
        # not undo a cancellation or a lapse applied in between.
        def federated_event_superseded?(subscription, email_hash)
          return false if @federation_event_ended || email_hash.to_s.empty?

          Billing::PendingFederatedSubscription.event_superseded?(subscription.id, @event&.created, subscription.status)
        end

        def record_federated_event(subscription, email_hash)
          return if email_hash.to_s.empty?

          Billing::PendingFederatedSubscription.record_applied_event(
            subscription.id,
            @event&.created,
            subscription.status,
            ended: @federation_event_ended,
            price_id: @federation_event_ended ? nil : federated_price_id(subscription),
            event_id: @event&.id,
          )
        end

        def federated_price_id(subscription)
          item = subscription.items&.data&.first
          item && item[:price]&.id
        end

        # Resolve a tie outside the lock. A write during the Stripe request
        # invalidates that answer, so compare the marker again before applying.
        def with_current_federated_price(subscription, email_hash, owner_org, &)
          return with_federation_lock(email_hash, &) if @federation_event_ended || email_hash.to_s.empty?

          price_id = federated_price_id(subscription)
          checked  = nil
          loop do
            conflict = with_federation_lock(email_hash) do
              return superseded_outcome(subscription, owner_org) if federated_event_superseded?(subscription, email_hash)

              marker = Billing::PendingFederatedSubscription.conflicting_price_event(subscription.id, @event&.created, price_id)
              return yield if marker.nil? || marker == checked

              marker
            end

            current = Stripe::Subscription.retrieve(subscription.id)
            unless current.status == subscription.status && federated_price_id(current) == price_id
              return superseded_outcome(subscription, owner_org)
            end

            checked = conflict
          end
        end

        def superseded_outcome(subscription, owner_org)
          billing_logger.info '[SubscriptionFederation] Skipped an event older than the last one applied',
            subscription_id: subscription.id,
            event_id: @event&.id,
            event_type: @event&.type,
            status: subscription.status

          owner_org ? :owner_only : :superseded
        end

        # Path 2 of #process_with_federation, holding the federation lock.
        def process_federated_orgs(subscription, stripe_customer, email_hash, owner_org, found_any)
          # Path 2: Federated orgs (matching hash, no direct link)
          federated = find_federated_orgs(email_hash, exclude_org: owner_org)
          federated.each do |org|
            found_any = true
            yield org, false if block_given?
          end

          unless found_any
            # No account exists yet - store for future matching
            pending = store_pending_federation(email_hash, subscription, stripe_customer)

            # Storing a pending record is a deferral, not a resolution: nothing
            # is upgraded until an account shows up in this region (and nothing
            # ever will if the hash is missing, which is what pending_stored
            # false records here). Log it so the deferral is greppable.
            log_federation_no_match(
              subscription: subscription,
              reason: FederationSupport::REASON_NO_ORG_MATCH,
              email_hash: email_hash,
              pending_stored: !pending.nil?,
            )

            return :pending_stored
          end

          return :owner_only if owner_org && federated.empty?
          return :federated_only if owner_org.nil? && federated.any?

          :success
        end

        # Hold the federation lock for email_hash around the block. Without a
        # hash there is nothing to match or store, so no lock is needed.
        #
        # @raise [Billing::PendingFederatedSubscription::FederationLockTimeout]
        #   when a claim or another webhook keeps the lock past
        #   FEDERATION_LOCK_WAIT; the billing worker retries the event
        def with_federation_lock(email_hash, &)
          return yield if email_hash.to_s.empty?

          Billing::PendingFederatedSubscription.with_federation_lock(email_hash, wait: FEDERATION_LOCK_WAIT, &)
        end

        def flush_federation_notes
          notes                    = @queued_federation_notes || []
          @queued_federation_notes = nil
          notes.each { |subscription, org, first| record_federation_note(subscription, org, first) }
        end

        # Retrieve Stripe customer with error handling
        #
        # Wraps Stripe::Customer.retrieve with proper error handling and logging.
        # Returns nil on failure rather than raising, allowing graceful degradation.
        #
        # @param stripe_customer_id [String] Stripe customer ID
        # @return [Stripe::Customer, nil] Customer object or nil on error
        #
        def retrieve_stripe_customer(stripe_customer_id)
          Stripe::Customer.retrieve(stripe_customer_id)
        rescue Stripe::InvalidRequestError => ex
          OT.le "[SubscriptionFederation] Customer not found: #{stripe_customer_id} - #{ex.message}"
          nil
        rescue Stripe::StripeError => ex
          OT.le "[SubscriptionFederation] Stripe error retrieving customer #{stripe_customer_id}: #{ex.message}"
          nil
        end

        # Store subscription data for future account creation matching
        #
        # When a webhook fires but no account exists in this region, we store
        # the subscription state (NOT PII) keyed by email_hash. When the user
        # later creates an account and verifies their email, we match by hash
        # and apply the benefits.
        #
        # @param email_hash [String] HMAC hash from Stripe customer metadata
        # @param subscription [Stripe::Subscription] Stripe subscription
        # @param stripe_customer [Stripe::Customer] Stripe customer (for region)
        # @return [Billing::PendingFederatedSubscription, nil]
        #
        def store_pending_federation(email_hash, subscription, stripe_customer)
          return nil if email_hash.to_s.empty?

          region = stripe_customer&.metadata&.[]('region')

          Billing::PendingFederatedSubscription.store_from_webhook(
            email_hash: email_hash,
            subscription: subscription,
            region: region,
            source_stripe_event_id: @event&.id,
            price_plan_id: @federation_plan_id,
          )
        end
      end
    end
  end
end
