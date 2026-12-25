# frozen_string_literal: true

require 'spec_helper'
require_relative '../../../../migrations/2026-11-29/20261129_01_remove_feedback_data'

RSpec.describe Onetime::Migrations::RemoveFeedbackData, :aggregate_failures do
  include OnetimeStateHelpers

  let(:server) { "redis://127.0.0.1:#{Lanes::DatastorePool::TEST_DATASTORE_PORT}" }
  let(:default_uri) { "#{server}/0" }

  # Seed and inspect each DB independently. The application's pool returns a
  # default-DB connection even for Familia.dbclient(11).
  let(:db) { [0, 5, 11].to_h { |number| [number, Redis.new(url: "#{server}/#{number}")] } }
  let(:prefix) { "migration:#{SecureRandom.hex(10)}" }

  around do |example|
    snapshot    = snapshot_familia_pool_config
    Familia.uri = default_uri
    pool        = ConnectionPool.new(size: 1, timeout: 5) { Onetime.create_pooled_dbclient(default_uri) }

    Onetime::Runtime.update_infrastructure(database_pool: pool)
    Familia.connection_provider = Onetime.pooled_connection_provider(pool)
    example.run
  ensure
    restore_familia_pool_config(snapshot)
    pool&.shutdown(&:close)
  end

  # The DB numbers are fixed for this regression. Namespace only our own
  # fixtures so we never clear another lane's keys in either DB.
  def instances = "#{prefix}:feedback:instances"
  def legacy = "#{prefix}:onetime:feedback"
  def counter = "#{prefix}:feedback:submissions:198.51.100.7"
  def lockout = "#{prefix}:feedback:locked:203.0.113.9"
  def neighbor = "#{prefix}:invite_attempts:198.51.100.7"

  before do
    [:MESSAGE_KEYS, :RATE_LIMIT_PATTERNS].each do |name|
      keys = described_class.const_get(name).map { |key| "#{prefix}:#{key}" }
      stub_const("#{described_class}::#{name}", keys.freeze)
    end
  end

  after do
    db.each_value do |client|
      client.del(instances, legacy, counter, lockout, neighbor)
      client.close
    end
  end

  def migration(run: false)
    described_class.new(run: run).tap(&:prepare)
  end

  def migrate(run: false)
    job = migration(run: run)
    expect(job.migrate).to be(true)
    job.stats
  end

  it 'counts one message in DB 0 once when DB 11 is empty' do
    db[0].zadd(instances, 1, 'first')
    expect(migrate).to include(would_delete_messages: 1, would_delete_message_keys: 1)
    expect(db[0].zcard(instances)).to eq(1)
    expect(migrate(run: true)).to include(deleted_messages: 1, deleted_message_keys: 1)
    expect(db[0].exists?(instances)).to be(false)
  end

  it 'does not open another connection to look for historical data' do
    db[0].zadd(legacy, 1, 'old')
    Familia.dbclient.ping # Warm the application pool before checking for extra connections.
    expect(Redis).not_to receive(:new)

    expect(migration.migration_needed?).to be(true)
    expect(migrate).to include(would_delete_messages: 1)
    expect(migrate(run: true)).to include(deleted_messages: 1)
    expect(migration.migration_needed?).to be(false)
  end

  { '0' => 0, '11' => 11, '5' => 5, '0?db=0' => 0 }.each do |path, selected|
    context "with the application configured for /#{path}" do
      let(:default_uri) { "#{server}/#{path}" }
      let(:current) { db.fetch(selected) }
      let(:others) { db.except(selected).values }

      before do
        others.each do |client|
          client.zadd(instances, 1, 'other')
          client.zadd(legacy, 2, 'older')
          client.setex(counter, 600, '3')
          client.setex(lockout, 600, '4')
        end
        current.setex(neighbor, 600, 'keep')
      end

      def expect_others_unchanged
        others.each do |client|
          expect(client.zrange(instances, 0, -1)).to eq(['other'])
          expect(client.zrange(legacy, 0, -1)).to eq(['older'])
          expect(client.mget(counter, lockout)).to eq(%w[3 4])
        end
      end

      it 'ignores feedback and rate limits that exist only in other databases' do
        expect(migration.migration_needed?).to be(false)
        expect(migrate.values_at(:would_delete_messages, :would_delete_rate_limit_keys)).to eq([0, 0])
        expect(migrate(run: true).values_at(:deleted_messages, :deleted_rate_limit_keys)).to eq([0, 0])
        expect_others_unchanged
      end

      it 'previews and removes feedback once in the configured database only' do
        current.zadd(instances, [[1, 'first'], [2, 'second']])
        current.zadd(legacy, 3, 'old')
        current.setex(counter, 600, '2')
        current.setex(lockout, 600, '1')

        expect(migration.migration_needed?).to be(true)
        expect(migrate).to include(would_delete_messages: 3, would_delete_message_keys: 2, would_delete_rate_limit_keys: 2)
        expect(current.zcard(instances)).to eq(2)
        expect(current.zcard(legacy)).to eq(1)
        expect(current.mget(counter, lockout)).to eq(%w[2 1])
        expect_others_unchanged

        expect(migrate(run: true)).to include(deleted_messages: 3, deleted_message_keys: 2, deleted_rate_limit_keys: 2)
        expect(current.exists(instances, legacy, counter, lockout)).to eq(0)
        expect(Familia.dbclient.get(neighbor)).to eq('keep')
        expect(migration.migration_needed?).to be(false)
        rerun = migrate(run: true)
        expect(rerun.values_at(:deleted_messages, :deleted_message_keys, :deleted_rate_limit_keys)).to eq([0, 0, 0])
        expect_others_unchanged
      end
    end
  end
end
