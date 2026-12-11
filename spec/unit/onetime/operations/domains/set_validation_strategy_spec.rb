# spec/unit/onetime/operations/domains/set_validation_strategy_spec.rb
#
# frozen_string_literal: true
#
# Operations::Domains::SetValidationStrategy: the single writer of a domain's
# own validation strategy (ADR-015). Covered: what it writes and what it
# leaves alone, the three refusals, the dry run, the no-change attempt, and
# one audit row per outcome.
#
# Unsaved records with save_fields stubbed, a per-example copy of OT.conf and
# a stubbed audit model: no datastore or DNS I/O.

require 'spec_helper'
require 'onetime/operations/domains/set_validation_strategy'

RSpec.describe Onetime::Operations::Domains::SetValidationStrategy do
  let(:features) { Onetime::DomainValidation::Features }
  let(:saved_fields) { [] }
  let(:recent_pass) { Time.now.to_i - 3600 }
  let(:install) { 'approximated' }

  before do
    conf                                            = YAML.load(YAML.dump(OT.conf))
    ((conf['features'] ||= {})['domains'] ||= {})['validation_strategy'] = install
    allow(OT).to receive(:conf).and_return(OT::Config.wrap(conf))
    features.configure(strategy_name: install)

    allow(Onetime::ColonelAuditEvent).to receive(:record).and_return({})
    allow(Onetime::ColonelAuditEvent).to receive(:record_access).and_return({})
  end

  after { features.reset! }

  def domain(stored: nil, verified: true, override: false, confirmed: recent_pass, resolving: true)
    record = Onetime::CustomDomain.new(display_domain: 'secrets.example.com', org_id: 'org-set-strategy-spec')
    record.validation_strategy   = stored
    record.ownership_verified    = verified
    record.verified_by_override  = override
    record.verified_confirmed_at = confirmed
    record.resolving             = resolving
    record.vhost                 = '{"id":4242,"incoming_address":"secrets.example.com"}'
    allow(record).to receive(:save_fields) do |*fields|
      saved_fields << fields
      true
    end
    allow(record).to receive(:save).and_return(true)
    record
  end

  def run(record, strategy, dry_run: false, **options)
    described_class.new(domain: record, strategy: strategy, actor: 'cli', dry_run: dry_run, **options).call
  end

  describe 'setting a strategy' do
    it 'writes the canonical name and nothing but the strategy and updated' do
      record = domain
      result = run(record, 'caddy')

      expect(result.status).to eq(:changed)
      expect(result).to have_attributes(
        previous: nil,
        requested: 'caddy_on_demand',
        effective_before: 'approximated',
        effective_after: 'caddy_on_demand',
        install_strategy: 'approximated',
        dry_run: false,
      )
      expect(record.validation_strategy).to eq('caddy_on_demand')
      expect(saved_fields).to eq([[:validation_strategy, :updated]])
      expect(record).not_to have_received(:save)
    end

    it 'leaves ownership, resolving, the TXT confirmation and the vhost data alone' do
      record = domain
      before = [record.ownership_verified, record.verified_by_override, record.verified_confirmed_at,
                record.resolving, record.vhost]

      run(record, 'caddy_on_demand')

      expect([record.ownership_verified, record.verified_by_override, record.verified_confirmed_at,
              record.resolving, record.vhost]).to eq(before)
    end

    it 'records one success event with the before and after strategies' do
      record = domain
      run(record, 'caddy_on_demand')

      expect(Onetime::ColonelAuditEvent).to have_received(:record).once.with(
        actor: 'cli',
        verb: 'domain.validation_strategy.set',
        target: record.extid,
        result: :success,
        detail: {
          previous: '',
          requested: 'caddy_on_demand',
          effective_before: 'approximated',
          effective_after: 'caddy_on_demand',
        },
      )
      expect(Onetime::ColonelAuditEvent).not_to have_received(:record_access)
    end

    it 'holds a domain on approximated when the install has moved' do
      features.configure(strategy_name: 'caddy_on_demand')
      result = run(domain, 'approximated')

      expect(result).to have_attributes(status: :changed, effective_before: 'caddy_on_demand', effective_after: 'approximated')
    end
  end

  describe 'clearing' do
    [nil, '', '   '].each do |blank|
      it "removes the override for #{blank.inspect}" do
        record = domain(stored: 'caddy_on_demand')
        features.configure(strategy_name: 'approximated')
        result = run(record, blank)

        expect(result).to have_attributes(
          status: :changed, previous: 'caddy_on_demand', requested: nil,
          effective_before: 'caddy_on_demand', effective_after: 'approximated'
        )
        expect(record.validation_strategy).to be_nil
        expect(saved_fields).to eq([[:validation_strategy, :updated]])
      end
    end

    it 'removes a stored value that was never a valid override' do
      record = domain(stored: 'passthrough')
      result = run(record, nil)

      expect(result.status).to eq(:changed)
      expect(record.validation_strategy).to be_nil
    end
  end

  describe 'a dry run' do
    it 'returns the plan, writes nothing and records one observation' do
      record = domain
      result = run(record, 'caddy_on_demand', dry_run: true)

      expect(result).to have_attributes(status: :planned, effective_after: 'caddy_on_demand', dry_run: true)
      expect(record.validation_strategy).to be_nil
      expect(saved_fields).to be_empty
      expect(Onetime::ColonelAuditEvent).not_to have_received(:record)
      expect(Onetime::ColonelAuditEvent).to have_received(:record_access).once.with(
        hash_including(verb: 'domain.validation_strategy.set', target: record.extid, result: 'preview',
                       detail: hash_including(dry_run: true, requested: 'caddy_on_demand')),
      )
    end

    it 'is the default' do
      record = domain
      result = described_class.new(domain: record, strategy: 'caddy_on_demand', actor: 'cli').call

      expect(result.status).to eq(:planned)
      expect(saved_fields).to be_empty
    end
  end

  describe 'a request that matches the stored state' do
    it 'writes nothing and records a no-change attempt' do
      record = domain(stored: 'caddy_on_demand')
      result = run(record, 'caddy')

      expect(result.status).to eq(:unchanged)
      expect(saved_fields).to be_empty
      expect(Onetime::ColonelAuditEvent).to have_received(:record).once.with(
        hash_including(result: :success, detail: hash_including(outcome: 'no_change')),
      )
    end

    it 'treats clearing a domain with no override the same way' do
      expect(run(domain, nil).status).to eq(:unchanged)
      expect(saved_fields).to be_empty
    end

    it 'records nothing on a dry run' do
      run(domain(stored: 'caddy_on_demand'), 'caddy_on_demand', dry_run: true)

      expect(Onetime::ColonelAuditEvent).not_to have_received(:record)
      expect(Onetime::ColonelAuditEvent).not_to have_received(:record_access)
    end
  end

  describe 'refusals' do
    shared_examples 'a refusal' do |status|
      it "returns #{status}, writes nothing and records one failure" do
        result = run(record, requested, **options)

        expect(result.status).to eq(status)
        expect(result).to be_refused
        expect(result.effective_after).to eq(result.effective_before)
        expect(record.validation_strategy.to_s).to eq(stored_before.to_s)
        expect(saved_fields).to be_empty
        expect(Onetime::ColonelAuditEvent).to have_received(:record).once.with(
          hash_including(result: :failure, detail: hash_including(reason: status.to_s)),
        )
      end

      it 'records nothing when it is refused on a dry run' do
        result = run(record, requested, dry_run: true, **options)

        expect(result.status).to eq(status)
        expect(Onetime::ColonelAuditEvent).not_to have_received(:record)
        expect(Onetime::ColonelAuditEvent).not_to have_received(:record_access)
      end
    end

    let(:options) { {} }
    let(:stored_before) { nil }

    %w[passthrough external letsencrypt true].each do |value|
      context "for #{value.inspect}" do
        let(:record) { domain }
        let(:requested) { value }

        include_examples 'a refusal', :invalid_strategy
      end
    end

    context 'when the install strategy is passthrough' do
      let(:install) { 'passthrough' }
      let(:record) { domain }
      let(:requested) { 'approximated' }

      include_examples 'a refusal', :install_passthrough

      it 'still clears an override' do
        stored = domain(stored: 'caddy_on_demand')

        expect(run(stored, nil).status).to eq(:changed)
        expect(stored.validation_strategy).to be_nil
      end
    end

    context 'when a verified domain with no TXT pass on record moves onto caddy_on_demand' do
      let(:record) { domain(confirmed: nil) }
      let(:requested) { 'caddy_on_demand' }

      include_examples 'a refusal', :unconfirmed

      it 'is allowed with allow_unconfirmed' do
        expect(run(record, requested, allow_unconfirmed: true).status).to eq(:changed)
      end
    end

    context 'when clearing would move such a domain onto a caddy_on_demand install' do
      let(:install) { 'caddy_on_demand' }
      let(:stored_before) { 'approximated' }
      let(:record) { domain(stored: 'approximated', confirmed: nil) }
      let(:requested) { nil }

      include_examples 'a refusal', :unconfirmed
    end

    it 'records the strategy still in effect as effective_after' do
      features.configure(strategy_name: 'approximated')
      run(domain(confirmed: nil), 'caddy_on_demand')

      expect(Onetime::ColonelAuditEvent).to have_received(:record).with(
        hash_including(result: :failure, detail: hash_including(
          reason: 'unconfirmed', requested: 'caddy_on_demand', effective_before: 'approximated', effective_after: 'approximated'
        )),
      )
    end

    it 'still returns the refusal when the audit write fails' do
      allow(Onetime::ColonelAuditEvent).to receive(:record).and_raise(RuntimeError, 'audit down')
      allow(OT).to receive(:le)

      expect(run(domain, 'passthrough').status).to eq(:invalid_strategy)
      expect(OT).to have_received(:le).with(/refusal audit failed/)
    end

    describe 'the unconfirmed check does not apply' do
      it 'to an unverified domain' do
        expect(run(domain(verified: false, confirmed: nil), 'caddy_on_demand').status).to eq(:changed)
      end

      it 'to a domain held by an operator override' do
        expect(run(domain(override: true, confirmed: nil), 'caddy_on_demand').status).to eq(:changed)
      end

      it 'to a move onto approximated' do
        features.configure(strategy_name: 'caddy_on_demand')

        expect(run(domain(confirmed: nil), 'approximated').status).to eq(:changed)
      end

      it 'to a domain already on caddy_on_demand through the install' do
        features.configure(strategy_name: 'caddy_on_demand')

        expect(run(domain(confirmed: nil), 'caddy_on_demand').status).to eq(:changed)
      end
    end
  end

  describe 'a stored alias' do
    it 'is rewritten to the canonical name' do
      record = domain(stored: 'caddy')
      result = run(record, 'caddy_on_demand')

      expect(result).to have_attributes(status: :changed, previous: 'caddy_on_demand', effective_before: 'caddy_on_demand')
      expect(record.validation_strategy).to eq('caddy_on_demand')
    end
  end

  describe 'a failed write' do
    it 'records one failure event and re-raises' do
      record = domain
      allow(record).to receive(:save_fields).and_raise(RuntimeError, 'datastore down')
      allow(Onetime::AuditedFailure).to receive(:record)

      expect { run(record, 'caddy_on_demand') }.to raise_error(RuntimeError, 'datastore down')
      expect(Onetime::AuditedFailure).to have_received(:record).once.with(
        hash_including(verb: 'domain.validation_strategy.set', target: record.extid),
      )
      expect(Onetime::ColonelAuditEvent).not_to have_received(:record)
    end
  end
end
