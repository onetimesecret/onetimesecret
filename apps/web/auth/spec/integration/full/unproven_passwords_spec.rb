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

    # The change asks for the current password, which whoever signed up knows.
    it 'keeps an account whose password was changed, and says when' do
      id = insert_account('changed')
      connect_sso(id)
      add_log(id, 'Password changed', at: Time.utc(2026, 11, 3, 8, 0))
      add_log(id, 'Password changed', at: Time.utc(2026, 11, 5, 8, 0))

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
      customer = create_customer('simple')
      customer.update_passphrase('From-Simple-Mode1!', algorithm: :argon2)
      customer.save
      id       = insert_account('simple', password: false, extid: customer.extid)
      connect_sso(id)

      expect(listed(id)).to include(password_in: :customer_record, password_stored_at: nil)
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
    before = operation.new.call.without_customer
    lost   = insert_account('lost', log: [])
    linked = insert_account('linked', log: [], extid: create_customer('linked').extid)
    # Listed or proven all the same.
    sso    = insert_account('lostsso', log: []).tap { |id| connect_sso(id) }
    proven = insert_account('lostproven', log: ['Account created', 'Account verified'])

    result = operation.new.call

    expect(result.without_customer).to eq(before + 1)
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
    customer.update_passphrase('From-Simple-Mode1!', algorithm: :argon2)
    customer.save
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
