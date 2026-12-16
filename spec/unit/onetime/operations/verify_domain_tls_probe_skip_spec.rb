# spec/unit/onetime/operations/verify_domain_tls_probe_skip_spec.rb
#
# frozen_string_literal: true
#
# Onetime::Operations::VerifyDomain with skip_tls_probe_on_failure (#4969).
# Under Caddy on-demand TLS the status check opens a TLS handshake, and while
# no certificate exists that handshake makes Caddy start a new ACME order.
# The CLI asks to leave the probe out while an issuance failure is current.
#
# Unsaved records with DNS, TLS and issuance reads stubbed.

require 'spec_helper'
require 'onetime/operations/verify_domain'

# rubocop:disable RSpec/SpecFilePathFormat
RSpec.describe Onetime::Operations::VerifyDomain, 'TLS probe on a current issuance failure' do
  let(:probe_result) do
    Onetime::DomainValidation::TlsProbe::Result.new(
      is_resolving: true, has_ssl: false, addresses: ['203.0.113.10'], connected_to: '203.0.113.10',
      certificate: nil, message: 'handshake failed'
    )
  end
  let(:tls_probe) { instance_double(Onetime::DomainValidation::TlsProbe, probe: probe_result) }
  let(:caddy) { Onetime::DomainValidation::CaddyOnDemandStrategy.new(tls_probe: tls_probe) }
  let(:failure) { { 'failed_at' => '1800000000000', 'error' => 'urn:ietf:params:acme:error:caa', 'renewal' => 'false' } }
  let(:domain) do
    Onetime::CustomDomain.new(display_domain: 'caa.example.com', org_id: 'org-tls-probe-skip').tap do |record|
      allow(record).to receive(:certificate_issuance_data).and_return(failure)
    end
  end

  before do
    allow(caddy).to receive(:validate_ownership)
      .and_return({ validated: true, message: 'TXT ok', data: [] })
  end

  def verify(**options)
    described_class.new(domain: domain, strategy: caddy, persist: false, **options).call
  end

  it 'leaves the probe out and reports the failure' do
    result = verify(skip_tls_probe_on_failure: true)

    expect(tls_probe).not_to have_received(:probe)
    expect(result.tls_probe_skipped).to be(true)
    expect(result.ssl_ready).to be(false)
  end

  it 'skips the probe even when the attempt count is unavailable', :aggregate_failures do
    allow(domain).to receive(:failure_attempts_since).and_raise(Redis::CannotConnectError)

    result = verify(skip_tls_probe_on_failure: true)

    expect(tls_probe).not_to have_received(:probe)
    expect(domain).not_to have_received(:failure_attempts_since)
    expect(result.tls_probe_skipped).to be(true)
    expect(result.ssl_ready).to be(false)
  end

  it 'leaves SSL unknown without probing when the issuance record cannot be read', :aggregate_failures do
    allow(domain).to receive(:certificate_issuance_data).and_raise(Redis::CannotConnectError)

    result = verify(skip_tls_probe_on_failure: true)

    expect(tls_probe).not_to have_received(:probe)
    expect(result.ssl_ready).to be_nil
  end

  it 'probes by default' do
    result = verify

    expect(tls_probe).to have_received(:probe).with('caa.example.com')
    expect(result.tls_probe_skipped).to be(false)
  end

  it 'probes when no failure is current' do
    allow(domain).to receive(:certificate_issuance_data).and_return({})

    verify(skip_tls_probe_on_failure: true)

    expect(tls_probe).to have_received(:probe)
  end

  # The domain still has a certificate, which the handshake gets without a
  # new order.
  it 'probes when the failure is a renewal' do
    allow(domain).to receive(:certificate_issuance_data).and_return(failure.merge('renewal' => 'true'))

    verify(skip_tls_probe_on_failure: true)

    expect(tls_probe).to have_received(:probe)
  end

  it 'probes under another strategy' do
    other = instance_double(
      Onetime::DomainValidation::BaseStrategy,
      validate_ownership: { validated: true, message: 'TXT ok', data: [] },
      check_status: { ready: false, message: 'not ready' },
      proves_ownership?: true,
      bulk_rate_limit: 0,
    )

    described_class.new(domain: domain, strategy: other, persist: false, skip_tls_probe_on_failure: true).call

    expect(other).to have_received(:check_status).with(domain)
  end
end
# rubocop:enable RSpec/SpecFilePathFormat
