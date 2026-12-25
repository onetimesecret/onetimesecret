# spec/unit/onetime/models/custom_domain/writes_without_pool_spec.rb
#
# frozen_string_literal: true

# A process whose boot stopped before SetupConnectionPool finished has no
# connection pool. Familia may then answer the WATCH and the MULTI of one
# guarded write with two clients, so a removal, a move or another write in
# between would not discard it. The guards of CustomDomain
# (CustomDomain::IdentityGuard) and of its config records
# (GuardedConfigWrites) refuse such a write.

require 'spec_helper'
require 'securerandom'

# rubocop:disable RSpec/SpecFilePathFormat
RSpec.describe Onetime::CustomDomain, 'guarded writes without a connection pool', :datastore do
  include OnetimeStateHelpers

  let(:suffix) { SecureRandom.hex(4) }
  let(:org) { Onetime::Organization.new(display_name: "No pool #{suffix}").tap(&:save) }
  let(:other_org) { Onetime::Organization.new(display_name: "No pool other #{suffix}").tap(&:save) }
  let(:record) { described_class.create!("no-pool-#{suffix}.com", org.objid) }
  let(:copy) { described_class.find_by_identifier(record.identifier) }
  let(:refused) { raise_error(Onetime::Problem, /Database pool not initialized/) }

  after do
    described_class.find_by_identifier(record.identifier)&.destroy!
    [org, other_org].each { |organization| Onetime::Organization.load(organization.objid)&.destroy! }
  end

  def without_pool
    snapshot                    = snapshot_familia_pool_config
    Onetime::Runtime.update_infrastructure(database_pool: nil)
    Familia.connection_provider = nil
    yield
  ensure
    restore_familia_pool_config(snapshot)
  end

  def stored
    described_class.dbclient.hgetall(record.dbkey)
  end

  {
    'save' => ->(rec, _org) { rec.save },
    'commit_fields' => ->(rec, _org) { rec.commit_fields },
    'atomic_write' => ->(rec, _org) { rec.atomic_write { rec.status = 'changed' } },
    'save_fields' => ->(rec, _org) { rec.save_fields(:status) },
    'a fast writer' => ->(rec, _org) { rec.status!('changed') },
    'save_brand_settings' => ->(rec, _org) { rec.save_brand_settings('product_name' => 'Changed') },
    'move_to_organization' => ->(rec, org) { rec.move_to_organization(org.objid) { nil } },
  }.each do |writer, write|
    it "refuses #{writer}, and writes nothing", :aggregate_failures do
      copy.status = 'changed'
      new_org     = other_org
      before      = stored

      without_pool { expect { write.call(copy, new_org) }.to refused }
      expect(stored).to eq(before)
      expect(copy.brand.hgetall).not_to include('product_name')
    end
  end

  it 'refuses to store a new record', :aggregate_failures do
    rec = described_class.new(display_domain: "no-pool-new-#{suffix}.com", org_id: org.objid)

    without_pool { expect { rec.save }.to refused }
    expect(rec.exists?).to be(false)
  end

  describe 'a config record' do
    let(:config_class) { described_class::HomepageConfig }

    before do
      config_class.delete_for_domain!(record.identifier)
    end

    after { config_class.delete_for_domain!(record.identifier) }

    it 'is not created', :aggregate_failures do
      without_pool do
        expect { config_class.upsert(domain_id: record.identifier, enabled: true) }.to refused
      end
      expect(config_class.exists_for_domain?(record.identifier)).to be(false)
    end

    it 'is not updated or deleted', :aggregate_failures do
      config_class.upsert(domain_id: record.identifier, enabled: true)

      without_pool do
        expect { config_class.upsert(domain_id: record.identifier, enabled: false) }.to refused
        expect { config_class.delete_for_domain!(record.identifier) }.to refused
      end
      expect(config_class.find_by_domain_id(record.identifier).enabled?).to be(true)
    end
  end

  it 'still reads' do
    id = record.identifier

    without_pool { expect(described_class.find_by_identifier(id).status).to eq(record.status) }
  end
end
# rubocop:enable RSpec/SpecFilePathFormat
