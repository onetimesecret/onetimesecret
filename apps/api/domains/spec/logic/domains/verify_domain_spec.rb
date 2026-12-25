# apps/api/domains/spec/logic/domains/verify_domain_spec.rb
#
# frozen_string_literal: true

require_relative File.join(Onetime::HOME, 'spec', 'spec_helper')
require_relative '../../../../../../apps/api/domains/application'

RSpec.describe DomainsAPI::Logic::Domains::VerifyDomain do
  let(:customer) do
    instance_double(
      Onetime::Customer,
      custid: 'cust123',
      objid: 'cust123',
      extid: 'ext-cust123',
      anonymous?: false,
    )
  end

  let(:custom_domain) do
    instance_double(
      Onetime::CustomDomain,
      identifier: 'domain123',
      display_domain: 'example.com',
      org_id: 'org123',
      ownership_verified: false,
      certificate_obtained_since_probe?: false,
      safe_dump: { 'display_domain' => 'example.com', 'verified' => false },
    )
  end

  let(:strategy_result) do
    double(
      'StrategyResult',
      session: { 'authenticated' => true },
      user: customer,
      authenticated?: true,
      metadata: {},
    )
  end

  let(:logic) { described_class.new(strategy_result, { 'extid' => 'dm123' }) }

  let(:cluster) { { type: 'caddy_on_demand', validation_strategy: 'caddy_on_demand' } }

  let(:cooldown) { Onetime::Operations::VerifyDomain::TLS_PROBE_COOLDOWN }

  # A real Result, so dns_outcome is the operation's own derivation rather
  # than a value restated here.
  def operation_result(**overrides)
    Onetime::Operations::VerifyDomain::Result.new(
      domain: custom_domain,
      previous_state: :pending,
      current_state: :pending,
      dns_validated: false,
      ssl_ready: nil,
      is_resolving: true,
      persisted: true,
      error: nil,
      **overrides,
    )
  end

  def process_with(result)
    allow(Onetime::Operations::VerifyDomain).to receive(:new)
      .with(domain: custom_domain, persist: true, tls_probe_cooldown: cooldown)
      .and_return(instance_double(Onetime::Operations::VerifyDomain, call: result))
    logic.process
  end

  before do
    allow(OT).to receive(:info)
    allow(OT).to receive(:ld)
    allow(Onetime::DomainValidation::Features).to receive(:safe_dump).and_return(cluster)
    logic.instance_variable_set(:@custom_domain, custom_domain)
  end

  describe '#raise_concerns' do
    it "charges the acting customer's verify budget after GetDomain's guards" do
      order = []
      allow_any_instance_of(DomainsAPI::Logic::Domains::GetDomain)
        .to receive(:raise_concerns) { order << :guards }
      allow(logic).to receive(:enforce_domain_verify_rate_limit!) { |extid| order << [:charge, extid] }

      logic.raise_concerns

      expect(order).to eq([:guards, [:charge, 'ext-cust123']])
    end

    it 'does not charge a request the guards refuse' do
      allow_any_instance_of(DomainsAPI::Logic::Domains::GetDomain)
        .to receive(:raise_concerns).and_raise(Onetime::FormError, 'Domain not found')
      allow(logic).to receive(:enforce_domain_verify_rate_limit!)

      expect { logic.raise_concerns }.to raise_error(Onetime::FormError)
      expect(logic).not_to have_received(:enforce_domain_verify_rate_limit!)
    end
  end

  describe '#process' do
    it 'runs the shared operation with persistence on' do
      process_with(operation_result)

      expect(Onetime::Operations::VerifyDomain).to have_received(:new)
        .with(domain: custom_domain, persist: true, tls_probe_cooldown: cooldown)
    end

    it "returns GetDomain's record and cluster" do
      data = process_with(operation_result(dns_validated: true, current_state: :verified))

      expect(data[:record]).to eq(custom_domain.safe_dump)
      expect(data[:details][:cluster]).to eq(cluster)
    end
  end

  # "Could not tell" stays distinguishable from "no" in the payload: the
  # record alone reads the same for both, because an indeterminate check
  # leaves `verified` as it was.
  describe 'TXT outcome in details' do
    {
      'a matching record' => [
        { dns_validated: true, current_state: :verified }, 'validated', false
      ],
      'a missing or wrong record' => [
        { dns_validated: false }, 'failed', false
      ],
      'a check that produced no answer' => [
        { dns_indeterminate: true }, 'indeterminate', true
      ],
      'no answer for longer than the confirmation window' => [
        { dns_indeterminate: true, confirmation_expired: true, previous_state: :verified }, 'confirmation_expired', true
      ],
      'a failed check held by an operator override' => [
        { override_held: true, previous_state: :verified, current_state: :verified }, 'override_held', false
      ],
    }.each do |label, (attrs, outcome, indeterminate)|
      it "reports #{outcome} for #{label}" do
        details = process_with(operation_result(**attrs))[:details]

        expect(details['dns_outcome']).to eq(outcome)
        expect(details['dns_indeterminate']).to be(indeterminate)
      end
    end

    it 'uses string keys, serialised as plain JSON values' do
      details = process_with(operation_result(dns_indeterminate: true))[:details]
      json    = JSON.parse(JSON.generate(details))

      expect(details.keys).to include('dns_outcome', 'dns_indeterminate')
      expect(details).not_to have_key(:dns_outcome)
      expect(json).to include('dns_outcome' => 'indeterminate', 'dns_indeterminate' => true)
    end

    it 'reports an operation error as indeterminate, not as failed' do
      allow(Onetime::CustomDomain).to receive(:find_by_identifier).with('domain123').and_return(custom_domain)
      details = process_with(
        operation_result(dns_indeterminate: true, error: 'resolver unavailable', persisted: false),
      )[:details]

      expect(details['dns_outcome']).to eq('indeterminate')
    end

    it 'omits the TXT outcome before the operation has run' do
      expect(logic.success_data[:details]).not_to include('dns_outcome', 'dns_indeterminate', 'persisted')
    end
  end

  # Under caddy_on_demand the check leaves the TLS handshake out for a while
  # after a failed first issuance, and says so.
  describe 'the TLS check in details' do
    it 'says that it was left out, and when a check runs it again' do
      details = process_with(operation_result(tls_probe_skipped: true, tls_probe_retry_at: 1_800_000_720))[:details]

      expect(details).to include('tls_probe_skipped' => true, 'tls_probe_retry_at' => 1_800_000_720)
    end

    it 'says that it ran' do
      details = process_with(operation_result)[:details]

      expect(details).to include('tls_probe_skipped' => false, 'tls_probe_retry_at' => nil)
    end
  end

  # The TXT record can match while the result was not saved: the write was
  # refused, it failed, or a later lookup's result is the stored one. The
  # outcome then does not say how the domain is stored.
  describe 'a result that was not saved' do
    let(:unsaved) { operation_result(dns_validated: true, current_state: :verified, persisted: false) }
    let(:stored_domain) do
      instance_double(
        Onetime::CustomDomain,
        identifier: 'domain123',
        display_domain: 'example.com',
        org_id: 'org123',
        ownership_verified: false,
        certificate_obtained_since_probe?: false,
        safe_dump: { 'display_domain' => 'example.com', 'verified' => false, 'stored' => true },
      )
    end

    before do
      allow(Onetime::CustomDomain).to receive(:find_by_identifier).with('domain123').and_return(stored_domain)
    end

    it 'reports persisted true for a saved result' do
      expect(process_with(operation_result(dns_validated: true))[:details]['persisted']).to be(true)
    end

    it 'does not answer validated' do
      details = process_with(unsaved)[:details]

      expect(details).to include('persisted' => false, 'dns_outcome' => 'indeterminate', 'dns_indeterminate' => true)
    end

    it 'keeps the outcome of the operation for operator output' do
      process_with(unsaved)

      expect(logic.result.dns_outcome).to eq(:validated)
    end

    it 'returns the record as stored, not the copy the check changed' do
      allow(custom_domain).to receive(:safe_dump).and_return({ 'display_domain' => 'example.com', 'verified' => true })

      expect(process_with(unsaved)[:record]).to eq(stored_domain.safe_dump)
    end

    it 'answers not found when the record was removed during the check' do
      allow(Onetime::CustomDomain).to receive(:find_by_identifier).with('domain123').and_return(nil)

      expect { process_with(unsaved) }.to raise_error(Onetime::RecordNotFound, 'Domain not found')
    end

    it 'answers not found when the record moved to another organization during the check' do
      allow(stored_domain).to receive(:org_id).and_return('another-org')

      expect { process_with(unsaved) }.to raise_error(Onetime::RecordNotFound, 'Domain not found')
    end
  end
end
