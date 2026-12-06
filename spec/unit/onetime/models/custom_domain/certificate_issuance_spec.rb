# spec/unit/onetime/models/custom_domain/certificate_issuance_spec.rb
#
# frozen_string_literal: true

# CustomDomain::CertificateIssuance: what Caddy last reported about
# certificate issuance for a domain (cert_failed / cert_obtained), kept in
# its own hash so a full #save of a stale copy cannot undo it.
#
# Real datastore: the writers are MULTI blocks against the hashkey.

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

  describe '#record_certificate_failure!' do
    it 'records the time, the reason and whether it was a renewal' do
      domain.record_certificate_failure!(error: 'urn:ietf:params:acme:error:caa: CAA forbids', renewal: true,
                                         issuers: '[acme-v02.api.letsencrypt.org-directory]', at: 1_700_000_000)

      expect(domain.certificate_issuance_failure).to eq(
        failed_at: 1_700_000_000,
        reason: 'caa',
        renewal: true,
        failures: 1,
      )
    end

    it 'keeps the raw error and issuers out of the owner view and in the detail view' do
      domain.record_certificate_failure!(error: 'order https://acme.example/acct/123: dial tcp 10.0.0.5:6379', issuers: '[a b]', at: 1_700_000_000)

      expect(domain.certificate_issuance_failure).not_to include(:error, :issuers)
      expect(domain.certificate_issuance_failure(detail: true)).to include(
        error: 'order https://acme.example/acct/123: dial tcp 10.0.0.5:6379', issuers: '[a b]', reason: 'other',
      )
    end

    it 'does not let an older attempt replace a newer failure' do
      domain.record_certificate_failure!(error: 'newer CAA', at: 1_700_000_100)
      domain.record_certificate_failure!(error: 'older timeout', at: 1_700_000_000)

      expect(domain.certificate_issuance_failure(detail: true)).to include(failed_at: 1_700_000_100, error: 'newer CAA', failures: 2)
    end

    it 'counts failed attempts since the last success' do
      domain.record_certificate_failure!(error: 'first', at: 1_700_000_000)
      domain.record_certificate_failure!(error: 'second', at: 1_700_000_060)

      expect(domain.certificate_issuance_failure(detail: true)).to include(failed_at: 1_700_000_060, error: 'second', failures: 2)
    end

    it 'stores the error as one bounded line without control or format characters' do
      domain.record_certificate_failure!(error: "line one\nline\u202E two\u200B\t#{'x' * 2_000}", at: 1_700_000_000)

      error = domain.certificate_issuance_failure(detail: true)[:error]
      expect(error).to start_with('line one line two x')
      expect(error).not_to match(/[[:cntrl:]\p{Cf}]/)
      expect(error.length).to eq(described_class::CertificateIssuance::MAX_ERROR_LENGTH)
    end
  end

  describe '#record_certificate_obtained!' do
    it 'clears the failure and restarts the count' do
      domain.record_certificate_failure!(error: 'rate limited', at: 1_700_000_000)
      domain.record_certificate_obtained!(at: 1_700_000_100)

      expect(domain.certificate_issuance_failure).to be_nil

      domain.record_certificate_failure!(error: 'again', at: 1_700_000_200)
      expect(domain.certificate_issuance_failure(detail: true)).to include(failures: 1, error: 'again')
    end

    it 'leaves a failure that is newer than the success' do
      domain.record_certificate_failure!(error: 'rate limited', at: 1_700_000_100)
      domain.record_certificate_obtained!(at: 1_700_000_000)

      expect(domain.certificate_issuance_failure).to include(failed_at: 1_700_000_100)
    end

    it 'does not move the last success back when an older success arrives late' do
      domain.record_certificate_obtained!(at: 1_700_000_300)
      domain.record_certificate_obtained!(at: 1_700_000_100)
      domain.record_certificate_failure!(error: 'late', at: 1_700_000_200)

      expect(domain.certificate_issuance_failure).to be_nil
    end

    it 'ignores and does not count a failure older than the last success' do
      domain.record_certificate_obtained!(at: 1_700_000_200)
      domain.record_certificate_failure!(error: 'stale', at: 1_700_000_150)
      domain.record_certificate_failure!(error: 'new', at: 1_700_000_300)

      expect(domain.certificate_issuance_failure(detail: true)).to include(failures: 1, error: 'new')
    end
  end

  describe '#certificate_issuance_failure' do
    it 'is nil when nothing was recorded' do
      expect(domain.certificate_issuance_failure).to be_nil
    end

    def probed(not_before)
      { 'has_ssl' => true, 'ssl_active_from' => Time.at(not_before).utc.iso8601,
        'ssl_checked_unix' => 1_700_009_000 }.to_json
    end

    it 'is nil once the TLS probe has seen a certificate issued after the failure' do
      domain.record_certificate_failure!(error: 'timeout', at: 1_700_000_000)
      domain.vhost = probed(1_700_000_500)

      expect(domain.certificate_issuance_failure).to be_nil
    end

    it 'allows for a notBefore the CA backdated' do
      domain.record_certificate_failure!(error: 'timeout', at: 1_700_000_000)
      domain.vhost = probed(1_700_000_000 - 1_800)

      expect(domain.certificate_issuance_failure).to be_nil
    end

    # Regression (review of !5061): a certificate the probe already showed
    # when the failure arrived must not clear it, even inside the allowance
    # (issued by another web host shortly before, or by a CA that does not
    # backdate notBefore).
    it 'stays current when the probe still sees the certificate it saw at the failure' do
      domain.vhost = probed(1_700_000_000 - 600)
      domain.record_certificate_failure!(error: 'urn:ietf:params:acme:error:caa: CAA', at: 1_700_000_000)

      expect(domain.certificate_issuance_failure).to include(reason: 'caa')

      domain.vhost = probed(1_700_000_000 + 60)
      expect(domain.certificate_issuance_failure).to be_nil
    end

    # Regression (review of !5061): during a failing renewal the old
    # certificate is still valid and the probe keeps seeing it.
    it 'stays current for a failed renewal while the probe sees the old certificate' do
      domain.record_certificate_failure!(error: 'urn:ietf:params:acme:error:caa: CAA', renewal: true, at: 1_700_000_000)
      domain.vhost = probed(1_700_000_000 - (60 * 86_400))

      expect(domain.certificate_issuance_failure).to include(reason: 'caa', renewal: true)
    end

    it 'stays current when the probe blob has no notBefore' do
      domain.record_certificate_failure!(error: 'timeout', at: 1_700_000_000)
      domain.vhost = { 'has_ssl' => true, 'ssl_checked_unix' => 1_700_009_000 }.to_json

      expect(domain.certificate_issuance_failure).not_to be_nil
    end
  end

  it 'survives a full save of a copy loaded before the event' do
    stale = described_class.find_by_identifier(domain.identifier)
    domain.record_certificate_failure!(error: 'CAA forbids', at: 1_700_000_000)

    stale.updated = Familia.now.to_i
    stale.save

    expect(described_class.find_by_identifier(domain.identifier).certificate_issuance_failure)
      .to include(reason: 'caa')
  end

  it 'is part of the safe dump' do
    domain.record_certificate_failure!(error: 'CAA forbids', at: 1_700_000_000)

    dumped = domain.safe_dump[:certificate_issuance_failure]
    expect(dumped).to include(reason: 'caa', failed_at: 1_700_000_000)
    expect(dumped).not_to include(:error)
  end

  it 'is deleted with the domain' do
    domain.record_certificate_failure!(error: 'CAA forbids', at: 1_700_000_000)
    key = domain.certificate_issuance.dbkey

    domain.destroy!

    expect(Familia.dbclient.exists(key)).to eq(0)
  end

  it 'is cleared when an orphaned record is adopted' do
    # claim_orphaned_domain pins its WATCH to a pool the unit lane does not
    # install (see claim_orphan_ascii_spec).
    allow(Onetime).to receive(:with_pinned_dbclient) { |&block| block.call(Familia.dbclient) }
    orphan_name = "orphan-cert-#{suffix}.example.com"
    id          = write_legacy_custom_domain(orphan_name, org_id: nil)
    described_class.find_by_identifier(id).record_certificate_failure!(error: 'old owner', at: 1_700_000_000)

    claimed = described_class.create!(orphan_name, org.objid, adopt_orphan: true)

    expect([claimed.identifier, described_class.find_by_identifier(id).certificate_issuance_failure]).to eq([id, nil])
  ensure
    described_class.find_by_identifier(id)&.destroy! if id
    remove_legacy_custom_domain(id, orphan_name) if id
  end

  it 'is kept when the owning organization repeats its claim' do
    allow(Onetime).to receive(:with_pinned_dbclient) { |&block| block.call(Familia.dbclient) }
    domain.record_certificate_failure!(error: 'CAA forbids', at: 1_700_000_000)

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
      'context deadline exceeded' => 'other',
      '' => 'other',
    }.each do |error, reason|
      it "reads #{error[0, 40].inspect} as #{reason}" do
        expect(described_class.certificate_failure_reason(error)).to eq(reason)
      end
    end
  end
end
# rubocop:enable RSpec/SpecFilePathFormat
