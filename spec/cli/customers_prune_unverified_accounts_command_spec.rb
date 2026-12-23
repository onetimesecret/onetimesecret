# spec/cli/customers_prune_unverified_accounts_command_spec.rb
#
# frozen_string_literal: true

require_relative 'cli_spec_helper'

# The CLI manifest (lib/onetime/cli.rb) require is applied centrally; require
# the command here so the registry has it regardless of manifest ordering.
require 'sequel'
require 'onetime/cli/customers/prune_unverified_accounts_command'
require 'auth/operations/customers/prune_unverified_accounts'

# CLI-layer coverage only (review finding R3-02). Which rows go is covered by
# apps/web/auth/spec/integration/full/prune_unverified_accounts_spec.rb; these
# examples cover what the command adds: dry run by default, the report, the
# JSON document and the exit codes.
RSpec.describe 'customers prune-unverified-accounts', type: :cli do
  let(:operation) { Auth::Operations::Customers::PruneUnverifiedAccounts }
  let(:op) { instance_double(operation) }

  def row(status, **)
    {
      account_id: 41, extid: 'ur_leftover', email: 'le****@e****.com',
      created_at: Time.utc(2026, 12, 1, 9, 30), status: status, **
    }
  end

  def build_result(*rows, dry_run: true, period: 604_800)
    operation::Result.new(dry_run: dry_run, period: period, results: rows)
  end

  def run_command(*)
    run_cli_command_quietly('customers', 'prune-unverified-accounts', *)
  end

  before do
    allow(operation).to receive(:new).and_return(op)
    allow(op).to receive(:call).and_return(build_result(row(:due)))
  end

  it 'lists the rows and deletes nothing by default', :aggregate_failures do
    output = run_command

    expect(operation).to have_received(:new).with(dry_run: true)
    expect(output[:stdout]).to include('DRY RUN', '41', 'ur_leftover', 'le****@e****.com', '2026-12-01 09:30 UTC')
    expect(output[:stdout]).to include('1 account(s) would be deleted', '--confirm')
    expect(last_exit_code).to eq(0)
  end

  it 'deletes with --confirm and names the rows that stayed', :aggregate_failures do
    allow(op).to receive(:call)
      .and_return(build_result(row(:removed), row(:kept, reason: :customer_found), dry_run: false))

    output = run_command('--confirm')

    expect(operation).to have_received(:new).with(dry_run: false)
    expect(output[:stdout]).to include('LIVE', '-> removed', '-> kept: customer_found', 'Deleted 1 of 2 account(s).')
    expect(last_exit_code).to eq(0)
  end

  it 'exits 1 when an address could not be released', :aggregate_failures do
    allow(op).to receive(:call)
      .and_return(build_result(row(:blocked, reason: :address_not_released), dry_run: false))

    output = run_command('--confirm')

    expect(output[:stdout]).to include('-> blocked: address_not_released', 'bin/ots customers doctor --all --repair')
    expect(last_exit_code).to eq(1)
  end

  it 'says so when there is nothing to prune, or when accounts do not expire', :aggregate_failures do
    allow(op).to receive(:call).and_return(build_result, build_result(period: 0))

    expect(run_command[:stdout]).to include('every unverified account past its period has a customer record')
    expect(run_command[:stdout]).to include('AUTH_UNVERIFIED_ACCOUNT_TTL is 0')
    expect(last_exit_code).to eq(0)
  end

  it 'prints one JSON document with --json', :aggregate_failures do
    payload = JSON.parse(run_command('--json')[:stdout])

    expect(payload.keys).to match_array(%w[dry_run period results])
    expect(payload['results']).to contain_exactly(include('account_id' => 41, 'status' => 'due'))
    expect(last_exit_code).to eq(0)
  end

  [
    Onetime::Problem.new('Auth database unavailable (simple auth mode?)'),
    Sequel::DatabaseConnectionError.new('connection refused'),
    Redis::CannotConnectError.new('connection refused'),
  ].each do |error|
    it "exits 1 with the reason on #{error.class}", :aggregate_failures do
      allow(op).to receive(:call).and_raise(error)

      expect(run_command('--confirm')[:stderr]).to include(error.message)
      expect(last_exit_code).to eq(1)
      expect(JSON.parse(run_command('--json')[:stdout])).to eq('error' => "Cannot prune: #{error.message}")
      expect(last_exit_code).to eq(1)
    end
  end

  it 'renders the help', :aggregate_failures do
    output = run_command('--help')

    expect(output[:stdout]).to include('bin/ots customers prune-unverified-accounts [options]')
    expect(op).not_to have_received(:call)
  end
end
