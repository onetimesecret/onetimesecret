# spec/cli/billing/products_list_options_spec.rb
#
# frozen_string_literal: true

# CLI adapter tests for the list options of `bin/ots billing products create`
# and `bin/ots billing products update`.
#
# Scoped to what the command line turns into: an option given more than once
# adds up, and Stripe is sent the comma-separated metadata string it always
# was. Stripe is stubbed, so these need no key and no VCR cassette.
#
# Run: tests/lanes/run billing --only spec/cli/billing/products_list_options_spec.rb

require_relative '../cli_spec_helper'
require_relative '../../../apps/web/billing/cli/products_create_command'
require_relative '../../../apps/web/billing/cli/products_update_command'

RSpec.describe 'Billing products list options', type: :cli do
  # rubocop:disable RSpec/AnyInstance
  before do
    [Onetime::CLI::BillingProductsCreateCommand, Onetime::CLI::BillingProductsUpdateCommand].each do |klass|
      allow_any_instance_of(klass).to receive_messages(boot_application!: nil, stripe_configured?: true)
    end
    allow($stdin).to receive(:gets).and_return("y\n")
  end
  # rubocop:enable RSpec/AnyInstance

  def product(metadata = {})
    Stripe::Product.construct_from(id: 'prod_list', name: 'List', metadata: metadata, marketing_features: [])
  end

  describe 'products create' do
    before do
      allow(Stripe::Product).to receive_messages(list: double(data: []), create: product)
    end

    def create(*args)
      run_cli_command_quietly('billing', 'products', 'create', 'List', '--yes', *args)
    end

    {
      'one list' => ['--entitlements', 'api,teams', '--marketing-features', 'One, Two'],
      'repeated options' => ['--entitlements', 'api', '--marketing-features', 'One',
                             '--entitlements', 'teams', '--marketing-features', 'Two'],
    }.each do |label, args|
      it "sends every entry of #{label}" do
        output = create(*args)

        expect(Stripe::Product).to have_received(:create).with(
          hash_including(
            metadata: hash_including('entitlements' => 'api,teams'),
            marketing_features: [{ name: 'One' }, { name: 'Two' }],
          ),
        )
        expect(output[:stdout]).to include("  - One\n  - Two\n")
      end
    end

    it 'sends empty entitlements and no marketing features when neither is given' do
      create

      expect(Stripe::Product).to have_received(:create) do |params|
        expect(params[:metadata]['entitlements']).to eq('')
        expect(params).not_to have_key(:marketing_features)
      end
    end

    it 'updates an existing product with every entry' do
      existing = product('app' => 'onetimesecret', 'plan_id' => 'plan_v1', 'entitlements' => 'old')
      allow(Stripe::Product).to receive_messages(
        list: double(data: [existing]), retrieve: existing, update: existing,
      )

      create('--update', '--plan-id', 'plan_v1', '--entitlements', 'api', '--entitlements', 'teams',
        '--marketing-features', 'One', '--marketing-features', 'Two')

      expect(Stripe::Product).to have_received(:update).with(
        'prod_list',
        hash_including(
          metadata: hash_including('entitlements' => 'api,teams'),
          marketing_features: [{ name: 'One' }, { name: 'Two' }],
        ),
      )
    end
  end

  describe 'products update' do
    before do
      existing = product('entitlements' => 'old')
      allow(Stripe::Product).to receive_messages(retrieve: existing, update: existing)
    end

    def entitlements_sent(*args)
      run_cli_command_quietly('billing', 'products', 'update', 'prod_list', *args)
      sent = nil
      expect(Stripe::Product).to(have_received(:update) { |_id, params| sent = params[:metadata]['entitlements'] })
      sent
    end

    it 'sends every entry of one list' do
      expect(entitlements_sent('--entitlements', 'api,teams')).to eq('api,teams')
    end

    it 'sends every entry of a repeated option' do
      expect(entitlements_sent('--entitlements', 'api', '--entitlements', 'teams,sso')).to eq('api,teams,sso')
    end

    it 'keeps the stored entitlements when the option is left out' do
      expect(entitlements_sent('--tier', 'pro')).to eq('old')
    end

    it 'clears them for an empty list' do
      expect(entitlements_sent('--entitlements', '')).to eq('')
    end
  end
end
