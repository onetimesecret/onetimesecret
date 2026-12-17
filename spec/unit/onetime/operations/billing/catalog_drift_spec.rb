# frozen_string_literal: true

require 'spec_helper'
require 'onetime/operations/billing/catalog_drift'
require_relative '../../../../../apps/web/billing/models/plan'

RSpec.describe Onetime::Operations::Billing::CatalogDrift, :aggregate_failures do
  subject(:result) { described_class.new.call }

  let(:config) do
    {
      planid: 'team',
      name: 'Team',
      tier: 'paid',
      entitlements: [:sharing, :custom_domains, :api_access],
      limits: { 'teams.max': 0 },
      display_order: 2,
      show_on_plans_page: true,
    }
  end

  def cached_plan(team_limit: '0', **overrides)
    attributes = {
      plan_id: 'team',
      name: 'Team',
      tier: 'paid',
      tenancy: nil,
      region: nil,
      entitlements: %w[custom_domains sharing api_access],
      limits: instance_double(Familia::HashKey, hgetall: { 'teams.max' => team_limit }),
      display_order: '2',
      show_on_plans_page: 'true',
    }
    instance_double(Billing::Plan, attributes.merge(overrides))
  end

  before do
    allow(Billing::Plan).to receive(:list_plans_from_config).and_return([config])
  end

  it 'reports plan IDs present on only one side separately' do
    allow(Billing::Plan).to receive(:list_plans).and_return([cached_plan(plan_id: 'legacy')])

    expect(result.drift).to eq(in_sync: false, only_in_config: ['team'], only_in_live: ['legacy'], changed: [])
  end

  it 'identifies the changed fields of a matching plan by its configured name' do
    live = cached_plan(name: 'Old Team', entitlements: ['sharing'], team_limit: '3')
    allow(Billing::Plan).to receive(:list_plans).and_return([live])

    expect(result.drift).to eq(
      in_sync: false,
      only_in_config: [],
      only_in_live: [],
      changed: [{ planid: 'team', name: 'Team', fields: %w[entitlements limits name] }],
    )
  end

  it 'detects a tier change even when the other fields match' do
    allow(Billing::Plan).to receive(:list_plans).and_return([cached_plan(tier: 'free')])

    expect(result.drift[:changed]).to eq([{ planid: 'team', name: 'Team', fields: ['tier'] }])
  end

  it 'treats equivalent config and cache representations as in sync' do
    allow(Billing::Plan).to receive(:list_plans).and_return([cached_plan])

    expect(result.source).to eq('stripe')
    expect(result.stripe_configured).to be(true)
    expect(result.config_plans).to eq(result.live_plans)
    normalized = config.merge(entitlements: %w[api_access custom_domains sharing], limits: { 'teams.max' => '0' })
    expect(result.live_plans).to contain_exactly(include(normalized))
    expect(result.drift).to eq(in_sync: true, only_in_config: [], only_in_live: [], changed: [])
  end

  it 'reports no differences when both catalogs are empty' do
    allow(Billing::Plan).to receive_messages(list_plans_from_config: [], list_plans: [])

    expect(result.source).to eq('local_config')
    expect(result.drift).to eq(in_sync: true, only_in_config: [], only_in_live: [], changed: [])
  end

  it 'retains the configured catalog when the cache times out' do
    allow(Billing::Plan).to receive(:list_plans).and_raise(Errno::ETIMEDOUT)

    expect(result.source).to eq('local_config')
    expect(Billing::Plan).to have_received(:list_plans)
    expect(result.stripe_configured).to be(false)
    expect(result.billing_enabled).to be(true)
    expect(result.config_plans).to contain_exactly(include(planid: 'team', name: 'Team'))
    expect(result.live_plans).to be_empty
    expect(result.drift).to eq(in_sync: false, only_in_config: ['team'], only_in_live: [], changed: [])
  end
end
