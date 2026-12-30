# apps/web/auth/spec/integration/full/sync_accounts_changed_address_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration (full mode)
# =============================================================================
#
# An address that is changed while the install runs in simple auth mode is
# changed on the customer record alone. `bin/ots customers sync-auth-accounts`
# gives the accounts row that address
# (Auth::Operations::Customers::AlignAccountEmail). Real migrated schema, real
# customer records and the command as the CLI calls it.
#
# RUN:
#   tests/lanes/run full-sqlite \
#     --only apps/web/auth/spec/integration/full/sync_accounts_changed_address_spec.rb
# =============================================================================

require_relative '../../spec_helper'

RSpec.describe 'sync-auth-accounts and an address changed in simple mode', type: :integration do
  before(:all) do
    boot_onetime_app
    require 'onetime/cli'
  end

  let(:db) { Auth::Database.connection }
  let(:accounts) { db[:accounts] }
  let(:run) { SecureRandom.hex(6) }
  let(:old_address) { "old-#{run}@sync.example.com" }
  let(:new_address) { "new-#{run}@sync.example.com" }
  let(:customers) { [] }
  let(:account_ids) { [] }
  let(:key_tables) do
    [:account_password_reset_keys, :account_email_auth_keys, :account_login_change_keys,
     :account_verification_keys, :account_lockouts]
  end

  before { allow(Onetime::ColonelAuditEvent).to receive(:record) }

  after do
    account_ids.each do |id|
      key_tables.each { |table| db[table].where(id: id).delete }
      db[:account_identities].where(account_id: id).delete
      accounts.where(id: id).delete
    end
    customers.each { |customer| customer.destroy! if customer.exists? }
  end

  def create_customer(address, verified: true)
    Onetime::Customer.create!(
      email: address, role: 'customer', verified: verified, verified_by: verified ? 'email' : nil,
    ).tap { |customer| customers << customer }
  end

  def insert_account(address, customer, age: 3600, status_id: AuthTestConstants::STATUS_VERIFIED, **columns)
    accounts.insert(
      email: address,
      external_id: customer&.extid,
      status_id: status_id,
      updated_at: Sequel.date_sub(Sequel::CURRENT_TIMESTAMP, seconds: age),
      **columns,
    ).tap { |id| account_ids << id }
  end

  def add_mailed_keys(id)
    db[:account_password_reset_keys].insert(id: id, key: 'old-reset')
    db[:account_email_auth_keys].insert(id: id, key: 'old-sign-in')
    db[:account_login_change_keys].insert(id: id, key: 'old-change', login: "third-#{run}@sync.example.com")
    db[:account_verification_keys].insert(id: id, key: 'old-verify')
    db[:account_lockouts].insert(id: id, key: 'old-unlock')
  end

  # Only this example's customers: the suite shares its datastore.
  def sync(*only, run: true, verbose: false)
    original = $stdout
    capture  = StringIO.new
    allow(Onetime::Customer).to receive(:instances)
      .and_return(double('instances', all: only.map(&:objid)))
    $stdout  = capture
    Onetime::CLI::SyncAuthAccountsCommand.new.call(run: run, verbose: verbose)
    capture.string
  ensure
    $stdout = original
    allow(Onetime::Customer).to receive(:instances).and_call_original
  end

  # As a production SQLite connection on a host in that zone.
  def in_zone(zone)
    before_utc  = db.current_timestamp_utc
    before_zone = ENV.fetch('TZ', nil)
    db.current_timestamp_utc = false
    ENV['TZ']                = zone
    yield
  ensure
    ENV['TZ']                = before_zone
    db.current_timestamp_utc = before_utc
  end

  def address_of(id) = accounts.where(id: id).get(:email)

  it 'gives the row the address of its customer, so the old one finds no account', :aggregate_failures do
    customer = create_customer(new_address)
    id       = insert_account(old_address, customer, email_verified_at: Sequel::CURRENT_TIMESTAMP, email_verified_by: 'email')

    output = sync(customer)

    expect(accounts.where(id: id).first).to include(
      email: new_address, external_id: customer.extid, status_id: AuthTestConstants::STATUS_VERIFIED,
      email_verified_at: nil, email_verified_by: nil
    )
    expect(accounts.where(email: old_address).count).to eq(0)
    expect(output).to match(/Address updated:\s+1$/).and match(/Address kept:\s+0$/)
    expect(output).to match(/account #{id}, customer #{customer.extid}, .* → /)
    expect(output).not_to include(old_address)
    expect(output).not_to include(new_address)
  end

  it 'records one audit event for the row, with both addresses obscured' do
    customer = create_customer(new_address)
    id       = insert_account(old_address, customer)

    sync(customer)

    expect(Onetime::ColonelAuditEvent).to have_received(:record).once.with(
      actor: 'cli', verb: 'customer.align_auth_email', target: customer.extid, result: :success,
      detail: {
        account_id: id, from: OT::Utils.obscure_email(old_address), to: OT::Utils.obscure_email(new_address),
      },
    )
  end

  it 'ends the links that were mailed to the old address, and keeps what their rows say', :aggregate_failures do
    customer = create_customer(new_address)
    id       = insert_account(old_address, customer)
    add_mailed_keys(id)

    sync(customer)

    [:account_password_reset_keys, :account_email_auth_keys, :account_login_change_keys].each do |table|
      expect(db[table].where(id: id).count).to eq(0), table.to_s
    end
    { account_verification_keys: 'old-verify', account_lockouts: 'old-unlock' }.each do |table, old_key|
      key = db[table].where(id: id).get(:key)
      expect(key.to_s.length).to be >= 40, table.to_s
      expect(key).not_to eq(old_key)
    end
  end

  it 'writes nothing in the preview', :aggregate_failures do
    customer = create_customer(new_address)
    id       = insert_account(old_address, customer)
    add_mailed_keys(id)
    before   = [accounts.where(id: id).first, *key_tables.map { |table| db[table].where(id: id).first }]

    expect(sync(customer, run: false)).to match(/Address updated:\s+1$/).and include('would get the current address')

    expect([accounts.where(id: id).first, *key_tables.map { |table| db[table].where(id: id).first }]).to eq(before)
    expect(Onetime::ColonelAuditEvent).not_to have_received(:record)
  end

  it 'makes the row unverified when nobody has proven the new address' do
    customer = create_customer(new_address, verified: false)
    id       = insert_account(old_address, customer)

    output = sync(customer)

    expect(accounts.where(id: id).select_map([:email, :status_id])).to eq([[new_address, AuthTestConstants::STATUS_UNVERIFIED]])
    expect(output).to include('(unverified: see below)', 'bin/ots customers verify <address>')
  end

  it 'does not open an unverified row' do
    customer = create_customer(new_address)
    id       = insert_account(old_address, customer, status_id: AuthTestConstants::STATUS_UNVERIFIED)

    sync(customer)

    expect(accounts.where(id: id).select_map([:email, :status_id])).to eq([[new_address, AuthTestConstants::STATUS_UNVERIFIED]])
  end

  it 'changes nothing on the second run' do
    customer = create_customer(new_address)
    insert_account(old_address, customer)
    sync(customer)

    expect(sync(customer)).to match(/Address updated:\s+0$/).and match(/Address kept:\s+0$/)
  end

  describe 'a row that it leaves alone' do
    it 'has the same mailbox in another case' do
      customer = create_customer(new_address)
      id       = insert_account(new_address.sub('new', 'New'), customer)
      add_mailed_keys(id)

      expect(sync(customer)).to match(/Address updated:\s+0$/).and match(/Address kept:\s+0$/)
      expect(address_of(id)).to eq(new_address.sub('new', 'New'))
      expect(db[:account_password_reset_keys].where(id: id).get(:key)).to eq('old-reset')
    end

    # An email change in full mode writes the row first. A customer that was
    # read before it has the older address.
    it 'was written a moment ago', :aggregate_failures do
      customer = create_customer(new_address)
      id       = insert_account(old_address, customer, age: 5)

      [false, true].each do |live|
        output = sync(customer, run: live)
        expect(output).to match(/Address kept:\s+1$/).and include('changed a moment ago')
        expect(address_of(id)).to eq(old_address)
      end
    end

    # The suite pins SQLite's CURRENT_TIMESTAMP to UTC, production does not. The
    # trigger that sets updated_at writes UTC on SQLite whatever the host's zone.
    %w[Europe/Amsterdam America/Vancouver].each do |zone|
      it "was changed a moment ago, on a host in #{zone}, and no other row", :aggregate_failures do
        skip 'SQLite only' unless db.database_type == :sqlite

        customer = create_customer(new_address)
        id       = insert_account(old_address, customer)
        accounts.where(id: id).update(status_id: AuthTestConstants::STATUS_VERIFIED) # fires the trigger
        settled  = create_customer("settled-#{run}@sync.example.com")
        ten_ago  = Sequel.lit("datetime('now', '-10 minutes')")
        other_id = accounts.insert(email: "before-#{run}@sync.example.com", external_id: settled.extid, status_id: 2, updated_at: ten_ago)
        account_ids << other_id

        in_zone(zone) { sync(customer, settled) }

        expect(address_of(id)).to eq(old_address)
        expect(address_of(other_id)).to eq(settled.email)
      end
    end

    it 'cannot have the address, because another open row has it', :aggregate_failures do
      customer = create_customer(new_address)
      holder   = insert_account(new_address, nil)
      id       = insert_account(old_address, customer)

      [false, true].each do |live|
        output = sync(customer, run: live)
        expect(output).to match(/Address kept:\s+1$/).and include("account #{holder} has that address")
        expect(address_of(id)).to eq(old_address)
      end
    end

    it 'is refused by the database, and the rest of the batch is committed', :aggregate_failures do
      customer = create_customer(new_address)
      second   = create_customer("second-#{run}@sync.example.com")
      id       = insert_account(old_address, customer)
      insert_account(new_address, nil)
      # The other row got the address after it was looked for.
      allow_any_instance_of(Auth::Operations::Customers::AlignAccountEmail).to receive(:holder_id).and_return(nil)

      expect(sync(customer, second)).to include('the database refused that address')
      expect(address_of(id)).to eq(old_address)
      created = accounts.where(external_id: second.extid).get(:id)
      account_ids << created
      expect(created).not_to be_nil
    end

    it 'is closed' do
      customer = create_customer(new_address)
      id       = insert_account(old_address, customer, status_id: AuthTestConstants::STATUS_CLOSED)

      expect(sync(customer)).to match(/Address updated:\s+0$/).and match(/Address kept:\s+0$/)
      expect(address_of(id)).to eq(old_address)
    end

    it 'names a customer whose closure did not finish' do
      customer = create_customer(new_address)
      id       = insert_account(old_address, customer)
      allow_any_instance_of(Onetime::Customer).to receive(:closing?).and_return(true)

      expect(sync(customer)).to match(/Address updated:\s+0$/)
      expect(address_of(id)).to eq(old_address)
    end
  end

  it 'may use an address that only a closed row has' do
    customer = create_customer(new_address)
    insert_account(new_address, nil, status_id: AuthTestConstants::STATUS_CLOSED)
    id       = insert_account(old_address, customer)

    sync(customer)

    expect(address_of(id)).to eq(new_address)
  end
end
