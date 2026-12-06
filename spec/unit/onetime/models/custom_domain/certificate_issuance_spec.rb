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
    it 'records the time, the error and whether it was a renewal' do
      domain.record_certificate_failure!(error: 'urn:ietf:params:acme:error:caa: CAA forbids', renewal: true, at: 1_700_000_000)

      expect(domain.certificate_issuance_failure).to eq(
        failed_at: 1_700_000_000,
        error: 'urn:ietf:params:acme:error:caa: CAA forbids',
        renewal: true,
        failures: 1,
      )
    end

    it 'counts failed attempts since the last success' do
      domain.record_certificate_failure!(error: 'first', at: 1_700_000_000)
      domain.record_certificate_failure!(error: 'second', at: 1_700_000_060)

      expect(domain.certificate_issuance_failure).to include(failed_at: 1_700_000_060, error: 'second', failures: 2)
    end

    it 'stores the error as one bounded line' do
      domain.record_certificate_failure!(error: "line one\nline two\t#{'x' * 2_000}", at: 1_700_000_000)

      error = domain.certificate_issuance_failure[:error]
      expect(error).to start_with('line one line two x')
      expect(error).not_to match(/[[:cntrl:]]/)
      expect(error.length).to eq(described_class::CertificateIssuance::MAX_ERROR_LENGTH)
    end
  end

  describe '#record_certificate_obtained!' do
    it 'clears the failure and restarts the count' do
      domain.record_certificate_failure!(error: 'rate limited', at: 1_700_000_000)
      domain.record_certificate_obtained!(at: 1_700_000_100)

      expect(domain.certificate_issuance_failure).to be_nil

      domain.record_certificate_failure!(error: 'again', at: 1_700_000_200)
      expect(domain.certificate_issuance_failure).to include(failures: 1, error: 'again')
    end
  end

  describe '#certificate_issuance_failure' do
    it 'is nil when nothing was recorded' do
      expect(domain.certificate_issuance_failure).to be_nil
    end

    it 'is nil once the TLS probe has seen a valid certificate after the failure' do
      domain.record_certificate_failure!(error: 'timeout', at: 1_700_000_000)
      domain.vhost = { 'has_ssl' => true, 'ssl_checked_unix' => 1_700_000_500 }.to_json

      expect(domain.certificate_issuance_failure).to be_nil
    end

    it 'stays current when the probe saw a certificate only before the failure' do
      domain.record_certificate_failure!(error: 'timeout', at: 1_700_000_000)
      domain.vhost = { 'has_ssl' => true, 'ssl_checked_unix' => 1_699_999_000 }.to_json

      expect(domain.certificate_issuance_failure).to include(error: 'timeout')
    end
  end

  it 'survives a full save of a copy loaded before the event' do
    stale = described_class.find_by_identifier(domain.identifier)
    domain.record_certificate_failure!(error: 'CAA forbids', at: 1_700_000_000)

    stale.updated = Familia.now.to_i
    stale.save

    expect(described_class.find_by_identifier(domain.identifier).certificate_issuance_failure)
      .to include(error: 'CAA forbids')
  end

  it 'is part of the safe dump' do
    domain.record_certificate_failure!(error: 'CAA forbids', at: 1_700_000_000)

    expect(domain.safe_dump[:certificate_issuance_failure]).to include(error: 'CAA forbids', failed_at: 1_700_000_000)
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
end
# rubocop:enable RSpec/SpecFilePathFormat
