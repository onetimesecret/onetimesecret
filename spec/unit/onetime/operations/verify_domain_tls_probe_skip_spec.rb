# spec/unit/onetime/operations/verify_domain_tls_probe_skip_spec.rb
#
# frozen_string_literal: true
#
# Onetime::Operations::VerifyDomain with skip_tls_probe_on_failure (#4969).
# Under Caddy on-demand TLS the status check opens a TLS handshake, and while
# no certificate exists that handshake makes Caddy start a new ACME order.
# The CLI asks to leave the probe out while an issuance failure is current.
# The name is still looked up, with no connection, so `resolving` follows
# DNS while the handshake is left out. The verify endpoints ask for the same
# with tls_probe_cooldown, for a while after the last recorded failure only.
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
  let(:lookup_result) do
    Onetime::DomainValidation::TlsProbe::Result.new(
      is_resolving: true, has_ssl: nil, addresses: ['203.0.113.10'], message: 'Resolves; certificate not checked'
    )
  end
  let(:tls_probe) do
    instance_double(Onetime::DomainValidation::TlsProbe, probe: probe_result, resolve_only: lookup_result)
  end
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

  # The lookup alone: no connection is opened, so no ACME order starts.
  it 'still looks the name up and reports whether it resolves', :aggregate_failures do
    result = verify(skip_tls_probe_on_failure: true)

    expect(tls_probe).to have_received(:resolve_only).with('caa.example.com')
    expect(tls_probe).not_to have_received(:probe)
    expect(result.is_resolving).to be(true)
    expect(result.ssl_ready).to be(false)
  end

  it 'reports a name that no longer resolves', :aggregate_failures do
    allow(tls_probe).to receive(:resolve_only).and_return(
      lookup_result.with(is_resolving: false, has_ssl: false, addresses: [], message: 'No A/AAAA records (NXDOMAIN)'),
    )

    result = verify(skip_tls_probe_on_failure: true)

    expect(result.is_resolving).to be(false)
    expect(result).to have_attributes(tls_probe_skipped: true, ssl_ready: false)
  end

  it 'leaves resolving unknown when the lookup could not tell', :aggregate_failures do
    allow(tls_probe).to receive(:resolve_only).and_return(
      lookup_result.with(is_resolving: nil, has_ssl: nil, addresses: [], message: 'DNS lookup failed (SERVFAIL)'),
    )

    result = verify(skip_tls_probe_on_failure: true)

    expect(result.is_resolving).to be_nil
    expect(result).to have_attributes(tls_probe_skipped: true, ssl_ready: false)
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
    expect(tls_probe).not_to have_received(:resolve_only)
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

  # What the customer and Colonel endpoints pass: the handshake waits until
  # the last failure is older than the cooldown.
  context 'with tls_probe_cooldown' do
    let(:cooldown) { described_class::TLS_PROBE_COOLDOWN }
    let(:now)      { Time.at(1_800_000_000) }

    before { allow(OT).to receive(:now).and_return(now) }

    def failed_ago(seconds, **extra)
      at_ms = (now.to_i - seconds) * 1000
      allow(domain).to receive(:certificate_issuance_data)
        .and_return(failure.merge('failed_at' => at_ms.to_s, **extra.transform_keys(&:to_s)))
    end

    it 'leaves the probe out while the failure is recent, and says when it runs again', :aggregate_failures do
      failed_ago(60)

      result = verify(tls_probe_cooldown: cooldown)

      expect(tls_probe).not_to have_received(:probe)
      expect(tls_probe).to have_received(:resolve_only).with('caa.example.com')
      expect(result).to have_attributes(
        tls_probe_skipped: true, ssl_ready: false, is_resolving: true, tls_probe_retry_at: now.to_i - 60 + cooldown,
      )
      expect(result.to_h).to include(tls_probe_retry_at: now.to_i - 60 + cooldown)
    end

    it 'probes once the cooldown has passed', :aggregate_failures do
      failed_ago(cooldown)

      result = verify(tls_probe_cooldown: cooldown)

      expect(tls_probe).to have_received(:probe).with('caa.example.com')
      expect(result).to have_attributes(tls_probe_skipped: false, tls_probe_retry_at: nil)
    end

    # The event carries Caddy's time, and the clocks of two hosts differ. A
    # time ahead of ours by more than the cooldown would leave the probe out
    # for longer than the cooldown.
    it 'does not wait longer than the cooldown for a failure dated in the future', :aggregate_failures do
      failed_ago(-30)
      expect(verify(tls_probe_cooldown: cooldown).tls_probe_retry_at).to eq(now.to_i + cooldown)

      failed_ago(-cooldown)
      expect(verify(tls_probe_cooldown: cooldown).tls_probe_skipped).to be(false)
    end

    it 'probes when the failure is a renewal' do
      failed_ago(60, renewal: 'true')

      expect(verify(tls_probe_cooldown: cooldown).tls_probe_skipped).to be(false)
    end

    it 'gives no time to a caller that leaves the probe out for as long as the failure is current' do
      failed_ago(60)

      expect(verify(skip_tls_probe_on_failure: true)).to have_attributes(tls_probe_skipped: true, tls_probe_retry_at: nil)
    end
  end
end
# rubocop:enable RSpec/SpecFilePathFormat
