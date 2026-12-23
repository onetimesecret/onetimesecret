# apps/web/auth/spec/integration/full/prune_unverified_accounts_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration (full mode)
# =============================================================================
#
# Review finding R3-02. Release 0.27.0 expired an unverified customer record
# with a key TTL and left the accounts row, its verification key and the email
# index entry behind. Auth::Operations::Customers::PruneUnverifiedAccounts
# removes those rows. It deletes accounts, so most of this file is about the
# rows it must leave alone. Real migrated schema and real customer records.
#
# integration/full_mfa/create_account_unverified_duplicate_spec.rb has the
# sign-up with the same address afterwards.
#
# RUN:
#   tests/lanes/run full-sqlite \
#     --only apps/web/auth/spec/integration/full/prune_unverified_accounts_spec.rb
# =============================================================================

require_relative '../../spec_helper'

RSpec.describe 'Pruning unverified accounts that have no customer record', type: :integration do
  before(:all) do
    boot_onetime_app
    # Lazily required by the CLI, not autoloaded; needs the app booted.
    require 'auth/operations/customers/prune_unverified_accounts'
  end

  let(:db) { Auth::Database.connection }
  let(:accounts) { db[:accounts] }
  let(:period) { 7 * 86_400 }
  let(:run) { SecureRandom.hex(6) }
  let(:customers) { [] }

  before { allow(Onetime::Customer).to receive(:unverified_account_ttl).and_return(period) }

  after do
    customers.each do |customer|
      Onetime::Customer.email_index.release_field(customer.email, customer.objid)
      customer.destroy! if customer.exists?
    end
  end

  def prune(dry_run: false)
    Auth::Operations::Customers::PruneUnverifiedAccounts.new(dry_run: dry_run).call
  end

  def status_for(result, account_id)
    result.results.find { |entry| entry[:account_id] == account_id }&.fetch(:status)
  end

  def seconds_ago(seconds)
    Sequel.date_sub(Sequel::CURRENT_TIMESTAMP, seconds: seconds)
  end

  def create_customer(label)
    Onetime::Customer.create!(email: "#{label}-#{run}@prune.example.com", role: 'customer', verified: false)
      .tap { |customer| customers << customer }
  end

  def insert_account(email, external_id:, age: period + 60, status_id: AuthTestConstants::STATUS_UNVERIFIED)
    accounts.insert(email: email, external_id: external_id, status_id: status_id, created_at: seconds_ago(age)).tap do |id|
      db[:account_verification_keys].insert(id: id, key: "key-#{id}", requested_at: seconds_ago(age))
    end
  end

  # What the key TTL of 0.27.0 left: the hash is gone, the index entries stay.
  def lose_record(customer)
    Onetime::Customer.dbclient.del(customer.dbkey)
  end

  def leftover(label = 'leftover', **)
    customer = create_customer(label)
    lose_record(customer)
    stub_const('Onetime::Customer::STALE_EMAIL_INDEX_GRACE', 0)
    [insert_account(customer.email, external_id: customer.extid, **), customer]
  end

  describe 'dry run (default)' do
    it 'lists the row and writes nothing', :aggregate_failures do
      id, customer = leftover

      result = Auth::Operations::Customers::PruneUnverifiedAccounts.new.call

      expect(result.dry_run).to be(true)
      expect(result.period).to eq(period)
      expect(result.results).to contain_exactly(
        include(
          account_id: id,
          extid: customer.extid,
          email: OT::Utils.obscure_email(customer.email),
          status: :due,
        ),
      )
      expect(result.results.first[:created_at]).to be_within(5).of(Time.now.utc - period - 60)
      expect(accounts.where(id: id).count).to eq(1)
      expect(db[:account_verification_keys].where(id: id).count).to eq(1)
      expect(Onetime::Customer.email_exists?(customer.email)).to be(true)
    end
  end

  describe 'live run' do
    it 'removes the row, everything that references it and the email index entry', :aggregate_failures do
      id, customer = leftover
      db[:account_authentication_audit_logs].insert(account_id: id, message: 'create_account', metadata: '{}')

      result = prune

      expect(status_for(result, id)).to eq(:removed)
      expect(accounts.where(id: id).count).to eq(0)
      Auth::Operations::RemoveAuthenticationData.existing_dependent_tables(db).each do |table|
        column = Auth::Operations::RemoveAuthenticationData.fk_column_for(table)
        expect(db[table].where(column => id).count).to eq(0), "#{table} still references the account"
      end
      expect(Onetime::Customer.email_exists?(customer.email)).to be(false)
      expect(prune.results).to be_empty
    end

    it 'removes a row that never named a customer' do
      id = insert_account("unlinked-#{run}@prune.example.com", external_id: nil)

      expect(status_for(prune, id)).to eq(:removed)
      expect(accounts.where(id: id).count).to eq(0)
    end

    it 'reaches a leftover row that comes after more kept rows than one page has' do
      stub_const('Auth::Operations::Customers::PruneUnverifiedAccounts::PAGE_SIZE', 1)
      kept = Array.new(2) do |index|
        customer = create_customer("kept-#{index}")
        insert_account(customer.email, external_id: customer.extid)
      end
      id, = leftover

      expect(prune.results.map { |entry| entry[:account_id] }).to eq([id])
      expect(accounts.where(id: kept).count).to eq(2)
    end
  end

  describe 'rows that stay' do
    def expect_untouched(id)
      expect(prune(dry_run: true).results).to be_empty
      expect(prune.results).to be_empty
      expect(accounts.where(id: id).count).to eq(1)
      expect(db[:account_verification_keys].where(id: id).count).to eq(1)
    end

    it 'keeps a verified row with no customer record' do
      id, = leftover(status_id: AuthTestConstants::STATUS_VERIFIED)
      expect_untouched(id)
    end

    it 'keeps a closed row with no customer record' do
      id, = leftover(status_id: AuthTestConstants::STATUS_CLOSED)
      expect_untouched(id)
    end

    it 'keeps an unverified row that is still inside the period' do
      id, = leftover(age: period - 60)
      expect_untouched(id)
    end

    it 'keeps every row when unverified accounts do not expire' do
      id, = leftover(age: 400 * 86_400)
      allow(Onetime::Customer).to receive(:unverified_account_ttl).and_return(0)
      expect_untouched(id)
    end

    it 'keeps an unverified row whose customer record exists' do
      customer = create_customer('linked')
      expect_untouched(insert_account(customer.email, external_id: customer.extid))
    end

    # A sign-up that stopped before it linked the two (half_written_customer
    # in config/hooks/account.rb): the record is found by address alone.
    it 'keeps an unlinked row whose address has a customer record' do
      customer = create_customer('by-address')
      expect_untouched(insert_account(customer.email, external_id: nil))
    end
  end

  describe 'when the datastore does not answer' do
    # A client with nothing behind it, on this fiber only
    # (Onetime.with_pinned_dbclient serves whatever is on this stack).
    def without_datastore
      Fiber[:ots_pinned_dbclient_stack] = [Redis.new(host: '127.0.0.1', port: 1, reconnect_attempts: 0)]
      yield
    ensure
      Fiber[:ots_pinned_dbclient_stack] = nil
    end

    it 'raises and keeps the row, in a dry run and in a live one', :aggregate_failures do
      id, = leftover

      [true, false].each do |dry_run|
        expect { without_datastore { prune(dry_run: dry_run) } }.to raise_error(Redis::BaseConnectionError)
      end

      expect(accounts.where(id: id).count).to eq(1)
      expect(db[:account_verification_keys].where(id: id).count).to eq(1)
    end

    it 'raises and keeps the row when it stops answering after the list was made', :aggregate_failures do
      id, = leftover
      allow(Auth::Operations::RemoveAuthenticationData).to receive(:delete_dependent_rows).and_wrap_original do |original, *args|
        original.call(*args).tap do
          Fiber[:ots_pinned_dbclient_stack] = [Redis.new(host: '127.0.0.1', port: 1, reconnect_attempts: 0)]
        end
      end

      expect { without_datastore_reset { prune } }.to raise_error(Redis::BaseConnectionError)

      expect(accounts.where(id: id).count).to eq(1)
      expect(db[:account_verification_keys].where(id: id).count).to eq(1)
    end

    def without_datastore_reset
      yield
    ensure
      Fiber[:ots_pinned_dbclient_stack] = nil
    end
  end

  # The list is made first and each row is removed in a transaction of its
  # own, so the owner can act in between.
  describe 'when the account changes after the list was made' do
    def before_each_removal(&block)
      allow(Auth::Operations::RemoveAuthenticationData).to receive(:delete_dependent_rows).and_wrap_original do |original, *args|
        block.call
        original.call(*args)
      end
    end

    it 'keeps a row that Resend gave a new customer record', :aggregate_failures do
      id, customer = leftover
      before_each_removal do
        Onetime::Customer.create!(email: customer.email, role: 'customer', verified: false)
          .tap { |record| customers << record }
      end

      entry = prune.results.find { |result| result[:account_id] == id }

      expect(entry).to include(status: :kept, reason: :customer_found)
      expect(accounts.where(id: id).count).to eq(1)
      expect(db[:account_verification_keys].where(id: id).count).to eq(1)
      expect(Onetime::Customer.find_by_email(customer.email)).not_to be_nil
    end

    it 'keeps a row that was verified', :aggregate_failures do
      id, = leftover
      operation = Auth::Operations::Customers::PruneUnverifiedAccounts.new(dry_run: false)
      allow(operation).to receive(:leftovers).and_wrap_original do |original|
        original.call.tap { accounts.where(id: id).update(status_id: AuthTestConstants::STATUS_VERIFIED) }
      end

      entry = operation.call.results.find { |result| result[:account_id] == id }

      expect(entry).to include(status: :kept, reason: :not_unverified)
      expect(accounts.where(id: id).get(:status_id)).to eq(AuthTestConstants::STATUS_VERIFIED)
      expect(db[:account_verification_keys].where(id: id).count).to eq(1)
    end

    # Without its row, an address the email index still holds could neither
    # sign up nor ask for a new link.
    it 'keeps a row whose address cannot be released', :aggregate_failures do
      id, customer = leftover
      stub_const('Onetime::Customer::STALE_EMAIL_INDEX_GRACE', 86_400)

      entry = prune.results.find { |result| result[:account_id] == id }

      expect(entry).to include(status: :blocked, reason: :address_not_released)
      expect(accounts.where(id: id).count).to eq(1)
      expect(Onetime::Customer.email_exists?(customer.email)).to be(true)
    end
  end
end
