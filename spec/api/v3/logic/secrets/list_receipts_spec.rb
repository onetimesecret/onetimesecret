# frozen_string_literal: true

require 'spec_helper'
require_relative '../../../../../apps/api/v3/application'

RSpec.describe V3::Logic::Secrets::ListReceipts, type: :integration do
  before { Onetime.boot! :test }

  let(:owner) { Onetime::Customer.create!(email: "recent-#{SecureRandom.hex(6)}@example.com") }
  let(:strategy) do
    Otto::Security::Authentication::StrategyResult.new(
      user: owner,
      session: { 'authenticated' => true, 'external_id' => owner.extid },
      auth_method: 'sessionauth',
      strategy_name: 'sessionauth',
      metadata: {},
    )
  end

  def create_pair
    Onetime::Receipt.spawn_pair(owner.objid, 60, SecureRandom.hex) do |receipt, _secret|
      owner.add_receipt(receipt)
    end
  end

  def list_at(time, version: V3)
    allow(Familia).to receive(:now).and_return(time.to_f)
    version::Logic::Secrets::ListReceipts.new(strategy, {}).process
  end

  context 'when the secret key is gone' do
    let(:receipt) do
      record, secret = create_pair
      secret.dbclient.del(secret.dbkey)
      record
    end

    it 'does not assume expiry before the deadline' do
      row = list_at(receipt.secret_expiration - 1)['records'].fetch(0)
      expect(row).to include(state: 'new', is_expired: false)
    end

    it 'reports expiry at the deadline and removes the share link' do
      row = list_at(receipt.secret_expiration)['records'].fetch(0)
      expect(row).to include(state: 'expired', is_expired: true, is_destroyed: true, secret_identifier: nil, secret_ttl: 60)
    end

    it 'uses the same expired row in the destroyed partition', :aggregate_failures do
      result = list_at(receipt.secret_expiration)
      expect(result['details']['pending_receipts']).to be_empty
      expect(result['details']['revealed_receipts']).to eq(result['records'])
    end

    it 'leaves the stored receipt and V2 response unchanged', :aggregate_failures do
      original = Onetime::Receipt.load(receipt.identifier)
      list_at(receipt.secret_expiration)
      stored   = Onetime::Receipt.load(receipt.identifier)
      expect(stored.state).to eq('new')
      expect(stored.updated).to eq(original.updated)
      expect(stored.secret_identifier).to eq(original.secret_identifier)
      expect(list_at(receipt.secret_expiration, version: V2)['records'].first).to include(state: 'new')
    end
  end

  it 'distinguishes a live key from an expired preview in the same batch', :aggregate_failures do
    active,           = create_pair
    previewed, secret = create_pair
    previewed.state!('previewed')
    secret.dbclient.del(secret.dbkey)

    result = list_at([active.secret_expiration, previewed.secret_expiration].max)
    rows   = result['records'].to_h { |row| [row[:identifier], row] }
    expect(rows.fetch(active.identifier)).to include(state: 'new', is_destroyed: false, is_expired: false)
    expect(rows.fetch(active.identifier)[:secret_identifier]).to eq(active.secret_identifier)
    expect(rows.fetch(previewed.identifier)).to include(state: 'expired', is_expired: true, is_previewed: true)
    expect(result['details']['pending_receipts']).to eq([rows.fetch(active.identifier)])
  end

  it 'keeps a non-owner row redacted while showing its expiry' do
    receipt, secret = Onetime::Receipt.spawn_pair(SecureRandom.hex, 60, SecureRandom.hex)
    secret.dbclient.del(secret.dbkey)
    allow(Familia).to receive(:now).and_return(receipt.secret_expiration.to_f)
    logic           = described_class.new(strategy, { 'scope' => 'org' })
    allow(logic).to receive(:query_organization_receipts).and_return([receipt.identifier])

    row = logic.process['records'].fetch(0)
    expect(row).to include(state: 'expired', identifier: receipt.shortid, key: receipt.shortid, secret_identifier: nil)
  end

  [:burned, :revealed].each do |event|
    it "keeps the #{event} outcome when it completes after the list read", :aggregate_failures do
      receipt, secret = create_pair
      allow(Onetime::Receipt).to receive(:load_multi).and_wrap_original do |load, ids|
        snapshot = load.call(ids)
        secret.public_send("#{event}!") if snapshot.first.live?
        snapshot
      end

      row = list_at(receipt.secret_expiration)['records'].fetch(0)
      expect(row).to include(state: event.to_s, is_destroyed: true, is_expired: false)
      expect(row[event]).to eq(receipt.secret_expiration)
    end
  end

  {
    'received' => %w[revealed revealed_receipts],
    'viewed' => %w[previewed pending_receipts],
  }.each do |legacy, (canonical, group)|
    context "with a #{legacy} receipt alongside a new one" do
      let(:older) { create_pair.first }
      let(:fresh) { create_pair.first }
      let(:time) { fresh.secret_expiration - 1 }

      before { older.state!(legacy) }

      it "returns #{canonical} in the list and its group", :aggregate_failures do
        result = list_at(time)
        rows   = result['records'].to_h { |row| [row[:identifier], row] }
        expect(result['count']).to eq(2)
        expect(rows.fetch(older.identifier)[:state]).to eq(canonical)
        expect(rows.fetch(fresh.identifier)[:state]).to eq('new')
        expect(result['details'].fetch(group)).to include(rows.fetch(older.identifier))
        expect(result['details']['pending_receipts']).to include(rows.fetch(fresh.identifier))
      end

      it 'leaves the stored state and V2 response unchanged', :aggregate_failures do
        list_at(time)
        expect(Onetime::Receipt.load(older.identifier).state).to eq(legacy)
        expect(list_at(time, version: V2)['records'].map { |row| row[:state] }).to contain_exactly(legacy, 'new')
      end
    end
  end

  %w[revealed received burned orphaned].each do |state|
    it "preserves a #{state} outcome after the deadline" do
      receipt, secret = create_pair
      receipt.state!(state)
      secret.dbclient.del(secret.dbkey)

      row      = list_at(receipt.secret_expiration + 1)['records'].fetch(0)
      expected = state == 'received' ? 'revealed' : state
      expect(row).to include(state: expected, is_expired: false, is_destroyed: true)
    end
  end
end
