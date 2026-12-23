# spec/cli/customers_expire_unverified_command_spec.rb
#
# frozen_string_literal: true

require_relative 'cli_spec_helper'
require 'sequel'
require 'auth/operations/customers/expire_unverified'

# CLI-layer coverage only (review finding R3-04). What the run removes is
# covered by try/unit/auth/operations/expire_unverified_try.rb and
# apps/web/auth/spec/integration/full_mfa/create_account_unverified_duplicate_spec.rb;
# these examples cover what the command adds: dry run by default, the report,
# the JSON document, and exit codes a cron job can go by.
RSpec.describe 'customers expire-unverified', type: :cli do
  let(:operation) { Auth::Operations::Customers::ExpireUnverified }
  let(:op) { instance_double(operation) }

  def entry(status, extid: 'ur_unverified', **)
    { objid: 'internal-objid', extid: extid, status: status, ** }
  end

  def build_result(*entries, dry_run: true, adopted: 0)
    operation::Result.new(dry_run: dry_run, adopted: adopted, results: entries)
  end

  def run_command(*)
    run_cli_command_quietly('customers', 'expire-unverified', *)
  end

  before do
    allow(operation).to receive(:new).and_return(op)
    allow(op).to receive(:call).and_return(build_result(entry(:due)))
    allow(Onetime::Customer).to receive(:unverified_account_ttl).and_return(604_800)
    allow(Onetime.auth_config).to receive(:simple_by_default?).and_return(false)
  end

  it 'lists what is due and removes nothing by default', :aggregate_failures do
    output = run_command

    expect(operation).to have_received(:new).with(dry_run: true, limit: operation::DEFAULT_LIMIT)
    expect(output[:stdout]).to include('DRY RUN', 'ur_unverified', '1 account(s) would be removed', '--confirm')
    expect(output[:stdout]).not_to include('internal-objid')
    expect(last_exit_code).to eq(0)
  end

  it 'counts an account that turned out to be verified as kept, not as due' do
    allow(op).to receive(:call).and_return(build_result(entry(:due), entry(:account_verified, extid: 'ur_open')))

    expect(run_command[:stdout]).to include('ur_open', '-> account_verified', '1 account(s) would be removed')
  end

  it 'runs the removal once with --confirm', :aggregate_failures do
    allow(op).to receive(:call)
      .and_return(build_result(entry(:expired), entry(:verified), entry(:gone, extid: nil), dry_run: false, adopted: 2))

    output = run_command('--confirm', '--limit', '25')

    expect(operation).to have_received(:new).with(dry_run: false, limit: 25)
    expect(op).to have_received(:call).once
    expect(output[:stdout]).to include('LIVE', '-> expired', '-> verified', '-> gone', 'Removed 1 of 3')
    expect(output[:stdout]).to include('2 account(s) from release 0.27.0')
    expect(last_exit_code).to eq(0)
  end

  it 'exits 1 and names the blockers when a removal did not complete', :aggregate_failures do
    deferred = entry(:deferred, stage: :preflight, blockers: [{ code: :organization_has_members }])
    allow(op).to receive(:call).and_return(build_result(deferred, dry_run: false))

    output = run_command('--confirm')

    expect(output[:stdout]).to include('-> deferred', 'stage: preflight', 'organization_has_members')
    expect(last_exit_code).to eq(1)
  end

  it 'says that more accounts may be due when the limit was reached', :aggregate_failures do
    allow(op).to receive(:call).and_return(build_result(entry(:expired), dry_run: false))

    expect(run_command('--confirm', '--limit', '1')[:stdout]).to include('Run it again for the rest')
    expect(run_command('--confirm', '--limit', '2')[:stdout]).not_to include('Run it again for the rest')
  end

  it 'refuses a limit that is not positive', :aggregate_failures do
    expect(run_command('--limit', '0')[:stderr]).to include('--limit must be 1 or more')
    expect(last_exit_code).to eq(1)
    expect(operation).not_to have_received(:new)
  end

  # The setting turns expiry off, whatever starts the run.
  it 'removes nothing and exits 0 when unverified accounts do not expire', :aggregate_failures do
    allow(Onetime::Customer).to receive(:unverified_account_ttl).and_return(0)

    expect(run_command('--confirm')[:stdout]).to include('AUTH_UNVERIFIED_ACCOUNT_TTL is 0')
    expect(last_exit_code).to eq(0)
    expect(JSON.parse(run_command('--confirm', '--json')[:stdout]))
      .to eq('dry_run' => false, 'period' => 0, 'adopted' => 0, 'results' => [])
    expect(operation).not_to have_received(:new)
  end

  it 'prints one JSON document with --json', :aggregate_failures do
    payload = JSON.parse(run_command('--json')[:stdout])

    expect(payload).to eq(
      'dry_run' => true,
      'period' => 604_800,
      'adopted' => 0,
      'results' => [{ 'extid' => 'ur_unverified', 'status' => 'due' }],
    )
    expect(last_exit_code).to eq(0)
  end

  it 'notes on a dry run that no auth account was checked when the auth mode is a default' do
    allow(Onetime.auth_config).to receive(:simple_by_default?).and_return(true)

    expect(run_command[:stdout]).to include('AUTHENTICATION_MODE is not set')
  end

  [
    Auth::Operations::Customers::ExpireUnverified::AuthModeError.new('AUTHENTICATION_MODE is not set'),
    Sequel::DatabaseConnectionError.new('connection refused'),
    Redis::CannotConnectError.new('connection refused'),
  ].each do |error|
    it "exits 1 with the reason on #{error.class}", :aggregate_failures do
      allow(op).to receive(:call).and_raise(error)

      expect(run_command('--confirm')[:stderr]).to include(error.message)
      expect(last_exit_code).to eq(1)
      expect(JSON.parse(run_command('--confirm', '--json')[:stdout]))
        .to eq('error' => "Cannot expire unverified accounts: #{error.message}")
      expect(last_exit_code).to eq(1)
    end
  end

  it 'renders the help', :aggregate_failures do
    expect(run_command('--help')[:stdout]).to include('bin/ots customers expire-unverified [options]', 'cron')
    expect(operation).not_to have_received(:new)
  end
end
