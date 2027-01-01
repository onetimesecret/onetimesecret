# frozen_string_literal: true

require 'onetime/utils/email_hash'
require_relative '../models/pending_federated_subscription'
require_relative 'apply_subscription_to_org'

module Billing
  module Operations
    class ReconcileFederatedDeletion
      def self.call(subscription_id, run: false)
        subscription = Stripe::Subscription.retrieve(subscription_id)
        raise ArgumentError, 'Subscription is not canceled' unless subscription.status == 'canceled'

        customer = Stripe::Customer.retrieve(subscription.customer)
        identity = Onetime::Utils::EmailHash.subscription_identity(subscription, customer)
        raise ArgumentError, 'No verified federation identity; check customer backfill' unless identity

        Billing::PendingFederatedSubscription.with_federation_lock(identity, wait: 5) do
          # A later subscription can already have restored access. Include all
          # statuses so a paused or delinquent replacement is not downgraded.
          subscriptions = Stripe::Subscription.list(customer: subscription.customer, status: 'all', limit: 100)
          if subscriptions.auto_paging_each.any? { |sub| !%w[canceled incomplete_expired].include?(sub.status) }
            next 'Skipped: customer has a non-terminal subscription'
          end

          orgs    = Onetime::Organization.find_federated_by_email_hash(identity)
          pending = Billing::PendingFederatedSubscription.find_by_email_hash(identity)
          if run
            orgs.each do |org|
              ApplySubscriptionToOrg.apply_free_tier(org, owner: false, save: false)
              org.mark_subscription_synced!(version: Billing::PendingFederatedSubscription.next_sync_version)
              org.save
            end
            # A region can still have a paid snapshot waiting for its first workspace.
            if pending && !pending.destroy_if_unchanged!
              raise 'Pending subscription changed during reconciliation; retry'
            end

            # An event of this subscription that is still being retried must
            # not restore the plan.
            Billing::PendingFederatedSubscription.record_applied_event(subscription_id, nil, ended: true)
          end
          "#{run ? 'Reconciled' : 'Would reconcile'} #{orgs.size} federated workspaces#{' and one pending record' if pending} for #{subscription_id}"
        end
      end
    end
  end
end
