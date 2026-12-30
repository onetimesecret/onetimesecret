# apps/web/auth/spec/operations/set_customer_verification_sql_spec.rb
#
# frozen_string_literal: true

# Regression coverage for #3916 against a REAL schema, and the home of the
# op's whole SQL contract: external_id keying, the live-status constraint,
# the AccountNotFound/AccountClosed taxonomy and the unlinked-row email fallback.
# (The mock-based sibling spec covers only mode/flag control flow.) The
# load-bearing piece mocks cannot express is the PARTIAL unique index on
# accounts.email (`where status_id in (1, 2)`, migrations/001_initial.rb),
# which lets a Closed row share a live row's address. Before the fix, the op
# keyed its UPDATE on bare email:
#   - one row, Closed       -> silent resurrection (3 -> 2)
#   - Closed + live sibling -> Sequel::UniqueConstraintViolation mid-statement
#
# SQLite supports partial indexes, so the migrated schema reproduces both
# cases without needing the Postgres suite.
#
# Schema setup: migrated ONCE per run (before :context), and only through the
# STRUCTURAL migrations — deliberately stopping before the first data
# migration. 007_normalize_customer_emails reaches for the live Familia/Redis
# connection, which a spec process must never touch (shared-state hazard in
# CI), and no migration after 001 reshapes accounts. Same structural/data
# split as MigrationTestHelpers#create_partial_migration_state; the target is
# derived from the data migration's filename so a renumber doesn't rot it
# (the issuer_migration_version precedent). If a future structural migration
# lands AFTER the data migrations and alters accounts, revisit the target.
#
# Run: pnpm run test:rspec apps/web/auth/spec/operations/set_customer_verification_sql_spec.rb

require 'spec_helper'

require 'fileutils'
require 'securerandom'
require 'tmpdir'

require 'auth/account_statuses'
require 'auth/database'
require 'auth/operations/set_customer_verification'
require 'auth/operations/customers/set_verification'
require 'onetime/models/colonel_audit_event'

