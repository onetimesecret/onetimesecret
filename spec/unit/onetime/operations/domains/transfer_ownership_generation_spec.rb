# spec/unit/onetime/operations/domains/transfer_ownership_generation_spec.rb
#
# frozen_string_literal: true

# What a transfer between two organizations ends: the SSO configuration of
# the organization that gives the domain up, and the ownership generation its
# SAML identities and SSO sessions carry. Sign-in through a real SAML response
# is covered by apps/web/auth/spec/integration/full/tenant_saml_sso_spec.rb.
#
# Real datastore: the transfer is one WATCH/MULTI/EXEC.

require 'spec_helper'
require 'securerandom'
require 'onetime/operations/domains/transfer'

RSpec.describe Onetime::Operations::Domains::Transfer, 'ownership generation', :datastore do
  let(:suffix) { SecureRandom.hex(4) }
  let(:org_a) { Onetime::Organization.new(display_name: "Transfer A #{suffix}").tap(&:save) }
  let(:org_b) { Onetime::Organization.new(display_name: "Transfer B #{suffix}").tap(&:save) }
  let(:domain) { Onetime::CustomDomain.create!("move-#{suffix}.example.com", org_a.objid) }
  let(:sso_config) { Onetime::CustomDomain::SsoConfig }

  # The unit lane boots without the connection pool (see claim_orphan_ascii_spec).
  before do
    allow(Onetime).to receive(:with_pinned_dbclient) { |&block| block.call(Familia.dbclient) }
    create_config(domain)
  end

  after do
    stored&.destroy!
    [org_a, org_b].each { |org| org.destroy! if org.exists? }
  end

  def create_config(for_domain)
    # No encrypted field: this lane has no encryption key.
    sso_config.new(domain_id: for_domain.identifier, outcome_generation: suffix, enabled: 'true').save
  end

  def stored = Onetime::CustomDomain.find_by_identifier(domain.identifier)

  def transfer(copy, to_org, dry_run: false)
    described_class.new(domain: copy, to_org: to_org, actor: 'ur1colonelpub', dry_run: dry_run).call
  end

  it 'removes the SSO config, its sign-in outcome and its listing' do
    Onetime::CustomDomain::SsoSigninOutcome.record_success!(
      domain.identifier, config: sso_config.find_by_domain_id(domain.identifier)
    )

    transfer(stored, org_b)

    expect(sso_config.find_by_domain_id(domain.identifier)).to be_nil
    expect(sso_config.instances.member?(domain.identifier)).to be(false)
    expect(Onetime::CustomDomain::SsoSigninOutcome.load(domain.identifier)).to be_nil
  end

  it 'counts each change of organization, on the copy and on the stored record' do
    expect(stored.ownership_generation.to_i).to eq(0)

    copy = stored
    transfer(copy, org_b)
    expect([copy.ownership_generation, stored.ownership_generation]).to eq([1, 1])

    transfer(stored, org_a)
    expect(stored.ownership_generation).to eq(2)
  end

  it 'keeps SSO as it is when the domain already has the organization' do
    transfer(stored, org_a)

    expect(stored.ownership_generation.to_i).to eq(0)
    expect(sso_config.exists_for_domain?(domain.identifier)).to be(true)
  end

  it 'changes nothing in a dry run or when the transaction fails' do
    transfer(stored, org_b, dry_run: true)
    failing = stored
    allow(failing).to receive(:add_to_organization_domains).and_raise(Onetime::Problem, 'listing failed')
    expect { transfer(failing, org_b) }.to raise_error(StandardError)

    expect(stored.ownership_generation.to_i).to eq(0)
    expect(sso_config.exists_for_domain?(domain.identifier)).to be(true)
  end

  # org_id is the same again, so the guard against copies of a moved record
  # lets this save through.
  it 'is not set back by a save of a copy from before the domain left and came back' do
    old_copy = stored
    transfer(stored, org_b)
    transfer(stored, org_a)

    expect(old_copy.ownership_unchanged?).to be(false)
    old_copy.save

    expect(stored.ownership_generation).to eq(2)
  end

  it 'records in the audit event whether a config was removed' do
    recorded = []
    allow(Onetime::ColonelAuditEvent).to receive(:record) { |**event| recorded << event[:detail][:sso_config_removed] }

    transfer(stored, org_b)
    transfer(stored, org_a)

    expect(recorded).to eq([true, false])
  end
end
