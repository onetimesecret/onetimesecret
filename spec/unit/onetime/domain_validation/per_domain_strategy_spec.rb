# spec/unit/onetime/domain_validation/per_domain_strategy_spec.rb
#
# frozen_string_literal: true
#
# ADR-015: a domain may carry its own validation strategy, overriding the
# install's. Covered here: which stored values count as an override
# (Features.override_strategy_name), the resolver (Strategy.for_config with a
# domain, Strategy.for), the API cluster payload (Features.safe_dump_for), and
# what the override does to the serving and ownership decisions on the record
# (CustomDomain::ServingPolicy).
#
# Unsaved records and a per-example copy of OT.conf: no datastore or DNS I/O.

require 'spec_helper'
require 'onetime/domain_validation/strategy'

RSpec.describe 'Per-domain validation strategy (ADR-015)' do
  let(:features) { Onetime::DomainValidation::Features }
  let(:factory) { Onetime::DomainValidation::Strategy }

  # features.domains settings for this example only, on a copy of OT.conf.
  def configure_domains(**overrides)
    conf    = YAML.load(YAML.dump(OT.conf))
    domains = ((conf['features'] ||= {})['domains'] ||= {})
    overrides.each { |key, value| domains[key.to_s] = value }
    allow(OT).to receive(:conf).and_return(OT::Config.wrap(conf))
    features.configure(strategy_name: domains['validation_strategy'], proxy_ip: '203.0.113.10')
  end

  def domain(strategy: nil, verified: false, org_id: 'org-per-domain-spec')
    record                     = Onetime::CustomDomain.new(display_domain: 'secrets.example.com', org_id: org_id)
    record.validation_strategy = strategy
    record.ownership_verified  = verified
    record
  end

  after { features.reset! }

  describe 'Features.override_strategy_name' do
    {
      'approximated' => 'approximated',
      'caddy_on_demand' => 'caddy_on_demand',
      'caddy' => 'caddy_on_demand',
      ' Caddy_On_Demand ' => 'caddy_on_demand',
      'Approximated' => 'approximated',
    }.each do |stored, canonical|
      it "reads #{stored.inspect} as #{canonical}" do
        expect(features.override_strategy_name(domain(strategy: stored))).to eq(canonical)
      end
    end

    [nil, '', '   ', 'passthrough', 'external', 'letsencrypt', 'true'].each do |stored|
      it "ignores #{stored.inspect}" do
        expect(features.override_strategy_name(domain(strategy: stored))).to be_nil
      end
    end

    it 'is nil without a domain' do
      expect(features.override_strategy_name(nil)).to be_nil
    end

    it 'is nil for an object with no validation_strategy' do
      expect(features.override_strategy_name(Object.new)).to be_nil
    end

    it 'does not list passthrough as overridable' do
      expect(features::OVERRIDABLE_STRATEGIES).to contain_exactly('approximated', 'caddy_on_demand')
    end
  end

  describe 'Features.effective_strategy_name_for' do
    before { configure_domains(validation_strategy: 'approximated') }

    it 'is the override when the domain has one' do
      expect(features.effective_strategy_name_for(domain(strategy: 'caddy'))).to eq('caddy_on_demand')
    end

    it 'is the install strategy without an override' do
      expect(features.effective_strategy_name_for(domain)).to eq('approximated')
    end

    it 'is the install strategy for a stored value that is not overridable' do
      expect(features.effective_strategy_name_for(domain(strategy: 'passthrough'))).to eq('approximated')
    end

    it 'is the install strategy without a domain' do
      expect(features.effective_strategy_name_for(nil)).to eq('approximated')
    end
  end

  describe 'Features.safe_dump_for' do
    before { configure_domains(validation_strategy: 'approximated') }

    it 'names the override in both strategy fields and keeps the rest' do
      dump = features.safe_dump_for(domain(strategy: 'caddy_on_demand'))

      expect(dump).to include(type: 'caddy_on_demand', validation_strategy: 'caddy_on_demand', proxy_ip: '203.0.113.10')
      expect(dump.keys).to match_array(features.safe_dump.keys)
    end

    it 'equals safe_dump without an override' do
      expect(features.safe_dump_for(domain)).to eq(features.safe_dump)
      expect(features.safe_dump_for(nil)).to eq(features.safe_dump)
    end
  end

  describe 'Strategy.for_config with a domain' do
    {
      'approximated' => Onetime::DomainValidation::ApproximatedStrategy,
      'caddy_on_demand' => Onetime::DomainValidation::CaddyOnDemandStrategy,
    }.each do |install, install_class|
      context "when the install strategy is #{install}" do
        before { configure_domains(validation_strategy: install) }

        it 'returns the install strategy without a domain' do
          expect(factory.for_config).to be_a(install_class)
        end

        it 'returns the install strategy for a domain with no override' do
          expect(factory.for_config(domain)).to be_a(install_class)
          expect(factory.for(domain)).to be_a(install_class)
        end

        it 'returns the override for a domain set to approximated' do
          expect(factory.for(domain(strategy: 'approximated')))
            .to be_a(Onetime::DomainValidation::ApproximatedStrategy)
        end

        it 'returns the override for a domain set to caddy_on_demand' do
          expect(factory.for(domain(strategy: 'caddy_on_demand')))
            .to be_a(Onetime::DomainValidation::CaddyOnDemandStrategy)
        end

        it 'ignores a passthrough value on the domain' do
          expect(factory.for(domain(strategy: 'passthrough'))).to be_a(install_class)
        end

        it 'ignores an unknown value on the domain' do
          expect(factory.for(domain(strategy: 'letsencrypt'))).to be_a(install_class)
        end
      end
    end

    context 'when the install strategy is unknown under strict_strategy' do
      before { configure_domains(validation_strategy: 'letsencrypt', strict_strategy: true) }

      it 'still raises for a domain with no override' do
        expect { factory.for(domain) }.to raise_error(ArgumentError, /Unknown domain validation strategy/)
      end

      it 'builds the override without consulting the install strategy' do
        expect(factory.for(domain(strategy: 'caddy_on_demand')))
          .to be_a(Onetime::DomainValidation::CaddyOnDemandStrategy)
      end
    end
  end

  describe 'CustomDomain serving and ownership decisions' do
    it 'reports the override and the effective strategy' do
      configure_domains(validation_strategy: 'approximated')

      expect(domain(strategy: 'caddy').validation_strategy_override).to eq('caddy_on_demand')
      expect(domain(strategy: 'caddy').effective_validation_strategy).to eq('caddy_on_demand')
      expect(domain.validation_strategy_override).to be_nil
      expect(domain.effective_validation_strategy).to eq('approximated')
      expect(domain(strategy: 'passthrough').validation_strategy_override).to be_nil
    end

    context 'when the install strategy is passthrough' do
      before { configure_domains(validation_strategy: 'passthrough') }

      it 'serves an unverified domain with no override (registration is the basis)' do
        expect(domain(verified: false).serving_authorized?).to be(true)
      end

      it 'requires verified ownership for a domain with an override' do
        expect(domain(strategy: 'caddy_on_demand', verified: false).serving_authorized?).to be(false)
        expect(domain(strategy: 'caddy_on_demand', verified: true).serving_authorized?).to be(true)
      end

      it 'does not let a passthrough value on the domain change anything' do
        expect(domain(strategy: 'passthrough', verified: false).ownership_proof_required?).to be(false)
      end

      it 'counts a recorded TXT pass for a domain with an override only' do
        proven                       = domain(strategy: 'approximated', verified: true)
        proven.verified_confirmed_at = Time.now.to_i - 60
        plain                        = domain(verified: true)
        plain.verified_confirmed_at  = Time.now.to_i - 60

        expect(proven.ownership_proven?).to be(true)
        expect(plain.ownership_proven?).to be(false)
      end

      it 'never serves a record with no organization, override or not' do
        expect(domain(strategy: 'caddy_on_demand', verified: true, org_id: nil).serving_authorized?).to be(false)
      end
    end

    %w[approximated caddy_on_demand].each do |install|
      context "when the install strategy is #{install}" do
        before { configure_domains(validation_strategy: install) }

        %w[approximated caddy_on_demand passthrough].push(nil).each do |stored|
          it "requires verified ownership whatever the domain stores (#{stored.inspect})" do
            expect(domain(strategy: stored, verified: false).serving_authorized?).to be(false)
            expect(domain(strategy: stored, verified: true).serving_authorized?).to be(true)
          end
        end
      end
    end

    it 'includes the effective strategy in safe_dump' do
      configure_domains(validation_strategy: 'approximated')

      expect(domain(strategy: 'caddy').safe_dump)
        .to include(validation_strategy: 'caddy_on_demand', validation_strategy_overridden: true)
      expect(domain.safe_dump)
        .to include(validation_strategy: 'approximated', validation_strategy_overridden: false)
    end
  end
end
