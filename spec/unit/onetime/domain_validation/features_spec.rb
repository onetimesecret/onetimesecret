# spec/unit/onetime/domain_validation/features_spec.rb
#
# frozen_string_literal: true

# The validation strategy is configured as free text: Strategy.for_config
# accepts any letter case plus the aliases "caddy" and "external". Clients
# match canonical names only (src/utils/features.ts), so everything that
# leaves Features carries the canonical name of the strategy in effect.

require 'spec_helper'
require 'onetime/domain_validation/strategy'

RSpec.describe Onetime::DomainValidation::Features do
  around do |example|
    saved = %i[strategy_name api_key proxy_ip proxy_host proxy_name vhost_target]
      .to_h { |key| [key, described_class.public_send(key)] }
    example.run
  ensure
    described_class.configure(**saved)
  end

  canonical_by_spelling = {
    'approximated' => 'approximated',
    'Approximated' => 'approximated',
    'passthrough' => 'passthrough',
    'external' => 'passthrough',
    'EXTERNAL' => 'passthrough',
    'caddy_on_demand' => 'caddy_on_demand',
    'Caddy_On_Demand' => 'caddy_on_demand',
    'caddy' => 'caddy_on_demand',
    ' Caddy ' => 'caddy_on_demand',
  }.freeze

  describe '.canonical_strategy_name' do
    canonical_by_spelling.each do |spelling, canonical|
      it "maps #{spelling.inspect} to #{canonical}" do
        expect(described_class.canonical_strategy_name(spelling)).to eq(canonical)
      end
    end

    it 'is nil for a blank or unknown value' do
      expect([nil, '', 'letsencrypt'].map { |raw| described_class.canonical_strategy_name(raw) })
        .to eq([nil, nil, nil])
    end
  end

  describe '.effective_strategy_name' do
    it 'is passthrough for a blank or unknown value, as Strategy.for_config runs it' do
      expect([nil, '', 'letsencrypt'].map { |raw| described_class.effective_strategy_name(raw) })
        .to eq(%w[passthrough passthrough passthrough])
    end

    it 'reads the loaded strategy_name by default' do
      described_class.configure(strategy_name: 'Caddy')
      expect(described_class.effective_strategy_name).to eq('caddy_on_demand')
    end
  end

  describe 'agreement with Strategy.for_config' do
    strategy_classes = {
      'approximated' => 'Onetime::DomainValidation::ApproximatedStrategy',
      'passthrough' => 'Onetime::DomainValidation::PassthroughStrategy',
      'caddy_on_demand' => 'Onetime::DomainValidation::CaddyOnDemandStrategy',
    }

    canonical_by_spelling.each do |spelling, canonical|
      it "builds the #{canonical} strategy for #{spelling.inspect}" do
        config = { 'features' => { 'domains' => { 'validation_strategy' => spelling } } }
        allow(OT).to receive(:conf).and_return(OT::Config.wrap(config))
        expect(Onetime::DomainValidation::Strategy.for_config.class.name)
          .to eq(strategy_classes.fetch(canonical))
      end
    end
  end

  describe '.safe_dump' do
    it 'emits the canonical name for an alias in both strategy fields' do
      described_class.configure(strategy_name: 'caddy', proxy_ip: '203.0.113.10')
      expect(described_class.safe_dump).to include(
        type: 'caddy_on_demand',
        validation_strategy: 'caddy_on_demand',
        proxy_ip: '203.0.113.10',
      )
    end

    it 'emits the canonical name for mixed case and for the external alias' do
      dumps = %w[Approximated External].map do |spelling|
        described_class.configure(strategy_name: spelling)
        described_class.safe_dump.values_at(:type, :validation_strategy)
      end
      expect(dumps).to eq([%w[approximated approximated], %w[passthrough passthrough]])
    end

    it 'emits passthrough for an unknown value' do
      described_class.configure(strategy_name: 'letsencrypt')
      expect(described_class.safe_dump).to include(type: 'passthrough', validation_strategy: 'passthrough')
    end

    it 'keeps type nil while no strategy is loaded' do
      described_class.reset!
      expect(described_class.safe_dump).to include(type: nil, validation_strategy: 'passthrough')
    end

    it 'includes the dns_target fields' do
      described_class.configure(
        strategy_name: 'caddy_on_demand',
        dns_target_host: 'edge.example.net',
        dns_target_ip: '198.51.100.7',
      )
      expect(described_class.safe_dump).to include(
        dns_target_host: 'edge.example.net',
        dns_target_ip: '198.51.100.7',
      )
    end

    it 'reads a blank dns_target value as unset' do
      described_class.configure(strategy_name: 'caddy_on_demand', dns_target_host: '  ', dns_target_ip: '')
      expect(described_class.safe_dump).to include(dns_target_host: nil, dns_target_ip: nil)
    end

    it 'keeps a single IPv4 address as dns_target_ip' do
      described_class.configure(dns_target_ip: ' 198.51.100.7 ')
      expect(described_class.dns_target_ip).to eq('198.51.100.7')
    end

    ['2001:db8::1', '198.51.100.7, 198.51.100.8', '198.51.100.0/24', 'edge.example.net', '999.1.1.1'].each do |value|
      it "ignores #{value.inspect} as dns_target_ip and logs it" do
        allow(OT).to receive(:le)
        described_class.configure(strategy_name: 'caddy_on_demand', dns_target_ip: value)

        expect(described_class.dns_target_ip).to be_nil
        expect(OT).to have_received(:le).with(/dns_target\.ip ignored/)
      end
    end

    it 'never includes the API key' do
      described_class.configure(strategy_name: 'approximated', api_key: 'secret-api-key')
      expect(described_class.safe_dump.to_s).not_to include('secret-api-key')
    end
  end

  describe '.approximated?' do
    it 'is true for any letter case and false for the other strategies' do
      results = %w[approximated Approximated caddy passthrough].map do |spelling|
        described_class.configure(strategy_name: spelling)
        described_class.approximated?
      end
      expect(results).to eq([true, true, false, false])
    end
  end

  describe '.load_from_config' do
    after { described_class.reset! }

    def load_with(domains)
      conf                        = YAML.load(YAML.dump(OT.conf))
      (conf['features'] ||= {})['domains'] = domains
      allow(OT).to receive(:conf).and_return(OT::Config.wrap(conf))
      described_class.load_from_config
    end

    it 'reads dns_target.host and dns_target.ip' do
      load_with(
        'validation_strategy' => 'caddy_on_demand',
        'dns_target' => { 'host' => ' edge.example.net ', 'ip' => '198.51.100.7' },
      )

      expect(described_class.dns_target_host).to eq('edge.example.net')
      expect(described_class.dns_target_ip).to eq('198.51.100.7')
      expect(described_class.configured_settings).to include(:dns_target_host, :dns_target_ip)
    end

    it 'leaves both unset when the section is absent or blank' do
      load_with('validation_strategy' => 'caddy_on_demand', 'dns_target' => { 'host' => '', 'ip' => nil })

      expect(described_class.dns_target_host).to be_nil
      expect(described_class.dns_target_ip).to be_nil
      expect(described_class.configured_settings).not_to include(:dns_target_host, :dns_target_ip)

      load_with('validation_strategy' => 'caddy_on_demand')
      expect(described_class.dns_target_host).to be_nil
    end
  end
end
