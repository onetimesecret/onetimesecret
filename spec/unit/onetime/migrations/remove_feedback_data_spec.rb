# frozen_string_literal: true

require 'spec_helper'
require_relative '../../../../migrations/2026-11-29/20261129_01_remove_feedback_data'

RSpec.describe Onetime::Migrations::RemoveFeedbackData, :aggregate_failures do
  include OnetimeStateHelpers

  let(:server) { "redis://127.0.0.1:#{Lanes::DatastorePool::TEST_DATASTORE_PORT}" }
  let(:default_uri) { "#{server}/0" }

  # Seed and inspect each DB independently. The application's pool returns a
  # default-DB connection even for Familia.dbclient(11).
  let(:db) { [0, 11].to_h { |number| [number, Redis.new(url: "#{server}/#{number}")] } }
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

  it 'detects and deletes legacy feedback when only DB 11 has messages' do
    expect(migration.migration_needed?).to be(false)
    db[11].zadd(legacy, 1, 'old')
    expect(migration.migration_needed?).to be(true)
    expect(migrate).to include(would_delete_messages: 1, would_delete_message_keys: 1)
    expect(db[11].zcard(legacy)).to eq(1)
    expect(migrate(run: true)).to include(deleted_messages: 1, deleted_message_keys: 1)
    expect(db[11].exists?(legacy)).to be(false)
    expect(migration.migration_needed?).to be(false)
  end

  context 'with feedback in both databases' do
    before do
      db[0].zadd(instances, [[1, 'first'], [2, 'second']])
      db[0].zadd(legacy, 3, 'old')
      db[11].zadd(legacy, [[4, 'older'], [5, 'oldest']])
      db[11].zadd(instances, [[6, 'another'], [7, 'last']])
      db[0].setex(counter, 600, '2')
      db[0].setex(lockout, 600, '1')
      db[11].setex(counter, 600, '3')
      db[0].setex(neighbor, 600, 'default')
      db[11].setex(neighbor, 600, 'legacy')
    end

    it 'previews both sets in each DB without deleting any keys' do
      expect(migrate).to include(would_delete_messages: 7, would_delete_message_keys: 4, would_delete_rate_limit_keys: 2)
      expect(db[0].zcard(instances)).to eq(2)
      expect(db[0].zcard(legacy)).to eq(1)
      expect(db[11].zcard(legacy)).to eq(2)
      expect(db[11].zcard(instances)).to eq(2)
      expect(db[0].mget(counter, lockout)).to eq(%w[2 1])
    end

    it 'deletes both sets in each DB and only default-DB rate limits' do
      expect(migrate(run: true)).to include(deleted_messages: 7, deleted_message_keys: 4, deleted_rate_limit_keys: 2)
      expect(db[0].exists(instances, legacy, counter, lockout)).to eq(0)
      expect(db[11].exists(legacy, instances)).to eq(0)
      expect(db[11].mget(counter, neighbor)).to eq(%w[3 legacy])
      expect(db[0].get(neighbor)).to eq('default')
      expect(Familia.dbclient.get(neighbor)).to eq('default')
    end

    it 'has nothing left to delete on a rerun' do
      migrate(run: true)
      expect(migration.migration_needed?).to be(false)
      rerun = migrate(run: true)
      expect(rerun.values_at(:deleted_messages, :deleted_message_keys, :deleted_rate_limit_keys)).to eq([0, 0, 0])
    end
  end

  it 'leaves default feedback intact when DB 11 is unavailable' do
    db[0].zadd(instances, 1, 'first')
    unavailable = instance_double(Redis, close: nil)
    allow(unavailable).to receive(:exists?).and_raise(Redis::CannotConnectError)
    allow(Redis).to receive(:new).and_call_original
    allow(Redis).to receive(:new).with(hash_including(db: 11)).and_return(unavailable)

    expect { migrate(run: true) }.to raise_error(Redis::CannotConnectError)
    expect(unavailable).to have_received(:close)
    expect(db[0].zcard(instances)).to eq(1)
  end

  context 'when the default URI also selects DB 0 in the query string' do
    let(:default_uri) { "#{server}/0?db=0" }

    it 'still finds and deletes legacy messages in DB 11' do
      db[11].zadd(legacy, 1, 'old')
      expect(migration.migration_needed?).to be(true)
      db[0].zadd(instances, [[2, 'first'], [3, 'second']])
      expect(migrate).to include(would_delete_messages: 3, would_delete_message_keys: 2)
      expect(migrate(run: true)).to include(deleted_messages: 3, deleted_message_keys: 2)
      expect(db[11].exists?(legacy)).to be(false)
      expect(db[0].exists?(instances)).to be(false)
      expect(Familia.uri.to_s).to eq(default_uri)
    end
  end

  context 'when DB 11 is the default' do
    let(:default_uri) { "#{server}/11" }

    it 'counts DB 11 once and leaves DB 0 alone' do
      db[0].zadd(instances, 1, 'other')
      db[11].zadd(legacy, 2, 'old')
      expect(migrate).to include(would_delete_messages: 1, would_delete_message_keys: 1)
      expect(migrate(run: true)).to include(deleted_messages: 1, deleted_message_keys: 1)
      expect(db[11].exists?(legacy)).to be(false)
      expect(db[0].zcard(instances)).to eq(1)
      expect(migration.migration_needed?).to be(false)
    end
  end
end