RSpec.describe Auth::Operations::SetCustomerVerification, 'with a real (migrated) schema' do
  before(:context) do
    Sequel.extension :migration

    migrations_dir = File.join(Onetime::HOME, 'apps', 'web', 'auth', 'migrations')
    data_migration = Dir.glob(File.join(migrations_dir, '[0-9]*_normalize_customer_emails.rb')).first
    raise 'normalize_customer_emails data migration not found — update this spec' unless data_migration

    structural_target = File.basename(data_migration)[/\A\d+/].to_i - 1

    @db_file = File.join(Dir.tmpdir, "test_auth_#{SecureRandom.hex(4)}.db")
    @db      = Sequel.connect("sqlite://#{@db_file}")
    Sequel::Migrator.run(@db, migrations_dir, target: structural_target, use_transactions: true)
  end

  after(:context) do
    @db.disconnect
    FileUtils.rm_f(@db_file)
  end

  let(:db)          { @db }
  let(:auth_config) { double('AuthConfig', mode: 'full') }

  before do
    allow(Onetime).to receive(:auth_config).and_return(auth_config)
    db[:accounts].delete
  end

  def build_customer(extid:, email:, verified: false)
    double(
      'Customer',
      extid: extid,
      email: email,
      account_verified?: verified,
      verified_by: nil,
      mailbox_verified?: verified,
      :verified= => nil,
      :verified_by= => nil,
      save: true,
      clear_unverified_expiration!: true,
    ).tap do |customer|
      # The op stores the two fields it changes (Customer#persist_fields!). The
      # examples follow that write as :save.
      allow(customer).to receive(:persist_fields!).with(:verified, :verified_by) { customer.save }
    end
  end

  def insert_account(email:, status_id:, external_id: nil)
    db[:accounts].insert(email: email, status_id: status_id, external_id: external_id)
  end

  def set_verification!(customer, verified:)
    described_class.new(
      customer: customer,
      verified: verified,
      verified_by: verified ? 'cli_provision' : nil,
      db: db,
    ).call
  end

  def verify!(customer)
    set_verification!(customer, verified: true)
  end

  describe 'happy path on an external_id-linked row' do
    it 'verify moves Unverified -> Verified and saves the Customer mirror' do
      id       = insert_account(email: 'up@example.com', status_id: Auth::AccountStatuses::UNVERIFIED, external_id: 'ur_up')
      customer = build_customer(extid: 'ur_up', email: 'up@example.com')

      expect(verify!(customer)).to eq(:success)
      expect(db[:accounts].where(id: id).get(:status_id)).to eq(Auth::AccountStatuses::VERIFIED)
      expect(customer).to have_received(:save)
    end

    it 'unverify moves Verified -> Unverified' do
      id       = insert_account(email: 'down@example.com', status_id: Auth::AccountStatuses::VERIFIED, external_id: 'ur_down')
      customer = build_customer(extid: 'ur_down', email: 'down@example.com', verified: true)

      expect(set_verification!(customer, verified: false)).to eq(:success)
      expect(db[:accounts].where(id: id).get(:status_id)).to eq(Auth::AccountStatuses::UNVERIFIED)
    end

    it 'falls back to Auth::Database.connection when db: is not injected' do
      allow(Auth::Database).to receive(:connection).and_return(db)
      id       = insert_account(email: 'conn@example.com', status_id: Auth::AccountStatuses::UNVERIFIED, external_id: 'ur_conn')
      customer = build_customer(extid: 'ur_conn', email: 'conn@example.com')

      result = described_class.new(
        customer: customer,
        verified: true,
        verified_by: 'cli_provision',
      ).call

      expect(result).to eq(:success)
      expect(db[:accounts].where(id: id).get(:status_id)).to eq(Auth::AccountStatuses::VERIFIED)
    end
  end

  # Release 0.27.0 stored a password at sign-up, chosen by someone who had not
  # proven the address. The verification key tells such an account apart.
  describe 'discard_sign_up_password:' do
    let(:email) { 'signup@example.com' }
    let(:customer) do
      build_customer(extid: 'ur_signup', email: email).tap do |customer|
        allow(customer).to receive_messages(
          objid: 'signup', has_passphrase?: false, remove_field: 1, :passphrase= => nil, :passphrase_encryption= => nil,
        )
      end
    end

    before { allow(Onetime::Customer).to receive(:find_by_email).with(email).and_return(nil) }

    def account_with_password(status_id: Auth::AccountStatuses::UNVERIFIED, key: true)
      insert_account(email: email, status_id: status_id, external_id: 'ur_signup').tap do |id|
        db[:account_password_hashes].insert(id: id, password_hash: 'from-sign-up')
        db[:account_verification_keys].insert(id: id, key: 'emailed') if key
      end
    end

    def operation(discard_sign_up_password: true)
      @operation ||= described_class.new(
        customer: customer, verified: true, verified_by: 'cli_provision', db: db,
        discard_sign_up_password: discard_sign_up_password,
      )
    end

    def operator_verify!(**) = operation(**).call

    def password?(id)
      !db[:account_password_hashes].where(id: id).empty?
    end

    after { [:account_password_hashes, :account_verification_keys].each { |table| db[table].delete } }

    it 'opens a pending sign-up without its password', :aggregate_failures do
      id = account_with_password

      expect(operator_verify!).to eq(:success)
      expect(db[:accounts].where(id: id).get(:status_id)).to eq(Auth::AccountStatuses::VERIFIED)
      expect(password?(id)).to be(false)
      expect(customer).to have_received(:remove_field).with(:passphrase)
      expect(operation.sign_up_password_removed?).to be(true)
    end

    it 'reports nothing removed for a sign-up that stored no password', :aggregate_failures do
      id = account_with_password
      db[:account_password_hashes].where(id: id).delete

      expect(operator_verify!).to eq(:success)
      expect(operation.sign_up_password_removed?).to be(false)
    end

    it 'keeps the password of an account without a verification key', :aggregate_failures do
      id = account_with_password(key: false)

      expect(operator_verify!).to eq(:success)
      expect(password?(id)).to be(true)
      expect(customer).not_to have_received(:remove_field)
      expect(operation.sign_up_password_removed?).to be(false)
    end

    it 'keeps the password of an account that is open already', :aggregate_failures do
      id = account_with_password(status_id: Auth::AccountStatuses::VERIFIED)

      expect(operator_verify!).to eq(:success)
      expect(password?(id)).to be(true)
    end

    it 'leaves the account unverified when the password cannot be removed', :aggregate_failures do
      id = account_with_password
      allow(customer).to receive(:remove_field).and_raise(Redis::CannotConnectError)

      expect { operator_verify! }.to raise_error(Redis::CannotConnectError)
      expect(db[:accounts].where(id: id).get(:status_id)).to eq(Auth::AccountStatuses::UNVERIFIED)
      expect(password?(id)).to be(true)
    end

    it 'is off unless the caller asks for it' do
      id = account_with_password

      expect(operator_verify!(discard_sign_up_password: false)).to eq(:success)
      expect(password?(id)).to be(true)
    end
  end

  # The stores can disagree: an SSO sign-in that creates an account while the
  # provider withholds verification opens the row and leaves the Customer
  # reading unverified. So did one that verified an account in release 0.27.0
  # and earlier (review finding G26-V1-1).
  describe 'unverify of a Customer that already reads unverified' do
    def unverify_row(status_id, extid: 'ur_mirror', email: 'mirror@example.com', external_id: extid)
      id       = insert_account(email: email, status_id: status_id, external_id: external_id)
      customer = build_customer(extid: extid, email: email)
      result   = set_verification!(customer, verified: false)
      [result, db[:accounts].where(id: id).get(:status_id), customer]
    end

    it 'closes a Verified row' do
      result, status, customer = unverify_row(Auth::AccountStatuses::VERIFIED)

      expect(result).to eq(:success)
      expect(status).to eq(Auth::AccountStatuses::UNVERIFIED)
      expect(customer).to have_received(:verified=).with(false)
      expect(customer).to have_received(:save)
    end

    # The account was in use, and the expiry removes an unverified account
    # that has a deadline (review finding G27-V1-1).
    it 'cancels a deadline left from the sign-up before it closes the row' do
      id       = insert_account(email: 'due@example.com', status_id: Auth::AccountStatuses::VERIFIED, external_id: 'ur_due')
      customer = build_customer(extid: 'ur_due', email: 'due@example.com')
      allow(customer).to receive(:clear_unverified_expiration!).and_raise(Redis::CannotConnectError)

      expect { set_verification!(customer, verified: false) }.to raise_error(Redis::CannotConnectError)
      expect(db[:accounts].where(id: id).get(:status_id)).to eq(Auth::AccountStatuses::VERIFIED)
      expect(customer).not_to have_received(:save)
    end

    it 'closes a Verified row found by its address' do
      result, status, = unverify_row(Auth::AccountStatuses::VERIFIED, external_id: nil)

      expect([result, status]).to eq([:success, Auth::AccountStatuses::UNVERIFIED])
    end

    it "leaves another customer's row alone" do
      result, status, = unverify_row(Auth::AccountStatuses::VERIFIED, external_id: 'ur_other')

      expect([result, status]).to eq([:no_change, Auth::AccountStatuses::VERIFIED])
    end

    it 'changes nothing when the row is Unverified or Closed' do
      [Auth::AccountStatuses::UNVERIFIED, Auth::AccountStatuses::CLOSED].each_with_index do |status_id, i|
        result, status, customer = unverify_row(status_id, extid: "ur_same_#{i}", email: "same-#{i}@example.com")

        expect([result, status]).to eq([:no_change, status_id])
        expect(customer).not_to have_received(:save)
        expect(customer).not_to have_received(:clear_unverified_expiration!)
      end
    end

    it 'changes nothing when there is no row' do
      customer = build_customer(extid: 'ur_rowless', email: 'rowless@example.com')

      expect(set_verification!(customer, verified: false)).to eq(:no_change)
      expect(customer).not_to have_received(:save)
    end

    it 'leaves the row to a caller that has already synced it' do
      id       = insert_account(email: 'synced@example.com', status_id: Auth::AccountStatuses::VERIFIED, external_id: 'ur_synced')
      customer = build_customer(extid: 'ur_synced', email: 'synced@example.com')

      result = described_class.new(
        customer: customer, verified: false, verified_by: nil, db: db, rodauth_already_synced: true,
      ).call

      expect(result).to eq(:no_change)
      expect(db[:accounts].where(id: id).get(:status_id)).to eq(Auth::AccountStatuses::VERIFIED)
    end

    # The other direction would open an account, so it stays as it was.
    it 'does not make a repeated verify open an Unverified row' do
      id       = insert_account(email: 'repeat@example.com', status_id: Auth::AccountStatuses::UNVERIFIED, external_id: 'ur_repeat')
      customer = build_customer(extid: 'ur_repeat', email: 'repeat@example.com', verified: true)
      allow(customer).to receive_messages(verified_by: 'cli_provision', mailbox_verified?: false)

      expect(verify!(customer)).to eq(:no_change)
      expect(db[:accounts].where(id: id).get(:status_id)).to eq(Auth::AccountStatuses::UNVERIFIED)
    end
  end

  # The self-service email change's stamp (ChangeEmail, stamp_only: true):
  # the UPDATE's own predicate is Verified, so a row an operator unverified
  # after the caller read it is never promoted.
  describe 'stamp_only: true' do
    def stamp!(customer)
      described_class.new(
        customer: customer, verified: true, verified_by: 'email', db: db,
        new_address: true, stamp_only: true, confirmed_email: customer.email
      ).call
    end

    # Verified by an IdP claim, so no federation claim follows the stamp
    # (it is not under test here).
    def verified_customer(extid:, email:)
      build_customer(extid: extid, email: email, verified: true).tap do |customer|
        allow(customer).to receive_messages(verified_by: 'sso', mailbox_verified?: false,
          dbclient: double('Redis', eval: 1, hmget: [JSON.generate(email), '"true"']),
          dbkey: 'customer:stamp:object', stored_flag_verified?: true)
        allow(customer).to receive(:serialize_value) { |value| JSON.generate(value) }
        allow(customer).to receive(:deserialize_value) { |value, **| JSON.parse(value) }
      end
    end

    it 'stamps a row that is still Verified' do
      id       = insert_account(email: 'still@example.com', status_id: Auth::AccountStatuses::VERIFIED, external_id: 'ur_still')
      customer = verified_customer(extid: 'ur_still', email: 'still@example.com')

      expect(stamp!(customer)).to eq(:success)
      expect(db[:accounts].where(id: id).get(:status_id)).to eq(Auth::AccountStatuses::VERIFIED)
      expect(customer).not_to have_received(:save)
      expect(customer).to have_received(:verified_by=).with('email')
    end

    it 'returns :stale for a Verified row whose address differs from the confirmed address' do
      id = insert_account(email: 'other@example.com', status_id: Auth::AccountStatuses::VERIFIED, external_id: 'ur_stale')
      customer = verified_customer(extid: 'ur_stale', email: 'confirmed@example.com')

      expect(stamp!(customer)).to eq(:stale)
      expect(db[:accounts].where(id: id).get(:email)).to eq('other@example.com')
      expect(customer.dbclient).not_to have_received(:eval)
      expect(customer).not_to have_received(:save)
    end

    it 'returns :not_verified and leaves an Unverified row and the Customer as they are' do
      id       = insert_account(email: 'gone@example.com', status_id: Auth::AccountStatuses::UNVERIFIED, external_id: 'ur_gone')
      customer = verified_customer(extid: 'ur_gone', email: 'gone@example.com')

      expect(stamp!(customer)).to eq(:not_verified)
      expect(db[:accounts].where(id: id).get(:status_id)).to eq(Auth::AccountStatuses::UNVERIFIED)
      expect(customer).not_to have_received(:save)
    end

    it 'still raises AccountClosed for a Closed row' do
      insert_account(email: 'shut@example.com', status_id: Auth::AccountStatuses::CLOSED, external_id: 'ur_shut')
      customer = verified_customer(extid: 'ur_shut', email: 'shut@example.com')

      expect { stamp!(customer) }.to raise_error(described_class::AccountClosed)
      expect(customer).not_to have_received(:save)
    end
  end

  describe 'one-row case: Closed account, no live sibling' do
    it 'refuses to resurrect: raises AccountClosed and leaves status_id=3' do
      id       = insert_account(email: 'gone@example.com', status_id: Auth::AccountStatuses::CLOSED, external_id: 'ur_gone')
      customer = build_customer(extid: 'ur_gone', email: 'gone@example.com')

      expect { verify!(customer) }.to raise_error(described_class::AccountClosed, /ur_gone/)
      expect(db[:accounts].where(id: id).get(:status_id)).to eq(Auth::AccountStatuses::CLOSED)
      expect(customer).not_to have_received(:save)
    end
  end

  describe "two-row case: Closed row shares a live row's address" do
    let!(:live_id) do
      insert_account(email: 'shared@example.com', status_id: Auth::AccountStatuses::UNVERIFIED, external_id: 'ur_live')
    end
    let!(:closed_id) do
      insert_account(email: 'shared@example.com', status_id: Auth::AccountStatuses::CLOSED, external_id: 'ur_gone')
    end

    it 'verifying the live customer touches only the live row' do
      customer = build_customer(extid: 'ur_live', email: 'shared@example.com')

      expect(verify!(customer)).to eq(:success)
      expect(db[:accounts].where(id: live_id).get(:status_id)).to eq(Auth::AccountStatuses::VERIFIED)
      expect(db[:accounts].where(id: closed_id).get(:status_id)).to eq(Auth::AccountStatuses::CLOSED)
    end

    it 'verifying the closed customer raises AccountClosed, not UniqueConstraintViolation' do
      customer = build_customer(extid: 'ur_gone', email: 'shared@example.com')

      expect { verify!(customer) }.to raise_error(described_class::AccountClosed)
      expect(db[:accounts].where(id: live_id).get(:status_id)).to eq(Auth::AccountStatuses::UNVERIFIED)
      expect(db[:accounts].where(id: closed_id).get(:status_id)).to eq(Auth::AccountStatuses::CLOSED)
    end
  end

  describe 'unlinked rows (NULL external_id)' do
    it 'verifies via the email fallback' do
      id       = insert_account(email: 'unlinked@example.com', status_id: Auth::AccountStatuses::UNVERIFIED)
      customer = build_customer(extid: 'ur_unlinked', email: 'unlinked@example.com')

      expect(verify!(customer)).to eq(:success)
      expect(db[:accounts].where(id: id).get(:status_id)).to eq(Auth::AccountStatuses::VERIFIED)
    end

    it 'updates only the live row, never a Closed sibling' do
      closed_id = insert_account(email: 'unlinked2@example.com', status_id: Auth::AccountStatuses::CLOSED)
      live_id   = insert_account(email: 'unlinked2@example.com', status_id: Auth::AccountStatuses::UNVERIFIED)
      customer  = build_customer(extid: 'ur_unlinked2', email: 'unlinked2@example.com')

      expect(verify!(customer)).to eq(:success)
      expect(db[:accounts].where(id: live_id).get(:status_id)).to eq(Auth::AccountStatuses::VERIFIED)
      expect(db[:accounts].where(id: closed_id).get(:status_id)).to eq(Auth::AccountStatuses::CLOSED)
    end

    it 'never claims a row linked to a different customer' do
      other_id = insert_account(email: 'taken@example.com', status_id: Auth::AccountStatuses::UNVERIFIED, external_id: 'ur_other')
      customer = build_customer(extid: 'ur_me', email: 'taken@example.com')

      expect { verify!(customer) }.to raise_error(described_class::AccountNotFound, /ur_me/)
      expect(db[:accounts].where(id: other_id).get(:status_id)).to eq(Auth::AccountStatuses::UNVERIFIED)
      expect(customer).not_to have_received(:save)
    end

    it 'raises AccountClosed when only a Closed unlinked row holds the address' do
      id       = insert_account(email: 'unlinked3@example.com', status_id: Auth::AccountStatuses::CLOSED)
      customer = build_customer(extid: 'ur_unlinked3', email: 'unlinked3@example.com')

      expect { verify!(customer) }.to raise_error(described_class::AccountClosed)
      expect(db[:accounts].where(id: id).get(:status_id)).to eq(Auth::AccountStatuses::CLOSED)
    end
  end

  it 'raises AccountNotFound when no row exists at all' do
    customer = build_customer(extid: 'ur_none', email: 'none@example.com')

    expect { verify!(customer) }.to raise_error(described_class::AccountNotFound, /ur_none/)
    expect(customer).not_to have_received(:save)
  end

  # A sign-up stores no password until its address is verified through the
  # emailed link, where the owner chooses one. A verification by an operator
  # skips that step, so the admin wrapper reports an account it leaves open
  # with nothing to sign in with.
  describe Auth::Operations::Customers::SetVerification, '#no_sign_in_method?' do
    before do
      allow(OT).to receive(:le)
      allow(Onetime::ColonelAuditEvent).to receive(:record)
      allow(auth_config).to receive_messages(email_auth_enabled?: false, restrict_to: nil)
    end

    # The outer group empties accounts before each example; these rows
    # reference it.
    after do
      [:account_password_hashes, :account_webauthn_keys, :account_identities].each { |table| db[table].delete }
    end

    def pending_account(extid, passphrase: false)
      id       = insert_account(email: "#{extid}@example.com", status_id: Auth::AccountStatuses::UNVERIFIED, external_id: extid)
      customer = build_customer(extid: extid, email: "#{extid}@example.com")
      allow(customer).to receive_messages(has_passphrase?: passphrase, role: 'customer', objid: "objid_#{extid}")
      [id, customer]
    end

    def operator_verify(customer, verified: true)
      described_class.new(
        customer: customer, verified: verified, actor: 'spec',
        verified_by: verified ? 'cli_provision' : nil, db: db
      ).tap(&:call)
    end

    it 'is true after verifying a sign-up that has no password, passkey or SSO identity' do
      id, customer = pending_account('ur_bare')

      op = operator_verify(customer)

      expect(db[:accounts].where(id: id).get(:status_id)).to eq(Auth::AccountStatuses::VERIFIED)
      expect(op.no_sign_in_method?).to be(true)
      expect(op.missing_sign_in_method).to eq(:any)
    end

    it 'is true for an unlinked row found by its address' do
      insert_account(email: 'unlinked-bare@example.com', status_id: Auth::AccountStatuses::UNVERIFIED)
      customer = build_customer(extid: 'ur_unlinked_bare', email: 'unlinked-bare@example.com')
      allow(customer).to receive_messages(has_passphrase?: false, role: 'customer', objid: 'objid_unlinked_bare')

      expect(operator_verify(customer).no_sign_in_method?).to be(true)
    end

    it 'is false when the account has a password hash' do
      id, customer = pending_account('ur_hash')
      db[:account_password_hashes].insert(id: id, password_hash: 'x')

      expect(operator_verify(customer).no_sign_in_method?).to be(false)
    end

    it 'is false when the customer record carries a password (CLI-created, or not yet migrated)' do
      _, customer = pending_account('ur_redis', passphrase: true)

      expect(operator_verify(customer).no_sign_in_method?).to be(false)
    end

    it 'is false when the account has a passkey' do
      id, customer = pending_account('ur_passkey')
      db[:account_webauthn_keys].insert(account_id: id, webauthn_id: 'kid', public_key: 'pk', sign_count: 0)

      expect(operator_verify(customer).no_sign_in_method?).to be(false)
    end

    it 'is false when the account has a linked SSO identity' do
      id, customer = pending_account('ur_sso')
      db[:account_identities].insert(account_id: id, provider: 'oidc', uid: 'uid-1')

      expect(operator_verify(customer).no_sign_in_method?).to be(false)
    end

    it 'is false while email sign-in links are enabled' do
      _, customer = pending_account('ur_link')
      allow(auth_config).to receive(:email_auth_enabled?).and_return(true)

      expect(operator_verify(customer).no_sign_in_method?).to be(false)
    end

    # restrict_to is an access control: on an install restricted to
    # passwords the other methods' routes answer 404, so an enabled email
    # link, a passkey or a linked identity is not a way in.
    describe 'on an install restricted to passwords (restrict_to)' do
      before { allow(auth_config).to receive(:restrict_to).and_return('password') }

      it 'is true while email sign-in links are enabled' do
        _, customer = pending_account('ur_gated_link')
        allow(auth_config).to receive(:email_auth_enabled?).and_return(true)

        expect(operator_verify(customer).no_sign_in_method?).to be(true)
      end

      it 'is true when the account has a passkey and no password, and names the password' do
        id, customer = pending_account('ur_gated_passkey')
        db[:account_webauthn_keys].insert(account_id: id, webauthn_id: 'kid', public_key: 'pk', sign_count: 0)

        op = operator_verify(customer)

        expect(op.no_sign_in_method?).to be(true)
        expect(op.missing_sign_in_method).to eq(:password)
      end

      it 'is true when the account has a linked SSO identity and no password' do
        id, customer = pending_account('ur_gated_sso')
        db[:account_identities].insert(account_id: id, provider: 'oidc', uid: 'uid-2')

        expect(operator_verify(customer).no_sign_in_method?).to be(true)
      end

      it 'is false when the account has a password hash' do
        id, customer = pending_account('ur_gated_hash')
        db[:account_password_hashes].insert(id: id, password_hash: 'x')

        expect(operator_verify(customer).no_sign_in_method?).to be(false)
      end
    end

    # Review finding G05-V1-2: a password, or an email link, is no way in
    # where only passkeys or only SSO sign-ins are accepted.
    describe 'on an install restricted to passkeys' do
      before { allow(auth_config).to receive_messages(restrict_to: 'webauthn', email_auth_enabled?: true) }

      it 'names the passkey when the account has a password and an SSO identity but no passkey' do
        id, customer = pending_account('ur_pk_only', passphrase: true)
        db[:account_password_hashes].insert(id: id, password_hash: 'x')
        db[:account_identities].insert(account_id: id, provider: 'oidc', uid: 'uid-3')

        expect(operator_verify(customer).missing_sign_in_method).to eq(:webauthn)
      end

      it 'is false when the account has a passkey' do
        id, customer = pending_account('ur_pk_only_ok')
        db[:account_webauthn_keys].insert(account_id: id, webauthn_id: 'kid', public_key: 'pk', sign_count: 0)

        expect(operator_verify(customer).no_sign_in_method?).to be(false)
      end
    end

    describe 'on an install restricted to SSO' do
      before do
        allow(auth_config).to receive_messages(
          restrict_to: 'sso', email_auth_enabled?: true,
          sso_providers: [{ 'route_name' => 'oidc' }, { 'route_name' => 'entra' }]
        )
        allow(auth_config).to receive(:trust_email_for_linking?).and_return(false)
      end

      it 'names the SSO identity when the account has a password but no identity' do
        id, customer = pending_account('ur_sso_only', passphrase: true)
        db[:account_password_hashes].insert(id: id, password_hash: 'x')

        expect(operator_verify(customer).missing_sign_in_method).to eq(:sso)
      end

      it 'is false when the account has a linked identity' do
        id, customer = pending_account('ur_sso_only_ok')
        db[:account_identities].insert(account_id: id, provider: 'oidc', uid: 'uid-4')

        expect(operator_verify(customer).no_sign_in_method?).to be(false)
      end

      # Its first sign-in links the identity by the address.
      it 'is false when a provider is trusted for email linking' do
        _, customer = pending_account('ur_sso_only_trusted')
        allow(auth_config).to receive(:trust_email_for_linking?).with('entra').and_return(true)

        expect(operator_verify(customer).no_sign_in_method?).to be(false)
      end
    end

    # Not everyone has an account with the trusted provider, and the password
    # reset the notice points to works for all of them.
    it 'is true without a restriction even when a provider is trusted for email linking' do
      _, customer = pending_account('ur_trusted')
      allow(auth_config).to receive_messages(
        sso_providers: [{ 'route_name' => 'oidc' }], trust_email_for_linking?: true
      )

      expect(operator_verify(customer).missing_sign_in_method).to eq(:any)
    end

    it 'is false while email sign-in links are the one method the install allows' do
      _, customer = pending_account('ur_link_only')
      allow(auth_config).to receive_messages(email_auth_enabled?: true, restrict_to: 'email_auth')

      expect(operator_verify(customer).no_sign_in_method?).to be(false)
    end

    it 'is false in simple auth mode' do
      _, customer = pending_account('ur_simple')
      allow(auth_config).to receive(:mode).and_return('simple')

      expect(operator_verify(customer).no_sign_in_method?).to be(false)
    end

    it 'is false after an unverify' do
      id       = insert_account(email: 'ur_down2@example.com', status_id: Auth::AccountStatuses::VERIFIED, external_id: 'ur_down2')
      customer = build_customer(extid: 'ur_down2', email: 'ur_down2@example.com', verified: true)
      allow(customer).to receive_messages(has_passphrase?: false, role: 'customer', objid: 'objid_down2')

      op = operator_verify(customer, verified: false)

      expect(db[:accounts].where(id: id).get(:status_id)).to eq(Auth::AccountStatuses::UNVERIFIED)
      expect(op.no_sign_in_method?).to be(false)
    end

    it 'is false, and the verification stands, when the check cannot read' do
      id, customer = pending_account('ur_err')
      allow(customer).to receive(:has_passphrase?).and_raise(StandardError, 'boom')

      op = operator_verify(customer)

      expect(db[:accounts].where(id: id).get(:status_id)).to eq(Auth::AccountStatuses::VERIFIED)
      expect(op.no_sign_in_method?).to be(false)
    end
  end
end
