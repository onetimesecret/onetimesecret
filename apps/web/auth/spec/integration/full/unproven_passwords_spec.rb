# apps/web/auth/spec/integration/full/unproven_passwords_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration (full mode)
# =============================================================================
#
# Auth::Operations::Customers::UnprovenPasswords lists the open accounts whose
# password may have been chosen by someone who never proved the address, as
# release 0.27.0 and earlier could leave them. Two mistakes matter: to leave an
# account out without proof, and to change anything. Real migrated schema.
#
# RUN:
#   tests/lanes/run full-sqlite \
#     --only apps/web/auth/spec/integration/full/unproven_passwords_spec.rb
# =============================================================================

require_relative '../../spec_helper'

RSpec.describe 'Listing passwords that may not be from the owner', type: :integration do
  before(:all) do
    boot_onetime_app
    # Lazily required by the CLI, not autoloaded; needs the app booted.
    require 'auth/operations/customers/unproven_passwords'
  end

  let(:db) { Auth::Database.connection }
  let(:run) { SecureRandom.hex(6) }
  let(:operation) { Auth::Operations::Customers::UnprovenPasswords }
  let(:customers) { [] }

  after { customers.each { |customer| Onetime::Customer.load(customer.objid)&.destroy! } }

  # An account as a password sign-up on 0.27.0 left it, opened since.
  def insert_account(label, status_id: AuthTestConstants::STATUS_VERIFIED, password: true, log: ['Account created'], extid: nil)
    db[:accounts].insert(
      email: address(label), external_id: extid || "ur#{label}#{run}", status_id: status_id,
    ).tap do |id|
      db[:account_password_hashes].insert(id: id, password_hash: "hash-#{label}") if password
      log.each { |message| add_log(id, message) }
    end
  end

  def address(label) = "#{label}-#{run}@unproven.example.com"

  def add_log(id, message, at: Time.now.utc)
    db[:account_authentication_audit_logs].insert(account_id: id, message: message, at: at)
  end

  def connect_sso(id, provider: 'oidc')
    db[:account_identities].insert(account_id: id, provider: provider, uid: "uid-#{provider}-#{id}-#{run}")
  end

  def create_customer(label, **)
    Onetime::Customer.create!(email: address(label), **).tap { |customer| customers << customer }
  end

  # As a sign-up in simple auth mode stores it.
  def give_password(customer)
    customer.update_passphrase('From-Simple-Mode1!', algorithm: :argon2)
    customer.save
  end

  def listed(id, result = operation.new.call)
    result.accounts.find { |entry| entry[:account_id] == id }
  end

  describe 'accounts opened without the emailed link' do
    it 'lists one with an SSO identity', :aggregate_failures do
      id = insert_account('sso')
      connect_sso(id)
      connect_sso(id, provider: 'github')

      expect(listed(id)).to include(
        extid: "ursso#{run}",
        email: OT::Utils.obscure_email(address('sso')),
        reasons: [:sso],
        providers: %w[oidc github],
        password_in: :auth_database,
        password_changed_at: nil,
        sign_up_logged: true,
      )
      expect(listed(id)[:password_stored_at]).to be_within(300).of(Time.now)
      expect(listed(id)[:created_at]).to be_within(300).of(Time.now)
    end

    it 'lists one that signed up with an invitation', :aggregate_failures do
      by_tag    = create_customer('invited', verified: true, verified_by: 'invite_token')
      # A later proof of the mailbox replaces verified_by, not the password.
      by_origin = create_customer('proven', verified: true, verified_by: 'email', provisioning_origin: 'invite')
      tag_id    = insert_account('invited', extid: by_tag.extid)
      origin_id = insert_account('proven', extid: by_origin.extid)

      expect(listed(tag_id)).to include(reasons: [:invite], verified_by: 'invite_token', providers: [])
      expect(listed(origin_id)).to include(reasons: [:invite], verified_by: 'email')
    end

    it 'lists one an operator verified, which leaves the verification key' do
      id = insert_account('operator')
      db[:account_verification_keys].insert(id: id, key: 'key-operator')

      expect(listed(id)).to include(reasons: [:operator])
    end

    # An install without verification, or an SSO identity that was removed.
    it 'lists one whose log has the sign-up and not the link' do
      expect(listed(insert_account('other'))).to include(reasons: [:other], providers: [])
    end

    # From simple auth mode, so the audit log has nothing about it.
    it 'lists one from a sign-up that asked for no verification' do
      customer = create_customer('auto', verified: true, verified_by: 'autoverify')
      id       = insert_account('auto', log: [], extid: customer.extid)

      expect(listed(id)).to include(reasons: [:autoverify], verified_by: 'autoverify', sign_up_logged: false)
    end

    it 'lists one the customer record says SSO verified, also when no identity is left', :aggregate_failures do
      gone, left = %w[ssogone ssoleft].map do |label|
        customer = create_customer(label, verified: true, verified_by: 'sso')
        insert_account(label, log: [], extid: customer.extid)
      end
      connect_sso(left)

      result = operation.new.call

      expect(listed(gone, result)).to include(reasons: [:former_sso], providers: [])
      expect(listed(left, result)).to include(reasons: [:sso], providers: ['oidc'])
    end

    it 'gives every reason that applies' do
      customer = create_customer('several', verified: true, verified_by: 'invite_token')
      id       = insert_account('several', extid: customer.extid)
      connect_sso(id)

      expect(listed(id)[:reasons]).to eq([:sso, :invite])
    end
  end

  describe 'what counts as proof' do
    it 'leaves out and counts a password replaced through the emailed reset', :aggregate_failures do
      before = operation.new.call.left_out
      id     = insert_account('reset', log: ['Account created', 'Password reset completed'])
      connect_sso(id)

      result = operation.new.call

      expect(listed(id, result)).to be_nil
      expect(result.left_out[:password_reset]).to eq(before[:password_reset] + 1)
      expect(result.left_out[:emailed_link]).to eq(before[:emailed_link])
    end

    it 'leaves out and counts an account the emailed link opened', :aggregate_failures do
      before = operation.new.call.left_out
      id     = insert_account('link', log: ['Account created', 'Account verified'])
      connect_sso(id)

      result = operation.new.call

      expect(listed(id, result)).to be_nil
      expect(result.left_out[:emailed_link]).to eq(before[:emailed_link] + 1)
    end

    it 'counts a reset when only the log says that the emailed link did not open the account', :aggregate_failures do
      before = operation.new.call.left_out
      id     = insert_account('otherreset', log: ['Account created', 'Password reset completed'])

      result = operation.new.call

      expect(listed(id, result)).to be_nil
      expect(result.left_out).to eq(before.merge(password_reset: before[:password_reset] + 1))
    end

    it 'does not count a sign-up that the emailed link opened and that matches nothing', :aggregate_failures do
      before = operation.new.call
      insert_account('verified', log: ['Account created', 'Account verified'])
      insert_account('verifiedreset', log: ['Account created', 'Account verified', 'Password reset completed'])

      expect(operation.new.call).to eq(before)
    end

    # The change asks for the current password, which whoever signed up knows.
    it 'keeps an account whose password was changed, and says when' do
      id = insert_account('changed')
      connect_sso(id)
      # The later one first. PostgreSQL returns them so without an order;
      # SQLite reads them through the index on (account_id, at).
      add_log(id, 'Password changed', at: Time.utc(2026, 11, 5, 8, 0))
      add_log(id, 'Password changed', at: Time.utc(2026, 11, 3, 8, 0))

      expect(listed(id)).to include(password_changed_at: Time.utc(2026, 11, 5, 8, 0))
    end

    it 'keeps an account whose log is gone, and says that it does not reach back' do
      id = insert_account('trimmed', log: [])
      connect_sso(id)

      expect(listed(id)).to include(sign_up_logged: false)
    end

    it 'does not use the log of another account', :aggregate_failures do
      first  = insert_account('first')
      second = insert_account('second', log: ['Account created', 'Password reset completed'])
      [first, second].each { |id| connect_sso(id) }

      result = operation.new.call

      expect(listed(first, result)).not_to be_nil
      expect(listed(second, result)).to be_nil
    end
  end

  describe 'a password on the customer record' do
    # The sign-in accepts it when the accounts row has no hash.
    it 'lists the account, by the record that has its address' do
      customer = create_customer('simple').tap { |record| give_password(record) }
      id       = insert_account('simple', password: false, extid: customer.extid)
      connect_sso(id)

      expect(listed(id)).to include(password_in: :customer_record, password_stored_at: nil)
    end
  end

  # An accounts row names its customer, and the address can belong to another.
  describe 'an account whose two customer records differ' do
    it 'takes the reasons from the record it is linked to and the password from the one with its address' do
      linked = create_customer('linkedelsewhere', verified: true, verified_by: 'invite_token')
      create_customer('split', verified: true, verified_by: 'email').tap { |record| give_password(record) }
      id     = insert_account('split', password: false, extid: linked.extid)

      expect(listed(id)).to include(
        reasons: [:invite], verified_by: 'invite_token', password_in: :customer_record,
      )
    end

    it 'does not report a password that only the linked record has' do
      linked = create_customer('unreachable', verified: true, verified_by: 'invite_token')
      give_password(linked)
      create_customer('nopassword', verified: true, verified_by: 'email')

      expect(listed(insert_account('nopassword', password: false, extid: linked.extid))).to be_nil
    end

    it 'uses the record with its address when the one it names is gone', :aggregate_failures do
      before = operation.new.call.without_customer
      create_customer('relinked', verified: true, verified_by: 'invite_token')
      id     = insert_account('relinked', extid: "urgone#{run}")

      result = operation.new.call

      expect(listed(id, result)).to include(reasons: [:invite], verified_by: 'invite_token')
      expect(result.without_customer).to eq(before)
    end
  end

  # As customers sync-auth-accounts makes them from simple auth mode: a password
  # on the customer record, no verification key and no row in the audit log.
  describe 'an account that nothing settles' do
    it 'counts it, whatever else the customer record says of its verification', :aggregate_failures do
      before = operation.new.call
      tags   = [nil, 'legacy', 'stripe_payment', 'cli_provision', 'colonel_admin', 'email']
      ids    = tags.map do |tag|
        label    = "tag#{tag.to_s.delete('_')}"
        customer = create_customer(label, verified: true, verified_by: tag).tap { |record| give_password(record) }
        insert_account(label, password: false, log: [], extid: customer.extid)
      end

      result = operation.new.call

      expect(ids.map { |id| listed(id, result) }).to all(be_nil)
      expect(result.without_evidence).to eq(before.without_evidence + tags.size)
      expect(result.without_customer).to eq(before.without_customer)
      expect(result.left_out).to eq(before.left_out)
    end

    it 'does not count one that has a reason, proof or no password' do
      before = operation.new.call.without_evidence
      labels = { 'evreason' => ['Account created'], 'evlink' => ['Account verified'], 'evreset' => ['Password reset completed'] }
      labels.each { |label, log| insert_account(label, log: log, extid: create_customer(label).extid) }
      insert_account('evnone', password: false, log: [], extid: create_customer('evnone').extid)

      expect(operation.new.call.without_evidence).to eq(before)
    end

    it 'writes the count to the log' do
      insert_account('logged', log: [], extid: create_customer('logged').extid)
      allow(Auth::Logging).to receive(:log_operation)

      result = operation.new.call

      expect(result.without_evidence).to be_positive
      expect(Auth::Logging).to have_received(:log_operation).with(
        :unproven_passwords,
        found: result.accounts.size,
        **result.left_out,
        without_customer: result.without_customer,
        without_evidence: result.without_evidence,
      )
    end
  end

  it 'leaves out accounts that match nothing, have no password or are not open', :aggregate_failures do
    plain    = insert_account('plain', log: ['Account created', 'Account verified'])
    without  = insert_account('without', password: false)
    pending  = insert_account('pending', status_id: AuthTestConstants::STATUS_UNVERIFIED)
    closed   = insert_account('closed', status_id: AuthTestConstants::STATUS_CLOSED)
    [without, pending, closed].each { |id| connect_sso(id) }

    result = operation.new.call

    expect([plain, without, pending, closed].map { |id| listed(id, result) }).to all(be_nil)
  end

  # A run against the wrong Redis database must not look like a clean one.
  it 'counts an account that cannot be checked for want of a customer record', :aggregate_failures do
    before = operation.new.call
    lost   = insert_account('lost', log: [])
    linked = insert_account('linked', log: [], extid: create_customer('linked').extid)
    # Listed or proven all the same.
    sso    = insert_account('lostsso', log: []).tap { |id| connect_sso(id) }
    proven = insert_account('lostproven', log: ['Account created', 'Account verified'])

    result = operation.new.call

    expect(result.without_customer).to eq(before.without_customer + 1)
    expect(result.without_evidence).to eq(before.without_evidence + 1)
    expect([lost, linked, proven].map { |id| listed(id, result) }).to all(be_nil)
    expect(listed(sso, result)).to include(reasons: [:sso])
  end

  # Records are read in batches, by position. A missing record must not shift
  # the ones after it to the wrong account.
  it 'gives each account its own customer record', :aggregate_failures do
    stub_const("#{operation}::BATCH", 2)
    missing = insert_account('missing')
    invited = create_customer('second', verified: true, verified_by: 'invite_token')
    plain   = create_customer('third', verified: true, verified_by: 'email')
    ids     = [missing, insert_account('second', extid: invited.extid), insert_account('third', extid: plain.extid)]
    ids.each { |id| connect_sso(id) }

    result = operation.new.call

    expect(ids.map { |id| listed(id, result)[:verified_by] }).to eq([nil, 'invite_token', 'email'])
    expect(ids.map { |id| listed(id, result)[:reasons] }).to eq([[:sso], [:sso, :invite], [:sso]])
  end

  it 'changes nothing', :aggregate_failures do
    customer = create_customer('readonly', verified: true, verified_by: 'invite_token')
    give_password(customer)
    id       = insert_account('readonly', extid: customer.extid)
    connect_sso(id)
    tables   = [:accounts, :account_password_hashes, :account_identities, :account_verification_keys, :account_authentication_audit_logs]
    snapshot = -> do
      [tables.to_h { |table| [table, db[table].order(:id).all] }, customer.dbclient.hgetall(customer.dbkey)]
    end
    before   = snapshot.call
    log      = StringIO.new
    logger   = Logger.new(log)
    db.loggers << logger

    expect(listed(id)).not_to be_nil

    db.loggers.delete(logger)
    expect(log.string).to include('SELECT')
    expect(log.string).not_to match(/\b(INSERT|UPDATE|DELETE|TRUNCATE|ALTER|DROP|CREATE)\b/)
    expect(snapshot.call).to eq(before)
  ensure
    db.loggers.delete(logger)
  end
end
