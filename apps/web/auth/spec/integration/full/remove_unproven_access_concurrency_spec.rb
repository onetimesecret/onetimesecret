# apps/web/auth/spec/integration/full/remove_unproven_access_concurrency_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration (full mode, PostgreSQL only)
# =============================================================================
#
# RemoveUnprovenAccess against a request of the account that is under way on
# another connection, in both orders. The request asks refuse_overtaken! and
# then writes an identity, in one transaction, as each caller does. SQLite has
# one writer at a time, so the file is PostgreSQL-only.
#
# Run:
#   tests/lanes/run full-pg --only \
#     apps/web/auth/spec/integration/full/remove_unproven_access_concurrency_spec.rb
# =============================================================================

require_relative '../../spec_helper'
require 'auth/operations/remove_unproven_access'

RSpec.describe 'RemoveUnprovenAccess against a request that is under way', :postgres_database, type: :integration do
  let(:db) { test_db }
  let(:operation) { Auth::Operations::RemoveUnprovenAccess }
  let(:account) { create_verified_account(db: db) }
  let(:account_id) { account[:id] }
  let(:identities) { db[:account_identities].where(account_id: account_id) }
  let(:request_env) { {}.tap { |env| operation.note_request_start!(env) } }
  let!(:customer) do
    Onetime::Customer.new(email: account[:email]).tap do |record|
      record.verification_hold = 'idp_unverified'
      record.save
      db[:accounts].where(id: account_id).update(external_id: record.extid)
    end
  end

  before { allow(Onetime::Jobs::Publisher).to receive(:enqueue_email) }

  after do
    identities.delete
    cleanup_account(db: db, account_id: account_id)
    customer.destroy!
  end

  def in_other_connection(&)
    # rubocop:disable-next ThreadSafety/NewThread -- the second connection is the subject
    Thread.new(&)
  end

  def write_identity
    db.transaction do
      operation.refuse_overtaken!(db: db, account_id: account_id, env: request_env)
      db[:account_identities].insert(account_id: account_id, provider: 'oidc', issuer: '', uid: "late-#{account_id}")
      yield if block_given?
    end
    :written
  rescue Onetime::TemporarilyUnavailable
    :refused
  end

  def remove
    operation.call(db: db, account_id: account_id, link: 'reset_password')
  end

  it 'refuses the request when the removal has the account first' do
    request_env
    removed = Queue.new
    request = in_other_connection do
      removed.pop
      write_identity
    end

    db.transaction do
      expect(remove).to be(true)
      removed.push(true)
      sleep 0.5 # the request reaches the row and waits there
      expect(request).to be_alive
    end

    expect(request.value).to eq(:refused)
    expect(identities.count).to eq(0)
  end

  # It can still read what is being deleted, whatever the clock says.
  it 'refuses a request that begins while the removal has not committed yet' do
    removed = Queue.new
    request = in_other_connection do
      removed.pop
      write_identity
    end

    db.transaction do
      expect(remove).to be(true)
      sleep 1.1
      request_env
      removed.push(true)
      sleep 0.3
    end

    expect(request.value).to eq(:refused)
    expect(identities.count).to eq(0)
  end

  it 'lets a request write that begins after the removal, and one after a removal that rolled back' do
    db.transaction(rollback: :always) { remove }
    expect(write_identity).to eq(:written)

    expect(remove).to be(true)
    sleep 1.1
    operation.note_request_start!(request_env)
    expect(write_identity).to eq(:written)
  end

  it 'removes what the request wrote when the request has the account first' do
    written = Queue.new
    request = in_other_connection do
      write_identity do
        written.push(true)
        sleep 0.5
      end
    end
    written.pop

    expect(remove).to be(true)

    expect(request.value).to eq(:written)
    expect(identities.count).to eq(0)
  end

  it 'completes when two links are used at the same time' do
    results = Array.new(2) { in_other_connection { remove } }.map(&:value)

    expect(results).to include(true)
    expect(identities.count).to eq(0)
    expect(Onetime::Customer.load(customer.objid).unproven_access_removed_for?(account[:email])).to be(true)
  end
end
