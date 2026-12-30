# apps/web/auth/spec/integration/full/clear_pending_passwords_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration (full mode)
# =============================================================================
#
# Release 0.27.0 stored the password at sign-up, before the address was
# proven. Auth::Operations::Customers::ClearPendingPasswords removes the
# passwords of the sign-ups that are still pending, when an operator asks for
# it. It must leave every other account's password alone, including that of a
# person who verifies while it runs. Real migrated schema.
#
# integration/full/password_migration_spec.rb has the sign-in of an account
# made by the CLI.
#
# RUN:
#   tests/lanes/run full-sqlite \
#     --only apps/web/auth/spec/integration/full/clear_pending_passwords_spec.rb
# =============================================================================

require_relative '../../spec_helper'

RSpec.describe 'Clearing the passwords of pending sign-ups', type: :integration do
  before(:all) do
    boot_onetime_app
    # Lazily required by the CLI, not autoloaded; needs the app booted.
    require 'auth/operations/customers/clear_pending_passwords'
    require 'auth/operations/customers/set_verification'
    require 'auth/operations/customers/change_email'
  end

  let(:db) { Auth::Database.connection }
  let(:run) { SecureRandom.hex(6) }
  let(:operation) { Auth::Operations::Customers::ClearPendingPasswords }

  def insert_account(label, status_id: AuthTestConstants::STATUS_UNVERIFIED, password: true, key: true)
    db[:accounts].insert(
      email: "#{label}-#{run}@clear.example.com", external_id: "ur#{label}#{run}", status_id: status_id,
    ).tap do |id|
      db[:account_password_hashes].insert(id: id, password_hash: "hash-#{label}") if password
      db[:account_verification_keys].insert(id: id, key: "key-#{label}") if key
    end
  end

  def password_hash(id)
    db[:account_password_hashes].where(id: id).get(:password_hash)
  end

  def entry_for(result, id)
    result.results.find { |entry| entry[:account_id] == id }
  end

  it 'lists the accounts and writes nothing by default', :aggregate_failures do
    id = insert_account('pending')

    result = operation.new.call

    expect(result.dry_run).to be(true)
    expect(entry_for(result, id)).to include(
      extid: "urpending#{run}", email: OT::Utils.obscure_email("pending-#{run}@clear.example.com"), status: :due,
    )
    expect(password_hash(id)).to eq('hash-pending')
  end

  it 'removes the passwords of pending sign-ups only', :aggregate_failures do
    pending_id  = insert_account('pending')
    verified_id = insert_account('verified', status_id: AuthTestConstants::STATUS_VERIFIED)
    closed_id   = insert_account('closed', status_id: AuthTestConstants::STATUS_CLOSED)
    without_id  = insert_account('without', password: false)
    # Made by an operator, or un-verified after its owner had verified it.
    keyless_id  = insert_account('keyless', key: false)

    result = operation.new(dry_run: false).call

    expect(entry_for(result, pending_id)).to include(status: :cleared)
    expect(password_hash(pending_id)).to be_nil
    expect(password_hash(verified_id)).to eq('hash-verified')
    expect(password_hash(closed_id)).to eq('hash-closed')
    expect(password_hash(keyless_id)).to eq('hash-keyless')
    expect([verified_id, closed_id, without_id, keyless_id].map { |id| entry_for(result, id) }).to all(be_nil)
    # The account itself stays, and can still be verified.
    expect(db[:accounts].where(id: pending_id).get(:status_id)).to eq(AuthTestConstants::STATUS_UNVERIFIED)

    again = operation.new(dry_run: false).call
    expect(entry_for(again, pending_id)).to be_nil
  end

  it 'removes the password on the customer record as well', :aggregate_failures do
    id       = insert_account('both')
    customer = Onetime::Customer.create!(email: "both-#{run}@clear.example.com")
    customer.update_passphrase('Before-Verification1!', algorithm: :argon2)
    customer.save
    db[:accounts].where(id: id).update(external_id: customer.extid)

    operation.new(dry_run: false).call

    expect(password_hash(id)).to be_nil
    expect(Onetime::Customer.find_by_extid(customer.extid).has_passphrase?).to be(false)
  ensure
    customer&.destroy!
  end

  # The documented exception (docs/development/data-migrations.md): an operator
  # verification leaves the verification key, so an operator email change makes
  # the account count as pending again, with a password its owner has chosen.
  it 'counts a sign-up as pending again after an operator changes its verified address', :aggregate_failures do
    address  = "moved-#{run}@clear.example.com"
    customer = Onetime::Customer.create!(email: address)
    id       = insert_account('moved')
    db[:accounts].where(id: id).update(external_id: customer.extid)
    verify   = lambda do
      Auth::Operations::Customers::SetVerification.new(
        customer: Onetime::Customer.load(customer.objid), verified: true, actor: 'cli', verified_by: 'cli_provision',
      ).tap(&:call)
    end

    expect(verify.call.sign_up_password_removed?).to be(true)
    db[:account_password_hashes].insert(id: id, password_hash: 'chosen-by-owner')
    expect(verify.call.sign_up_password_removed?).to be(false)

    change = Auth::Operations::Customers::ChangeEmail.new(
      customer: Onetime::Customer.load(customer.objid), new_email: "new-#{address}", actor: 'cli',
      dry_run: false, revoke_sessions: false, notify: false,
    ).call

    expect(change.status).to eq(:success)
    expect(db[:accounts].where(id: id).get(:status_id)).to eq(AuthTestConstants::STATUS_UNVERIFIED)
    expect(db[:account_verification_keys].where(id: id)).not_to be_empty
    expect(password_hash(id)).to eq('chosen-by-owner')
    expect(entry_for(operation.new.call, id)).to include(status: :due)

    expect(verify.call.sign_up_password_removed?).to be(true)
    expect(password_hash(id)).to be_nil
  ensure
    customer && Onetime::Customer.load(customer.objid)&.destroy!
  end

  # The list is made first. What happens between the list and an account's own
  # transaction is played in the reader of the list.
  it 'keeps the password of a person who verifies after the list was made', :aggregate_failures do
    verifying_id = insert_account('verifying')
    gone_id      = insert_account('gone')
    cleared_id   = insert_account('cleared')
    op           = operation.new(dry_run: false)
    allow(op).to receive(:pending).and_wrap_original do |original|
      original.call.tap do
        db[:accounts].where(id: verifying_id).update(status_id: AuthTestConstants::STATUS_VERIFIED)
        db[:account_password_hashes].where(id: verifying_id).update(password_hash: 'chosen-by-owner')
        db[:account_password_hashes].where(id: [gone_id, cleared_id]).delete
        db[:account_verification_keys].where(id: gone_id).delete
        db[:accounts].where(id: gone_id).delete
      end
    end

    result = op.call

    expect(entry_for(result, verifying_id)).to include(status: :kept, reason: :not_pending)
    expect(password_hash(verifying_id)).to eq('chosen-by-owner')
    expect(entry_for(result, gone_id)).to include(status: :kept, reason: :gone)
    expect(entry_for(result, cleared_id)).to include(status: :kept, reason: :no_password)
  end
end
