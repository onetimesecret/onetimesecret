# spec/unit/onetime/models/custom_domain/certificate_issuance_spec.rb
#
# frozen_string_literal: true

# CustomDomain::CertificateIssuance: what Caddy last reported about
# certificate issuance for a domain (cert_failed / cert_obtained), kept in
# its own hash so a full #save of a stale copy cannot undo it.
#
# Real datastore: the writers are Lua scripts against the two keys.

require 'spec_helper'
require 'securerandom'

# rubocop:disable RSpec/SpecFilePathFormat
RSpec.describe Onetime::CustomDomain, 'certificate issuance', :datastore do
  include LegacyCustomDomainRecords

  let(:suffix) { SecureRandom.hex(4) }
  let(:org) { Onetime::Organization.new(display_name: "Cert #{suffix}").tap(&:save) }
  let(:domain) { described_class.create!("cert-#{suffix}.example.com", org.objid) }

  after do
    domain.destroy! if domain.exists?
    org.destroy! if org.exists?
  end

  # Event times are epoch milliseconds; the owner view reports seconds.
  def ms(seconds) = seconds * 1000

  describe '#record_certificate_failure!' do
    it 'records the time, the reason and whether it was a renewal' do
      domain.record_certificate_failure!(error: 'urn:ietf:params:acme:error:caa: CAA forbids', renewal: true,
                                         issuers: '[acme-v02.api.letsencrypt.org-directory]', at_ms: ms(1_700_000_000))

      expect(domain.certificate_issuance_failure).to eq(
        failed_at: 1_700_000_000,
        reason: 'caa',
        renewal: true,
        failures: 1,
      )
    end

    it 'keeps the raw error and issuers out of the owner view and in the detail view' do
      domain.record_certificate_failure!(error: 'order https://acme.example/acct/123: dial tcp 10.0.0.5:6379', issuers: '[a b]', at_ms: ms(1_700_000_000))

      expect(domain.certificate_issuance_failure).not_to include(:error, :issuers)
      expect(domain.certificate_issuance_failure(detail: true)).to include(
        error: 'order https://acme.example/acct/123: dial tcp 10.0.0.5:6379', issuers: '[a b]', reason: 'other',
      )
    end

    it 'does not let an older attempt replace a newer failure' do
      domain.record_certificate_failure!(error: 'newer CAA', at_ms: ms(1_700_000_100))
      domain.record_certificate_failure!(error: 'older timeout', at_ms: ms(1_700_000_000))

      expect(domain.certificate_issuance_failure(detail: true)).to include(failed_at: 1_700_000_100, error: 'newer CAA', failures: 2)
    end

    it 'counts failed attempts since the last success' do
      domain.record_certificate_failure!(error: 'first', at_ms: ms(1_700_000_000))
      domain.record_certificate_failure!(error: 'second', at_ms: ms(1_700_000_060))

      expect(domain.certificate_issuance_failure(detail: true)).to include(failed_at: 1_700_000_060, error: 'second', failures: 2)
    end

    it 'counts a redelivered event once' do
      2.times { domain.record_certificate_failure!(error: 'timeout', issuers: '[a]', at_ms: ms(1_700_000_000)) }

      expect(domain.certificate_issuance_failure).to include(failures: 1)
    end

    it 'writes nothing once the domain record is gone' do
      stale = described_class.find_by_identifier(domain.identifier)
      keys  = [domain.certificate_issuance.dbkey, domain.certificate_failure_attempts.dbkey]
      domain.destroy!

      stale.record_certificate_failure!(error: 'in flight', at_ms: ms(1_700_000_000))
      stale.record_certificate_obtained!(at_ms: ms(1_700_000_100))

      expect(keys.map { |key| Familia.dbclient.exists(key) }).to eq([0, 0])
    end

    it 'stores the error as one bounded line without control or format characters' do
      domain.record_certificate_failure!(error: "line one\nline\u202E two\u200B\t#{'x' * 2_000}", at_ms: ms(1_700_000_000))

      error = domain.certificate_issuance_failure(detail: true)[:error]
      expect(error).to start_with('line one line two x')
      expect(error).not_to match(/[[:cntrl:]\p{Cf}]/)
      expect(error.length).to eq(described_class::CertificateIssuance::MAX_ERROR_LENGTH)
    end
  end

  describe '#record_certificate_obtained!' do
    it 'clears the failure and restarts the count' do
      domain.record_certificate_failure!(error: 'rate limited', at_ms: ms(1_700_000_000))
      domain.record_certificate_obtained!(at_ms: ms(1_700_000_100))

      expect(domain.certificate_issuance_failure).to be_nil

      domain.record_certificate_failure!(error: 'again', at_ms: ms(1_700_000_200))
      expect(domain.certificate_issuance_failure(detail: true)).to include(failures: 1, error: 'again')
    end

    it 'leaves a failure that is newer than the success' do
      domain.record_certificate_failure!(error: 'rate limited', at_ms: ms(1_700_000_100))
      domain.record_certificate_obtained!(at_ms: ms(1_700_000_000))

      expect(domain.certificate_issuance_failure).to include(failed_at: 1_700_000_100)
    end

    it 'orders events within the same second by millisecond, in either delivery order' do
      domain.record_certificate_obtained!(at_ms: ms(1_700_000_000) + 100)
      domain.record_certificate_failure!(error: 'later', at_ms: ms(1_700_000_000) + 900)
      expect(domain.certificate_issuance_failure).to include(failed_at: 1_700_000_000)

      domain.clear_certificate_issuance!
      domain.record_certificate_failure!(error: 'later', at_ms: ms(1_700_000_000) + 900)
      domain.record_certificate_obtained!(at_ms: ms(1_700_000_000) + 100)
      expect(domain.certificate_issuance_failure).to include(failed_at: 1_700_000_000, failures: 1)
    end

    it 'counts only the attempts after a success that arrives late' do
      domain.record_certificate_failure!(error: 'first', at_ms: ms(1_700_000_010))
      domain.record_certificate_failure!(error: 'third', at_ms: ms(1_700_000_030))
      domain.record_certificate_obtained!(at_ms: ms(1_700_000_020))

      expect(domain.certificate_issuance_failure(detail: true)).to include(error: 'third', failures: 1)
    end

    it 'does not move the last success back when an older success arrives late' do
      domain.record_certificate_obtained!(at_ms: ms(1_700_000_300))
      domain.record_certificate_obtained!(at_ms: ms(1_700_000_100))
      domain.record_certificate_failure!(error: 'late', at_ms: ms(1_700_000_200))

      expect(domain.certificate_issuance_failure).to be_nil
    end

    it 'ignores and does not count a failure older than the last success' do
      domain.record_certificate_obtained!(at_ms: ms(1_700_000_200))
      domain.record_certificate_failure!(error: 'stale', at_ms: ms(1_700_000_150))
      domain.record_certificate_failure!(error: 'new', at_ms: ms(1_700_000_300))

      expect(domain.certificate_issuance_failure(detail: true)).to include(failures: 1, error: 'new')
    end
  end

  describe '#certificate_obtained_since_probe?' do
    it 'reports success between an earlier probe and a newer probe' do
      domain.vhost = { 'last_monitored_unix' => 1_700_000_000 }.to_json
      expect(domain).not_to be_certificate_obtained_since_probe

      domain.record_certificate_obtained!(at_ms: ms(1_700_000_005))
      expect(domain).to be_certificate_obtained_since_probe

      domain.vhost = { 'last_monitored_unix' => 1_700_000_010 }.to_json
      expect(domain).not_to be_certificate_obtained_since_probe
    end

    it 'defers to a newer issuance failure' do
      domain.record_certificate_obtained!(at_ms: ms(1_700_000_005))
      domain.record_certificate_failure!(error: 'timeout', at_ms: ms(1_700_000_010))

      expect(domain).not_to be_certificate_obtained_since_probe
    end
  end

  describe '#certificate_issuance_failure' do
    it 'is nil when nothing was recorded' do
      expect(domain.certificate_issuance_failure).to be_nil
    end

    it 'reads a datastore error as nil, and the bang form raises it' do
      allow(domain).to receive(:certificate_issuance_data).and_raise(Redis::CannotConnectError)
      allow(OT).to receive(:le)

      expect(domain.certificate_issuance_failure).to be_nil
      expect { domain.certificate_issuance_failure!(detail: true) }.to raise_error(Redis::CannotConnectError)
    end

    def probed(not_before)
      { 'has_ssl' => true, 'ssl_active_from' => Time.at(not_before).utc.iso8601,
        'ssl_checked_unix' => 1_700_009_000 }.to_json
    end

    it 'is nil once the TLS probe has seen a certificate issued after the failure' do
      domain.record_certificate_failure!(error: 'timeout', at_ms: ms(1_700_000_000))
      domain.vhost = probed(1_700_000_500)

      expect(domain.certificate_issuance_failure).to be_nil
    end

    it 'allows for a notBefore the CA backdated' do
      domain.record_certificate_failure!(error: 'timeout', at_ms: ms(1_700_000_000))
      domain.vhost = probed(1_700_000_000 - 1_800)

      expect(domain.certificate_issuance_failure).to be_nil
    end

    # Regression (review of !5061): a certificate the probe already showed
    # when the failure arrived must not clear it, even inside the allowance
    # (issued by another web host shortly before, or by a CA that does not
    # backdate notBefore).
    it 'stays current when the probe still sees the certificate it saw at the failure' do
      domain.vhost = probed(1_700_000_000 - 600)
      domain.record_certificate_failure!(error: 'urn:ietf:params:acme:error:caa: CAA', at_ms: ms(1_700_000_000))

      expect(domain.certificate_issuance_failure).to include(reason: 'caa')

      domain.vhost = probed(1_700_000_000 + 60)
      expect(domain.certificate_issuance_failure).to be_nil
    end

    # Regression (review of !5061): during a failing renewal the old
    # certificate is still valid and the probe keeps seeing it.
    it 'stays current for a failed renewal while the probe sees the old certificate' do
      domain.record_certificate_failure!(error: 'urn:ietf:params:acme:error:caa: CAA', renewal: true, at_ms: ms(1_700_000_000))
      domain.vhost = probed(1_700_000_000 - (60 * 86_400))

      expect(domain.certificate_issuance_failure).to include(reason: 'caa', renewal: true)
    end

    it 'records a recovery the probe saw, so a later failed handshake does not bring the failure back' do
      domain.record_certificate_failure!(error: 'timeout', at_ms: ms(1_700_000_000))

      expect(domain.note_certificate_seen!(Time.at(1_700_000_500))).to be(true)
      domain.vhost = { 'has_ssl' => false, 'ssl_checked_unix' => 1_700_009_000 }.to_json

      expect(domain.certificate_issuance_failure).to be_nil
      domain.record_certificate_failure!(error: 'next', at_ms: ms(1_700_000_600))
      expect(domain.certificate_issuance_failure).to include(failures: 1)
    end

    it 'does not record a recovery for the certificate seen at the failure' do
      domain.vhost = probed(1_700_000_000 - 600)
      domain.record_certificate_failure!(error: 'timeout', at_ms: ms(1_700_000_000))

      expect(domain.note_certificate_seen!(Time.at(1_700_000_000 - 600))).to be(false)
      expect(domain.certificate_issuance_failure).not_to be_nil
    end

    it 'keeps a newer failure written while a recovery is being recorded' do
      domain.record_certificate_failure!(error: 'older', at_ms: ms(1_700_000_000))
      domain.record_certificate_failure!(error: 'newer', at_ms: ms(1_700_090_000))

      # The recovery the probe computed against the older failure.
      domain.send(:run_certificate_script, described_class::CertificateIssuance::RECORD_RECOVERED_LUA,
                  [ms(1_700_000_000).to_s, *described_class::CertificateIssuance::FAILURE_FIELDS])

      expect(domain.certificate_issuance_failure(detail: true)).to include(error: 'newer')
    end

    it 'stays current when the probe blob has no notBefore' do
      domain.record_certificate_failure!(error: 'timeout', at_ms: ms(1_700_000_000))
      domain.vhost = { 'has_ssl' => true, 'ssl_checked_unix' => 1_700_009_000 }.to_json

      expect(domain.certificate_issuance_failure).not_to be_nil
    end
  end

  it 'survives a full save of a copy loaded before the event' do
    stale = described_class.find_by_identifier(domain.identifier)
    domain.record_certificate_failure!(error: 'CAA forbids', at_ms: ms(1_700_000_000))

    stale.updated = Familia.now.to_i
    stale.save

    expect(described_class.find_by_identifier(domain.identifier).certificate_issuance_failure)
      .to include(reason: 'caa')
  end

  it 'is part of the safe dump' do
    domain.record_certificate_failure!(error: 'CAA forbids', at_ms: ms(1_700_000_000))

    dumped = domain.safe_dump[:certificate_issuance_failure]
    expect(dumped).to include(reason: 'caa', failed_at: 1_700_000_000)
    expect(dumped).not_to include(:error)
  end

  it 'is deleted with the domain' do
    domain.record_certificate_failure!(error: 'CAA forbids', at_ms: ms(1_700_000_000))
    key = domain.certificate_issuance.dbkey

    domain.destroy!

    expect([Familia.dbclient.exists(key), Familia.dbclient.exists(domain.certificate_failure_attempts.dbkey)]).to eq([0, 0])
  end

  it 'is cleared when an orphaned record is adopted' do
    # claim_orphaned_domain pins its WATCH to a pool the unit lane does not
    # install (see claim_orphan_ascii_spec).
    allow(Onetime).to receive(:with_pinned_dbclient) { |&block| block.call(Familia.dbclient) }
    orphan_name = "orphan-cert-#{suffix}.example.com"
    id          = write_legacy_custom_domain(orphan_name, org_id: nil)
    described_class.find_by_identifier(id).record_certificate_failure!(error: 'old owner', at_ms: ms(1_700_000_000))

    claimed = described_class.create!(orphan_name, org.objid, adopt_orphan: true)

    expect([claimed.identifier, described_class.find_by_identifier(id).certificate_issuance_failure]).to eq([id, nil])
  ensure
    described_class.find_by_identifier(id)&.destroy! if id
    remove_legacy_custom_domain(id, orphan_name) if id
  end

  it 'is kept when the owning organization repeats its claim' do
    allow(Onetime).to receive(:with_pinned_dbclient) { |&block| block.call(Familia.dbclient) }
    domain.record_certificate_failure!(error: 'CAA forbids', at_ms: ms(1_700_000_000))

    described_class.claim_orphaned_domain(domain, org.objid)

    expect(described_class.find_by_identifier(domain.identifier).certificate_issuance_failure).to include(reason: 'caa')
  end

  describe '.certificate_failure_reason' do
    {
      'urn:ietf:params:acme:error:caa: CAA record for x prevents issuance' => 'caa',
      'urn:ietf:params:acme:error:rateLimited: too many certificates already issued' => 'rate_limited',
      'urn:ietf:params:acme:error:rejectedIdentifier: policy forbids issuing' => 'rejected',
      'urn:ietf:params:acme:error:dns: DNS problem: NXDOMAIN looking up A' => 'dns',
      'urn:ietf:params:acme:error:connection: Timeout during connect (likely firewall problem)' => 'validation',
      'urn:ietf:params:acme:error:unauthorized: Invalid response from http://x/.well-known' => 'validation',
      'urn:ietf:params:acme:error:dns: DNS problem: NXDOMAIN looking up A for caa.example.com' => 'dns',
      'urn:ietf:params:acme:error:serverInternal: CAA lookup failed' => 'other',
      'too many certificates already issued for caa.example.com' => 'rate_limited',
      'context deadline exceeded' => 'other',
      '' => 'other',
    }.each do |error, reason|
      it "reads #{error[0, 40].inspect} as #{reason}" do
        expect(described_class.certificate_failure_reason(error)).to eq(reason)
      end
    end
  end

  # Issue #4969: CertMagic retries a failed Let's Encrypt production order
  # against Let's Encrypt staging, and Caddy reports each retry under the
  # production issuer.
  describe '.certificate_test_ca_retry?' do
    let(:prod) { 'https://acme-v02.api.letsencrypt.org/directory' }
    let(:staging) { 'https://acme-staging-v02.api.letsencrypt.org/directory' }
    let(:issuers) { '[acme-v02.api.letsencrypt.org-directory acme.zerossl.com-v2-DV90]' }

    def error_for(directory)
      "[shop.example.com] Obtain: [shop.example.com] solving challenge: shop.example.com: " \
        "[shop.example.com] authorization failed: HTTP 403 urn:ietf:params:acme:error:caa (ca=#{directory})"
    end

    it 'is true for an attempt sent to a CA that is not among the issuers' do
      expect(described_class.certificate_test_ca_retry?(error_for(staging), issuers)).to be(true)
    end

    it 'is false for an attempt sent to a configured issuer' do
      expect(described_class.certificate_test_ca_retry?(error_for(prod), issuers)).to be(false)
    end

    it 'is false for an install whose configured CA is the staging CA' do
      expect(described_class.certificate_test_ca_retry?(
               error_for(staging), '[acme-staging-v02.api.letsencrypt.org-directory]',
             )).to be(false)
    end

    it 'is false when the error names no CA' do
      expect(described_class.certificate_test_ca_retry?('context deadline exceeded', issuers)).to be(false)
    end

    it 'is false for a configured CA whose directory URL names a port' do
      expect(described_class.certificate_test_ca_retry?(
               error_for('https://127.0.0.1:14000/dir'), '[127.0.0.1:14000-dir]',
             )).to be(false)
    end

    it 'is false when the event names no issuers' do
      expect(described_class.certificate_test_ca_retry?(error_for(staging), nil)).to be(false)
      expect(described_class.certificate_test_ca_retry?(error_for(staging), '')).to be(false)
    end

    ['[]', '[ ]'].each do |empty_list|
      it "counts a production failure when Caddy prints #{empty_list} as the issuer list" do
        expect(described_class.certificate_test_ca_retry?(error_for(prod), empty_list)).to be(false)
      end
    end

    # When unsure, count: dropping a real failure hides it from the owner.
    it 'is false when no issuer key can be derived from the CA URL' do
      expect(described_class.certificate_test_ca_retry?(error_for('https://ca.example.com/a|b'), issuers)).to be(false)
      expect(described_class.certificate_test_ca_retry?(error_for('https:///dir'), issuers)).to be(false)
    end
  end

  describe '.acme_issuer_key' do
    {
      'https://acme-v02.api.letsencrypt.org/directory' => 'acme-v02.api.letsencrypt.org-directory',
      'https://acme-staging-v02.api.letsencrypt.org/directory' => 'acme-staging-v02.api.letsencrypt.org-directory',
      'https://acme.zerossl.com/v2/DV90' => 'acme.zerossl.com-v2-DV90',
      'https://ca.example.com' => 'ca.example.com',
      'https://127.0.0.1:14000/dir' => '127.0.0.1:14000-dir',
    }.each do |directory, key|
      it "reads #{directory} as #{key}" do
        expect(described_class.acme_issuer_key(directory)).to eq(key)
      end
    end

    it 'is nil for a URL it cannot parse or that names no host' do
      expect(described_class.acme_issuer_key('https://ca.example.com/a|b')).to be_nil
      expect(described_class.acme_issuer_key('https:///dir')).to be_nil
    end
  end
end
# rubocop:enable RSpec/SpecFilePathFormat
