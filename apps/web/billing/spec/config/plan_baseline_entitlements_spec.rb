# apps/web/billing/spec/config/plan_baseline_entitlements_spec.rb
#
# frozen_string_literal: true

require 'erb'
require 'yaml'
require_relative '../../operations/catalog/validate'

# Check the expected entitlements in the shipped example and the test catalog.
RSpec.describe 'Billing plan catalog baseline entitlements' do
  root = File.expand_path('../../../../..', __dir__)

  catalogs = {
    'etc/examples/billing.example.yaml' => File.join(root, 'etc', 'examples', 'billing.example.yaml'),
    'apps/web/billing/spec/billing.test.yaml' => File.join(root, 'apps', 'web', 'billing', 'spec', 'billing.test.yaml'),
  }

  required = Billing::Operations::Catalog::Validate::REQUIRED_PLAN_ENTITLEMENTS

  catalogs.each do |label, path|
    describe label do
      plans = YAML.safe_load(ERB.new(File.read(path)).result).fetch('plans')

      it 'defines at least one plan' do
        expect(plans).not_to be_empty
      end

      plans.each do |plan_id, plan|
        it "#{plan_id} grants #{required.join(', ')}" do
          expect(Array(plan['entitlements'])).to include(*required)
        end
      end
    end
  end
end
