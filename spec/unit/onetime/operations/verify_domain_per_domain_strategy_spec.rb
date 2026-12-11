# spec/unit/onetime/operations/verify_domain_per_domain_strategy_spec.rb
#
# frozen_string_literal: true
#
# Onetime::Operations::VerifyDomain picks the strategy per domain (ADR-015):
# a domain's own strategy when it has one, the install's otherwise, and the
# injected one when the caller passes a strategy. A bulk run can mix them.
#
# Unsaved records, strategy doubles and persist: false: no datastore, DNS or
# provider I/O.

require 'spec_helper'
require 'onetime/operations/verify_domain'

# rubocop:disable RSpec/SpecFilePathFormat
RSpec.describe Onetime::Operations::VerifyDomain, 'per-domain strategy' do
  let(:features) { Onetime::DomainValidation::Features }
  let(:factory) { Onetime::DomainValidation::Strategy }
  let(:approximated) { strategy_double(rate: 0.25) }
  let(:caddy) { strategy_double(rate: 0) }

  def strategy_double(rate:)
    instance_double(
      Onetime::DomainValidation::BaseStrategy,
      validate_ownership: { validated: false, message: 'TXT check', data: [] },
      check_status: { ready: false, message: 'not ready' },
      proves_ownership?: true,
      bulk_rate_limit: rate,
    )
  end

  def domain(name, strategy: nil)
    record                     = Onetime::CustomDomain.new(display_domain: name, org_id: 'org-verify-per-domain')
    record.validation_strategy = strategy
    record
  end

  before do
    features.configure(strategy_name: 'approximated')
    allow(factory).to receive(:for_config) do |record = nil|
      features.effective_strategy_name_for(record) == 'caddy_on_demand' ? caddy : approximated
    end
  end

  after { features.reset! }

  it 'verifies a domain under its own strategy' do
    moved = domain('moved.example.com', strategy: 'caddy_on_demand')
    described_class.new(domain: moved, persist: false).call

    expect(caddy).to have_received(:validate_ownership).with(moved)
    expect(approximated).not_to have_received(:validate_ownership)
  end

  it 'verifies a domain with no strategy of its own under the install strategy' do
    plain = domain('plain.example.com')
    described_class.new(domain: plain, persist: false).call

    expect(approximated).to have_received(:validate_ownership).with(plain)
    expect(caddy).not_to have_received(:validate_ownership)
  end

  it 'treats a passthrough value on the domain as no strategy of its own' do
    odd = domain('odd.example.com', strategy: 'passthrough')
    described_class.new(domain: odd, persist: false).call

    expect(approximated).to have_received(:validate_ownership).with(odd)
  end

  it 'uses an injected strategy for every domain' do
    injected = strategy_double(rate: 0)
    moved    = domain('moved.example.com', strategy: 'caddy_on_demand')
    described_class.new(domain: moved, strategy: injected, persist: false).call

    expect(injected).to have_received(:validate_ownership).with(moved)
    expect(factory).not_to have_received(:for_config)
  end

  describe 'a bulk run over mixed strategies' do
    let(:plain_a) { domain('a.example.com') }
    let(:moved) { domain('b.example.com', strategy: 'caddy_on_demand') }
    let(:plain_c) { domain('c.example.com') }
    let(:held) { domain('d.example.com', strategy: 'approximated') }

    def bulk(**options)
      op = described_class.new(domains: [plain_a, moved, plain_c, held], persist: false, **options)
      allow(op).to receive(:sleep)
      [op, op.call]
    end

    it 'sends each domain to the strategy in effect for it' do
      _, result = bulk

      expect(result.total).to eq(4)
      expect(approximated).to have_received(:validate_ownership).with(plain_a)
      expect(approximated).to have_received(:validate_ownership).with(plain_c)
      expect(approximated).to have_received(:validate_ownership).with(held)
      expect(caddy).to have_received(:validate_ownership).with(moved).once
      expect(approximated).to have_received(:validate_ownership).exactly(3).times
    end

    it 'builds one instance per distinct strategy' do
      bulk

      # install (a, c), the caddy_on_demand override (b), the approximated override (d)
      expect(factory).to have_received(:for_config).exactly(3).times
    end

    it 'waits after each domain for as long as the strategy that just ran asks' do
      op, = bulk

      # a (0.25) -> pause before b; b (0) -> none before c; c (0.25) -> pause before d
      expect(op).to have_received(:sleep).with(0.25).twice
    end

    it 'waits the explicit rate_limit whatever the strategies' do
      op, = bulk(rate_limit: 0.5)

      expect(op).to have_received(:sleep).with(0.5).exactly(3).times
    end
  end
end
# rubocop:enable RSpec/SpecFilePathFormat
