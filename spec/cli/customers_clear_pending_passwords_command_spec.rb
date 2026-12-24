# spec/cli/customers_clear_pending_passwords_command_spec.rb
#
# frozen_string_literal: true

require_relative 'cli_spec_helper'

# The CLI manifest (lib/onetime/cli.rb) require is applied centrally; require
# the command here so the registry has it regardless of manifest ordering.
require 'sequel'
require 'onetime/cli/customers/clear_pending_passwords_command'
require 'auth/operations/customers/clear_pending_passwords'

# CLI-layer coverage only. Which hashes go is covered by
# apps/web/auth/spec/integration/full/clear_pending_passwords_spec.rb; these
# examples cover what the command adds: dry run by default, the report, the
# JSON document and the exit codes.
RSpec.describe 'customers clear-pending-passwords', type: :cli do
  let(:operation) { Auth::Operations::Customers::ClearPendingPasswords }
  let(:op) { instance_double(operation) }

  def row(status, **)
    {
      account_id: 41, extid: 'ur_pending', email: 'pe****@e****.com',
      created_at: Time.utc(2026, 12, 1, 9, 30), status: status, **
    }
  end

  def build_result(*rows, dry_run: true)
    operation::Result.new(dry_run: dry_run, results: rows)
  end

  def run_command(*)
    run_cli_command_quietly('customers', 'clear-pending-passwords', *)
  end

  before do
    allow(operation).to receive(:new).and_return(op)
    allow(op).to receive(:call).and_return(build_result(row(:due)))
  end

  it 'lists the accounts and deletes nothing by default', :aggregate_failures do
    output = run_command

    expect(operation).to have_received(:new).with(dry_run: true)
    expect(output[:stdout]).to include('DRY RUN', '41', 'ur_pending', 'pe****@e****.com', '2026-12-01 09:30 UTC')
    expect(output[:stdout]).to include('1 password hash(es) would be deleted', '--confirm')
    expect(last_exit_code).to eq(0)
  end

  it 'deletes with --confirm and names the accounts that kept theirs', :aggregate_failures do
    allow(op).to receive(:call)
      .and_return(build_result(row(:cleared), row(:kept, reason: :not_unverified), dry_run: false))

    output = run_command('--confirm')

    expect(operation).to have_received(:new).with(dry_run: false)
    expect(output[:stdout]).to include('LIVE', '-> cleared', '-> kept: not_unverified', 'Deleted 1 of 2 password hash(es).')
    expect(last_exit_code).to eq(0)
  end

  it 'says so when there is nothing to clear' do
    allow(op).to receive(:call).and_return(build_result)

    expect(run_command[:stdout]).to include('Nothing to clear')
  end

  it 'prints one JSON document with --json', :aggregate_failures do
    document = JSON.parse(run_command('--json')[:stdout])

    expect(document['dry_run']).to be(true)
    expect(document['results'].first).to include('account_id' => 41, 'status' => 'due')
  end

  it 'exits 1 when the auth database is not available', :aggregate_failures do
    allow(operation).to receive(:new).and_raise(Onetime::Problem, 'Auth database unavailable (simple auth mode?)')

    expect(run_command[:stderr]).to include('Cannot clear pending passwords: Auth database unavailable')
    expect(last_exit_code).to eq(1)

    expect(JSON.parse(run_command('--json')[:stdout])).to include('error' => /Auth database unavailable/)
    expect(last_exit_code).to eq(1)
  end
end
