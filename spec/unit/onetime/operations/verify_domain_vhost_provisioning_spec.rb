# spec/unit/onetime/operations/verify_domain_vhost_provisioning_spec.rb
#
# frozen_string_literal: true

# Onetime::Operations::VerifyDomain and the virtual host at the certificate
# provider.
#
# The virtual host is created by verification, once ownership is verified,
# and never when the domain is added. Until then a provider that has no
# virtual host for the name is a known state: nothing is stored for it and
# the check is not recorded as failed.
#
# Real datastore: the examples read back what the check stored.

require 'spec_helper'
require 'securerandom'
require 'onetime/operations/verify_domain'

# rubocop:disable RSpec/SpecFilePathFormat
RSpec.describe Onetime::Operations::VerifyDomain, 'and the virtual host', :datastore do
  let(:suffix) { SecureRandom.hex(4) }
  let(:org) { Onetime::Organization.new(display_name: "Verify vhost #{suffix}").tap(&:save) }
  let(:records) { [] }
  # The client raises on a 404 and the strategy reports the message.
  let(:not_found) { { ready: false, message: "Error: Could not find Virtual Host: vhost-#{suffix}.example.com" } }
  let(:found) { { ready: true, has_ssl: true, is_resolving: true, data: { 'status' => 'ACTIVE_SSL' } } }
  let(:strategy) do
    instance_double(
      Onetime::DomainValidation::BaseStrategy,
      request_certificate: { status: 'requested', message: 'Virtual host created', data: { 'status' => 'PENDING' } },
      delete_vhost: { deleted: true },
      proves_ownership?: true,
      bulk_rate_limit: 0,
    )
  end

  after do
    records.each do |rec|
      rec.destroy! if rec.exists?
    rescue StandardError => ex
      warn "[verify_domain_vhost_provisioning_spec cleanup] #{ex.class}: #{ex.message}"
    end
    org.destroy! if org.exists?
  end

  def create
    Onetime::CustomDomain.create!("vhost-#{suffix}.example.com", org.objid).tap { |rec| records << rec }
  end

  def reload(rec)
    Onetime::CustomDomain.find_by_identifier(rec.identifier)
  end

  def create_with_stale_status(cached_status)
    rec                       = create
    rec.vhost                 = cached_status
    rec.vhost_fetch_failed_at = 1_700_000_000
    rec.save
    rec.record_certificate_failure!(error: 'CAA forbids issuance', at_ms: 1_700_000_001_000)
    rec
  end

  def verify(rec, txt_validated:)
    allow(strategy).to receive(:validate_ownership)
      .and_return({ validated: txt_validated, message: 'TXT check', data: [{ 'match' => txt_validated }] })
    allow(strategy).to receive(:check_status).and_return(not_found, found)
    described_class.new(domain: rec, strategy: strategy, persist: true).call
  end

  # A skipped probe still looks the name up (TlsProbe#resolve_only), with no
  # connection. When that lookup could not tell, nothing about the status is
  # stored and the time of the last failed check is left as it was.
  def verify_with_skipped_probe(rec, lookup)
    tls_probe = instance_double(Onetime::DomainValidation::TlsProbe, resolve_only: lookup)
    caddy     = Onetime::DomainValidation::CaddyOnDemandStrategy.new(tls_probe: tls_probe)
    allow(caddy).to receive(:validate_ownership).and_return({ validated: true, data: [] })

    described_class.new(domain: rec, strategy: caddy, persist: true, skip_tls_probe_on_failure: true).call
  end

  def lookup_result(**)
    Onetime::DomainValidation::TlsProbe::Result.new(message: 'lookup', **)
  end

  it 'preserves cached status and its failed-read timestamp on a skipped probe whose lookup could not tell',
    :aggregate_failures do
    cached_status = { 'status' => 'ACTIVE_SSL' }.to_json
    rec           = create_with_stale_status(cached_status)

    result = verify_with_skipped_probe(rec, lookup_result(is_resolving: nil, has_ssl: nil))
    stored = reload(rec)

    expect(result).to have_attributes(persisted: true, tls_probe_skipped: true, is_resolving: nil)
    expect(stored.vhost).to eq(cached_status)
    expect(stored.vhost_fetch_failed_at.to_i).to eq(1_700_000_000)
  end

  # The domain was checked before its address record existed, its first
  # certificate order failed, and DNS has since been fixed. The skipped
  # probe must not leave `resolving` false: the ACME ask endpoint requires
  # it before Caddy may obtain a certificate.
  it 'stores resolving from the lookup on a skipped probe', :aggregate_failures do
    rec           = create_with_stale_status({ 'source' => 'tls_probe', 'status' => 'DNS_INCORRECT' }.to_json)
    rec.resolving = false
    rec.save

    result = verify_with_skipped_probe(rec, lookup_result(is_resolving: true, has_ssl: nil, addresses: ['203.0.113.10']))
    stored = reload(rec)

    expect(result).to have_attributes(persisted: true, tls_probe_skipped: true, is_resolving: true, ssl_ready: false)
    expect(stored.resolving).to be(true)
    expect(stored.parse_vhost).to include('status' => 'PENDING_SSL', 'is_resolving' => true, 'ssl_inconclusive' => true)
    expect(stored.vhost_fetch_failed_at).to be_nil
  end

  it 'stores a name that stopped resolving on a skipped probe', :aggregate_failures do
    rec           = create_with_stale_status({ 'source' => 'tls_probe', 'status' => 'PENDING_SSL' }.to_json)
    rec.resolving = true
    rec.save

    result = verify_with_skipped_probe(rec, lookup_result(is_resolving: false, has_ssl: false))
    stored = reload(rec)

    expect(result).to have_attributes(tls_probe_skipped: true, is_resolving: false)
    expect(stored.resolving).to be(false)
    expect(stored.parse_vhost).to include('status' => 'DNS_INCORRECT', 'is_resolving' => false)
  end

  it 'does not create it while ownership is not verified, and records no failed check' do
    rec    = create
    result = verify(rec, txt_validated: false)
    stored = reload(rec)

    expect(strategy).not_to have_received(:request_certificate)
    expect([result.ssl_ready, result.is_resolving, stored.vhost, stored.vhost_fetch_failed_at])
      .to eq([nil, nil, nil, nil])
  end

  it 'creates it when the TXT check passes in this run, and stores the status read after' do
    rec    = create
    result = verify(rec, txt_validated: true)

    expect(strategy).to have_received(:request_certificate).with(rec).once
    expect([result.current_state, result.ssl_ready, reload(rec).parse_vhost['status']])
      .to eq([:verified, true, 'ACTIVE_SSL'])
  end

  it 'checks an absent virtual host without mutating the provider in dry-run mode' do
    rec    = create
    before = Onetime::CustomDomain.dbclient.hgetall(rec.dbkey)
    allow(strategy).to receive(:validate_ownership)
      .and_return({ validated: true, message: 'TXT check', data: [{ 'match' => true }] })
    allow(strategy).to receive(:check_status).and_return(not_found)

    result = described_class.new(domain: rec, strategy: strategy, persist: false).call

    expect(strategy).not_to have_received(:request_certificate)
    expect(strategy).not_to have_received(:delete_vhost)
    expect(Onetime::CustomDomain.dbclient.hgetall(rec.dbkey)).to eq(before)
    expect(result.persisted).to be(false)
  end

  # Another change to the same name has the name lock: a second verification
  # creating the virtual host (the refresh job and a click on Verify, or two
  # clicks), a removal, a transfer or the orphaned-vhost chore. This run
  # neither creates the virtual host nor asks the provider, and stores no
  # virtual host state: that is the lock owner's to write. The TXT result is
  # this run's own answer and is stored, so the outcome the caller is given
  # matches the record.
  context 'while another change has the name lock' do
    def verify_while_locked(rec, copy: rec, txt_validated: true)
      lock  = Onetime::CustomDomain.vhost_lock(rec.display_domain)
      token = lock.acquire(ttl: 60)
      yield if block_given?
      result = verify(copy, txt_validated: txt_validated)
      [result, lock.held_by?(token)]
    ensure
      lock&.release(token) if token
    end

    it 'stores a passing TXT check and no virtual host state', :aggregate_failures do
      rec               = create
      result, lock_kept = verify_while_locked(rec)
      stored            = reload(rec)

      expect(strategy).not_to have_received(:request_certificate)
      expect(strategy).not_to have_received(:check_status)
      expect([result.dns_outcome, result.persisted, result.error]).to eq([:validated, true, nil])
      expect([stored.ownership_verified, stored.verified_confirmed_at.to_i.positive?]).to eq([true, true])
      expect([result.ssl_ready, result.is_resolving, stored.vhost, stored.resolving, stored.vhost_fetch_failed_at])
        .to eq([nil, nil, nil, nil, nil])
      expect(lock_kept).to be(true)
    end

    # persisted is true for the TXT result alone here. A caller that needs
    # the stored virtual host status to be current reads this flag.
    it 'reports that the virtual host was not checked', :aggregate_failures do
      rec     = create
      result, = verify_while_locked(rec)

      expect([result.persisted, result.vhost_check_skipped]).to eq([true, true])
      expect(result.to_h).to include(vhost_check_skipped: true)
      expect(verify(reload(rec), txt_validated: true).vhost_check_skipped).to be(false)
    end

    it 'stores a failed TXT check', :aggregate_failures do
      rec                    = create
      rec.ownership_verified = true
      rec.resolving          = true
      rec.save

      result, = verify_while_locked(rec, txt_validated: false)

      expect(strategy).not_to have_received(:check_status)
      expect([result.demoted?, result.persisted, reload(rec).ownership_verified]).to eq([true, true, false])
    end

    # The copy was loaded before the lock owner cleared the stored virtual
    # host. A full save of it would put the old blob back.
    it 'does not put back virtual host state the lock owner cleared', :aggregate_failures do
      rec     = create_with_stale_status({ 'status' => 'ACTIVE_SSL' }.to_json)
      copy    = reload(rec)
      result, = verify_while_locked(rec, copy: copy) do
        Onetime::CustomDomain.dbclient.hdel(rec.dbkey, 'vhost', 'vhost_fetch_failed_at')
      end
      stored  = reload(rec)

      expect([result.persisted, stored.ownership_verified]).to eq([true, true])
      expect([stored.vhost, stored.vhost_fetch_failed_at]).to eq([nil, nil])
    end

    it 'stores nothing for a record the lock owner removed', :aggregate_failures do
      rec     = create
      copy    = reload(rec)
      result, = verify_while_locked(rec, copy: copy) { rec.destroy! }

      expect(result.persisted).to be(false)
      expect([copy.exists?, Onetime::CustomDomain.dbclient.hgetall(rec.dbkey)]).to eq([false, {}])
    end
  end

  it 'creates it for a domain an operator override keeps verified' do
    rec                      = create
    rec.ownership_verified   = true
    rec.verified_by_override = true
    rec.resolving            = true
    rec.save

    result = verify(rec, txt_validated: false)

    expect(strategy).to have_received(:request_certificate).with(rec).once
    expect([result.override_held, result.ssl_ready]).to eq([true, true])
  end

  it 'does not create it for a domain this run demotes' do
    rec                    = create
    rec.ownership_verified = true
    rec.resolving          = true
    rec.save

    result = verify(rec, txt_validated: false)

    expect(strategy).not_to have_received(:request_certificate)
    expect([result.demoted?, reload(rec).vhost]).to eq([true, nil])
  end
end
# rubocop:enable RSpec/SpecFilePathFormat
