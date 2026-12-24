# apps/web/auth/spec/integration/full/set_customer_verification_postgres_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration (full mode, PostgreSQL)
# =============================================================================
#
# An operator verifies a pending sign-up while its owner redeems the emailed
# link. The operator's call removes the password of a pending sign-up
# (discard_sign_up_password:), and must not take the one the owner has just
# chosen. That depends on the row lock and on PostgreSQL reading the status
# again after the wait, so it needs two connections to a real server.
#
# RUN:
#   tests/lanes/run full-pg \
#     --only apps/web/auth/spec/integration/full/set_customer_verification_postgres_spec.rb
# =============================================================================

require_relative '../../spec_helper'
require 'auth/operations/set_customer_verification'

RSpec.describe Auth::Operations::SetCustomerVerification, :postgres_database, type: :integration do
  let(:email) { "operator-race-#{SecureRandom.hex(8)}@example.com" }
  let(:customer) { Onetime::Customer.create!(email: email) }
  let(:operation) do
    described_class.new(
      customer: customer, verified: true, verified_by: 'colonel_admin', db: test_db, discard_sign_up_password: true,
    )
  end
  let!(:account_id) do
    test_db[:accounts].insert(
      email: email, external_id: customer.extid, status_id: AuthTestConstants::STATUS_UNVERIFIED,
    ).tap do |id|
      test_db[:account_password_hashes].insert(id: id, password_hash: 'from-sign-up')
      test_db[:account_verification_keys].insert(id: id, key: 'emailed')
    end
  end

  after { customer.destroy! }

  def wait_for_blocked_connection
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
    waiting  = test_db[:pg_stat_activity]
      .where(datname: Sequel.function(:current_database), wait_event_type: 'Lock')
    # Inside a transaction PostgreSQL answers from a snapshot of the view.
    loop do
      test_db.get(Sequel.function(:pg_stat_clear_snapshot))
      return unless waiting.empty?
      raise 'The operator verification did not wait for the lock' if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.02
    end
  end

  it 'keeps the password an owner chooses at the same time', :aggregate_failures do
    operator = nil
    test_db.transaction do
      # What redeeming the emailed link writes.
      test_db[:accounts].where(id: account_id).update(status_id: AuthTestConstants::STATUS_VERIFIED)
      test_db[:account_password_hashes].where(id: account_id).update(password_hash: 'chosen-by-owner')
      test_db[:account_verification_keys].where(id: account_id).delete

      operator = Thread.new { operation.call }
      wait_for_blocked_connection
    end

    expect(operator.join(10)).not_to be_nil
    expect(operator.value).to eq(:success)
    expect(operation.sign_up_password_removed?).to be(false)
    expect(test_db[:account_password_hashes].where(id: account_id).get(:password_hash)).to eq('chosen-by-owner')
  end

  it 'removes the sign-up password when the owner does nothing', :aggregate_failures do
    expect(operation.call).to eq(:success)
    expect(operation.sign_up_password_removed?).to be(true)
    expect(test_db[:account_password_hashes].where(id: account_id)).to be_empty
  end
end
