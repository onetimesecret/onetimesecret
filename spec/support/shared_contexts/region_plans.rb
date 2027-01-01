# spec/support/shared_contexts/region_plans.rb
#
# frozen_string_literal: true

# Gives this region the named plans, as if billing.yaml defined them.
#
# A pending federated subscription is claimed only when the region can
# materialize its plan. Specs about who may claim, and when, use this so that
# the plan is not what decides the result.
#
#   include_context 'region has plans', 'pro_monthly'
#
RSpec.shared_context 'region has plans' do |*plan_ids|
  before do
    require 'billing/models/plan'

    allow(Billing::Plan).to receive(:load_from_config).and_call_original
    plan_ids.each do |plan_id|
      allow(Billing::Plan).to receive(:load_from_config).with(plan_id)
        .and_return({ planid: plan_id, entitlements: [], limits: {} })
    end
  end
end
