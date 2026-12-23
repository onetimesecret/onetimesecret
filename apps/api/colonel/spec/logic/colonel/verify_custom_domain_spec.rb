# apps/api/colonel/spec/logic/colonel/verify_custom_domain_spec.rb
#
# frozen_string_literal: true

require_relative File.join(Onetime::HOME, 'spec', 'spec_helper')
require 'colonel/logic'

RSpec.describe ColonelAPI::Logic::Colonel::VerifyCustomDomain do
  let(:colonel) do
    instance_double(
      Onetime::Customer,
      objid: 'cust_colonel',
      extid: 'ur_colonel',
      role: 'colonel',
      account_verified?: true, mailbox_verified?: true,
      anonymous?: false,
    )
  end
  let(:strategy_result) do
    double(
      'StrategyResult',
      session: {},
      user: colonel,
      auth_method: 'sessionauth',
      metadata: {},
    )
  end
  let(:custom_domain) do
    double(
      'CustomDomain',
      domainid: 'cd_internal',
      extid: 'cd_target',
      display_domain: 'secrets.example.com',
      verification_state: :verified,
      verified: true,
      verified_by_override: false,
      resolving: true,
      ready?: true,
      updated: 1_700_003_600,
    )
  end
  let(:result) do
    double(
      'VerifyDomain::Result',
      previous_state: :verified,
      current_state: :verified,
      changed?: false,
      dns_validated: true,
      dns_indeterminate: false,
      dns_message: 'TXT record validated',
      dns_outcome: :validated,
      ssl_ready: nil,
      is_resolving: nil,
      error: nil,
      persisted: persisted,
      tls_probe_skipped: true,
      tls_probe_retry_at: 1_800_000_720,
    )
  end
  let(:persisted) { true }

  before do
    allow(OT).to receive(:info)
    allow(Onetime::CustomDomain).to receive(:find_by_extid).and_return(custom_domain)
    allow(Onetime::Operations::AdminVerifyDomain).to receive(:new)
      .and_return(instance_double(Onetime::Operations::AdminVerifyDomain, call: result))
  end

  it 'preserves unknown SSL and resolving values in the response' do
    logic = described_class.new(strategy_result, 'extid' => 'cd_target')
    logic.raise_concerns

    data = logic.process

    expect(data[:details]).to include(ssl_ready: nil, is_resolving: nil)
  end

  it 'waits after a failed first issuance and says that the TLS check was left out', :aggregate_failures do
    logic = described_class.new(strategy_result, 'extid' => 'cd_target')
    logic.raise_concerns

    expect(logic.process[:details]).to include(tls_probe_skipped: true, tls_probe_retry_at: 1_800_000_720)
    expect(Onetime::Operations::AdminVerifyDomain).to have_received(:new).with(
      hash_including(tls_probe_cooldown: Onetime::Operations::VerifyDomain::TLS_PROBE_COOLDOWN),
    )
  end

  it 'says that the result was saved' do
    logic = described_class.new(strategy_result, 'extid' => 'cd_target')
    logic.raise_concerns

    expect(logic.process[:details]).to include(persisted: true, dns_outcome: 'validated')
  end

  context 'when the result was not saved' do
    let(:persisted) { false }
    let(:stored_domain) do
      double(
        'StoredCustomDomain',
        domainid: 'cd_internal',
        extid: 'cd_target',
        display_domain: 'secrets.example.com',
        verification_state: :resolving,
        verified: false,
        verified_by_override: false,
        resolving: true,
        ready?: false,
        updated: 1_700_000_000,
      )
    end

    before { allow(Onetime::CustomDomain).to receive(:find_by_identifier).with('cd_internal').and_return(stored_domain) }

    it 'says so and keeps the operator outcome' do
      logic = described_class.new(strategy_result, 'extid' => 'cd_target')
      logic.raise_concerns

      expect(logic.process[:details]).to include(persisted: false, dns_outcome: 'validated')
    end

    it 'returns the record as stored, not the copy the check changed' do
      logic = described_class.new(strategy_result, 'extid' => 'cd_target')
      logic.raise_concerns

      expect(logic.process[:record]).to include(verified: false, verification_state: 'resolving', updated: 1_700_000_000)
    end

    it 'answers not found when the record was removed during the check' do
      allow(Onetime::CustomDomain).to receive(:find_by_identifier).with('cd_internal').and_return(nil)
      logic = described_class.new(strategy_result, 'extid' => 'cd_target')
      logic.raise_concerns

      expect { logic.process }.to raise_error(Onetime::RecordNotFound, 'Domain not found')
    end
  end
end
