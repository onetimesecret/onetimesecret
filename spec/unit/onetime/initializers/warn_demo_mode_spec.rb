# spec/unit/onetime/initializers/warn_demo_mode_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'

# R4-05: one environment variable makes an install remove shared secrets and
# receipts on a timer, turns billing off and stops or restricts mail. Boot
# read the setting without a log line, so a process started with DEMO_MODE
# copied into a real install's environment did not say so.
RSpec.describe Onetime::Initializers::WarnDemoMode do
  subject(:initializer) { described_class.new }

  let(:logger) { instance_double('SemanticLogger::Logger', warn: nil) }
  let(:settings) { { 'DEMO_MODE' => 'true' } }

  before do
    allow(OT).to receive(:boot_logger).and_return(logger)
    allow(Onetime).to receive(:demo_mode).and_return(Onetime::DemoMode.from_env(settings))
  end

  it 'is a boot step that needs only logging, so it runs in every process', :aggregate_failures do
    expect(described_class.initializer_name).to eq(:'onetime.initializers.warn_demo_mode')
    expect(described_class.instance_variable_get(:@depends_on)).to eq([:logging])
    expect(described_class.instance_variable_get(:@optional)).to be true
  end

  context 'with demo mode off' do
    let(:settings) { {} }

    it 'is skipped' do
      expect(initializer.should_skip?).to be(true)
    end
  end

  context 'with the defaults' do
    it 'warns with the purge interval, billing off and mail disabled', :aggregate_failures do
      expect(initializer.should_skip?).to be(false)

      initializer.execute({})

      expect(logger).to have_received(:warn).once.with(
        a_string_matching(/\ADemo mode is on\b.*removed.*billing is off/),
        purge_interval: 1200,
        billing_enabled: false,
        mail: 'disabled',
        mail_allowed_domains: [],
      )
    end
  end

  context 'with a purge interval and a mail allow list' do
    let(:settings) do
      { 'DEMO_MODE' => 'true', 'DEMO_PURGE_INTERVAL' => '90', 'MAIL_ALLOWED_DOMAINS' => 'example.dev,example.org' }
    end

    it 'names the interval and the domains mail is limited to' do
      initializer.execute({})

      expect(logger).to have_received(:warn).with(
        an_instance_of(String),
        purge_interval: 90,
        billing_enabled: false,
        mail: 'allowed domains only',
        mail_allowed_domains: %w[example.dev example.org],
      )
    end
  end
end
