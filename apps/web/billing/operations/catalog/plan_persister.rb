# apps/web/billing/operations/catalog/plan_persister.rb
#
# frozen_string_literal: true

module Billing
  module Operations
    module Catalog
      # Persistence helpers for Stripe-to-Redis plan synchronization.
      #
      # Handles:
      # - Upsert from Stripe data (create or update)
      # - Stale plan pruning (soft-delete)
      # - Cache rebuild (price_id lookup index)
      # - Sync timestamp updates
      #
      # @example Upsert a plan from Stripe data
      #   PlanPersister.upsert_from_stripe_data(plan_data)
      #
      # @example Prune plans not in current sync
      #   PlanPersister.prune_stale_plans(current_ids)
      #
      module PlanPersister
        extend self

        # Does this limit value mean "no limit"?
        #
        # DataExtractor hands over Float::INFINITY for the Stripe metadata
        # value "-1" (Metadata.normalize_limit), and the old `value == -1`
        # test never matched it, so plan.limits received "Infinity" — a
        # spelling no reader understood (`"Infinity".to_i` is 0). Every
        # spelling of unlimited is persisted as the canonical 'unlimited',
        # decided by the same parser every limit READER uses.
        #
        # @param value [Integer, Float, String, nil]
        # @return [Boolean]
        def unlimited_limit?(value)
          Onetime::Models::Features::WithEntitlements.parse_limit_value(value) == Float::INFINITY
        end

        # Upsert single plan from Stripe data
        #
        # Creates a new plan if it doesn't exist, or updates an existing one.
        # This pattern avoids the empty catalog window that occurs with clear+rebuild.
        #
        # @param plan_data [Hash] Plan data from extract_plan_data or webhook payload
        # @return [Plan] The upserted plan instance
        # rubocop:disable Metrics/PerceivedComplexity
        def upsert_from_stripe_data(plan_data)
          plan_id = plan_data[:plan_id]

          # Load existing or create new - handle missing entries gracefully
          existing = begin
            loaded = Billing::Plan.load(plan_id)
            loaded if loaded&.exists?
          rescue Familia::NoIdentifier
            # Plan hash missing but instances entry persisted - treat as new
            nil
          end

          # Check for stale update (out-of-order webhook delivery)
          # Only skip if BOTH timestamps are valid (> 0) AND the Stripe product
          # is the same. When stripe_product_id differs (cross-region replacement),
          # bypass the stale check so the new product always wins.
          # NOTE: nil == nil is true in Ruby - plans without a stripe_product_id
          # (e.g., config-only plans created before this field existed) are treated
          # as "same product", so the stale check still applies. This is the correct
          # safe default, avoiding accidental overwrites when product provenance is
          # unknown.
          if existing && plan_data[:stripe_updated_at]
            same_product     = existing.stripe_product_id == plan_data[:stripe_product_id]
            incoming_updated = plan_data[:stripe_updated_at].to_i
            existing_updated = existing.stripe_updated_at.to_i

            if same_product && incoming_updated > 0 && existing_updated > 0 && incoming_updated <= existing_updated
              OT.ld "[PlanPersister] Skipping stale update for #{plan_id} " \
                    "(same_product: #{same_product}, incoming: #{incoming_updated}, existing: #{existing_updated})"
              # The timestamp is the product's. Stripe does not change it when a
              # price is added, so an interval without a price is still filled.
              store_prices(existing, plan_data, only_missing: true)
              return existing
            end
          end

          plan             = existing || Billing::Plan.new(plan_id: plan_id)
          previous_product = existing&.stripe_product_id

          # Apply family-level scalar fields from plan_data
          plan.stripe_product_id  = plan_data[:stripe_product_id]
          plan.name               = plan_data[:name]
          plan.tier               = plan_data[:tier]
          plan.currency           = plan_data[:currency]
          plan.region             = plan_data[:region]
          plan.tenancy            = plan_data[:tenancy]
          plan.display_order      = plan_data[:display_order]
          plan.show_on_plans_page = plan_data[:show_on_plans_page]
          plan.description        = plan_data[:description]
          plan.plan_code          = plan_data[:plan_code]
          plan.is_popular         = plan_data[:is_popular]
          plan.plan_name_label    = plan_data[:plan_name_label]
          plan.includes_plan      = plan_data[:includes_plan]
          # A complimentary price says nothing about whether the plan is for sale
          complimentary           = complimentary_only?(plan_data)
          plan.active             = plan_data[:active] unless existing && complimentary
          plan.last_synced_at     = Time.now.to_i.to_s

          # Store stripe_updated_at for future stale update comparison. Not for a
          # complimentary price: the price that is for sale can follow with the
          # same product timestamp, and must not count as stale. The timestamp of
          # another product says nothing about this one, so it is reset.
          if !complimentary
            plan.stripe_updated_at = plan_data[:stripe_updated_at] || Time.now.to_i.to_s
          elsif previous_product != plan_data[:stripe_product_id]
            plan.stripe_updated_at = '0'
          end

          # Save scalar fields before writing collections (sets, hashkeys)
          # which write directly to Redis and expect the parent to exist.
          unless plan.save
            OT.le "[PlanPersister] Save FAILED for plan: #{plan_id}",
              {
                existing: !existing.nil?,
                region: plan_data[:region],
                stripe_product_id: plan_data[:stripe_product_id],
              }
            return plan
          end

          # Populate collections after save (these write directly to Redis)
          plan.entitlements.clear
          plan_data[:entitlements]&.each { |ent| plan.entitlements.add(ent) }

          plan.features.clear
          plan_data[:features]&.each { |feat| plan.features.add(feat) }

          plan.limits.clear
          plan_data[:limits]&.each do |resource, value|
            key              = "#{resource}.max"
            plan.limits[key] = unlimited_limit?(value) ? 'unlimited' : value.to_s
          end

          # Merge prices into hashkey (interval => JSON price data)
          # For updates, merge new intervals with existing; for new plans, set all
          store_prices(plan, plan_data)

          # Store Stripe data snapshot for recovery
          if plan_data[:stripe_snapshot]
            plan.stripe_data_snapshot.value = plan_data[:stripe_snapshot].to_json
          end

          action = existing ? 'Updated' : 'Created'
          OT.ld "[PlanPersister] #{action} plan: #{plan_id}"

          plan
        end
        # rubocop:enable Metrics/PerceivedComplexity

        # Write the prices of plan_data to the plan
        #
        # Prices for sale are kept per interval in `prices`. Complimentary
        # prices are kept by price ID in `complimentary_prices`, so that a
        # subscription on one still resolves to its plan while checkout never
        # selects it.
        #
        # Catalogs cached by earlier releases can have a complimentary price in
        # `prices`. It is moved first, which frees the interval.
        #
        # @param plan [Billing::Plan] Persisted plan
        # @param plan_data [Hash] Plan data with :prices and :complimentary_prices
        # @param only_missing [Boolean] Leave intervals that have a price as they
        #   are, and add only active prices in the plan's currency
        # @return [void]
        def store_prices(plan, plan_data, only_missing: false)
          complimentary = plan_data[:complimentary_prices] || {}

          plan.raw_prices_hash.each do |interval, price_data|
            price_id = price_data['stripe_price_id']
            next unless complimentary.key?(price_id) || Billing::Plan.complimentary_price_data?(price_data)

            plan.complimentary_prices[price_id] = price_data.to_json if price_id
            plan.prices.remove(interval)
          end
          plan.clear_prices_memo

          complimentary.each do |price_id, price_data|
            plan.complimentary_prices[price_id] = price_data.to_json
          end

          plan_data[:prices]&.each do |interval, price_data|
            next if only_missing && !fills_gap?(plan, interval, price_data)

            plan.prices[interval.to_s] = price_data.to_json
            # The marker can be taken off a price in Stripe
            plan.complimentary_prices.remove(price_data[:stripe_price_id]) if price_data[:stripe_price_id]
          end

          # Clear memoization cache so prices_hash reflects new data
          plan.clear_prices_memo
        end

        def fills_gap?(plan, interval, price_data)
          return false if plan.price_for(interval) || price_data[:active].to_s != 'true'
          return true if plan.currency.to_s.empty? || price_data[:currency].to_s.casecmp?(plan.currency.to_s)

          OT.lw '[PlanPersister] Price not added: its currency is not the currency of the plan',
            {
              plan_id: plan.plan_id,
              interval: interval,
              stripe_price_id: price_data[:stripe_price_id],
              price_currency: price_data[:currency],
              plan_currency: plan.currency,
            }
          false
        end

        def complimentary_only?(plan_data)
          plan_data[:prices].to_h.empty? && plan_data[:complimentary_prices].to_h.any?
        end

        # Remove plans not in current Stripe catalog
        #
        # Uses soft-delete pattern - marks plans as inactive rather than destroying.
        # Handles missing entries gracefully by removing orphaned instances entries.
        #
        # @param current_plan_ids [Array<String>] Plan IDs currently in Stripe catalog
        # @return [Integer] Number of plans marked stale or cleaned up
        def prune_stale_plans(current_plan_ids)
          all_cached_ids = Billing::Plan.instances.to_a
          stale_ids      = all_cached_ids - current_plan_ids
          pruned_count   = 0

          stale_ids.each do |plan_id|
            plan = Billing::Plan.load(plan_id)

            if plan&.exists?
              # Plan exists in Redis - soft-delete by marking inactive
              plan.active         = 'false'
              plan.last_synced_at = Time.now.to_i.to_s
              unless plan.save
                OT.le "[PlanPersister] Save FAILED for stale plan: #{plan_id}",
                  {
                    active: plan.active,
                    last_synced_at: plan.last_synced_at,
                    region: plan.region,
                    stripe_product_id: plan.stripe_product_id,
                  }
              end
              OT.li "[PlanPersister] Marked stale: #{plan_id}"
              pruned_count       += 1
            else
              # Plan hash missing - just remove orphaned instances entry
              Billing::Plan.instances.remove(plan_id)
              OT.ld "[PlanPersister] Removed orphaned entry: #{plan_id}"
              pruned_count += 1
            end
          rescue Familia::NoIdentifier => _ex
            # Object missing but load returned something invalid - clean up instances
            Billing::Plan.instances.remove(plan_id)
            OT.ld "[PlanPersister] Cleaned orphan entry: #{plan_id}"
            pruned_count += 1
          rescue StandardError => ex
            # Always clean up orphan entry on unexpected errors to prevent stale references
            Billing::Plan.instances.remove(plan_id)
            OT.le '[PlanPersister] Error processing stale plan (cleaned orphan)',
              {
                plan_id: plan_id,
                error: ex.message,
              }
          end

          OT.li "[PlanPersister] Pruned #{pruned_count} stale plans" if pruned_count.positive?
          pruned_count
        end

        # Rebuild the price ID cache
        #
        # Called after plan refresh to ensure cache is up to date.
        #
        # @return [Hash<String, Plan>] Rebuilt cache
        def rebuild_stripe_price_id_cache
          Billing::Plan.rebuild_stripe_price_id_cache
        end

        # Update the global catalog sync timestamp
        #
        # Called after successful Stripe sync to record when the catalog
        # was last refreshed. Stores Familia.now (Float) with JSON serialization
        # to preserve type. TTL matches CATALOG_TTL so the staleness check
        # in BillingCatalog initializer automatically triggers re-sync.
        #
        def update_catalog_sync_timestamp
          Billing::Plan.catalog_synced_at.value = Familia.now
        end
      end
    end
  end
end
