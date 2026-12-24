# spec/cli/customers_unproven_passwords_command_spec.rb
#
# frozen_string_literal: true

require_relative 'cli_spec_helper'

# The CLI manifest (lib/onetime/cli.rb) require is applied centrally; require
# the command here so the registry has it regardless of manifest ordering.
require 'sequel'
require 'onetime/cli/customers/unproven_passwords_command'
require 'auth/operations/customers/unproven_passwords'

# CLI-layer coverage only. Which accounts are listed is covered by
# apps/web/auth/spec/integration/full/unproven_passwords_spec.rb; these examples
# cover what the command adds: the report, the JSON document and the exit codes.
RSpec.describe 'customers unproven-passwords', type: :cli do
  let(:operation) { Auth::Operations::Customers::UnprovenPasswords }
  let(:op) { instance_double(operation) }

  def row(**)
    {
      account_id: 41,
      extid: 'ur_sso',
      email: 'pe****@e****.com',
      created_at: Time.utc(2026, 10, 1, 9, 30),
      reasons: [:sso],
      providers: %w[oidc github],
      verified_by: nil,
      password_in: :auth_database,
      password_stored_at: Time.utc(2026, 10, 1, 9, 31),
      password_changed_at: nil,
      sign_up_logged: true,
      **,
    }
  end

  def build_result(*rows, password_reset: 0, emailed_link: 0, without_customer: 0, without_evidence: 0)
    operation::Result.new(
      accounts: rows,
      left_out: { password_reset: password_reset, emailed_link: emailed_link },
      without_customer: without_customer,
      without_evidence: without_evidence,
    )
  end

  def run_command(*)
    run_cli_command_quietly('customers', 'unproven-passwords', *)
  end

  before do
    allow(operation).to receive(:new).and_return(op)
    allow(op).to receive(:call).and_return(build_result(row))
  end

  it 'prints the facts of each account', :aggregate_failures do
    output = run_command

    expect(output[:stdout]).to include('Read-only', '41', 'ur_sso', 'pe****@e****.com', 'created 2026-10-01 09:30 UTC')
    expect(output[:stdout]).to include('has an SSO identity (oidc, github)', 'verified: not recorded')
    expect(output[:stdout]).to include('password: first stored 2026-10-01 09:31 UTC')
    expect(output[:stdout]).to include('1 account(s) to review', 'does not show who chose a password')
    expect(output[:stdout]).not_to include('audit log', 'Not listed', 'Not checked', 'Not settled')
    expect(last_exit_code).to eq(0)
  end

  it 'prints what the audit log and the customer record add', :aggregate_failures do
    allow(op).to receive(:call).and_return(
      build_result(
        row(
          reasons: [:invite, :operator],
          verified_by: 'invite_token',
          password_changed_at: Time.utc(2026, 11, 5, 8, 0),
          sign_up_logged: false,
        ),
        row(account_id: 42, password_in: :customer_record, password_stored_at: nil),
        password_reset: 3,
        emailed_link: 7,
      ),
    )

    output = run_command[:stdout]

    expect(output).to include('signed up with an invitation; verified by an operator', 'verified: invite_token')
    expect(output).to include('changed 2026-11-05 08:00 UTC by someone who knew the earlier one')
    expect(output).to include('the audit log does not reach back to a sign-up')
    expect(output).to include('from simple auth mode, on the customer record')
    expect(output).to include('2 account(s) to review')
    expect(output).to include('3 replaced the password through the emailed reset', '7 opened the account with the emailed link')
  end

  it 'says so when there is nothing to review', :aggregate_failures do
    allow(op).to receive(:call).and_return(build_result)

    output = run_command[:stdout]

    expect(output).to include('No account found')
    expect(output).not_to include('Not settled', 'Not checked')
    expect(last_exit_code).to eq(0)
  end

  it 'prints one JSON document with --json', :aggregate_failures do
    allow(op).to receive(:call).and_return(build_result(row, emailed_link: 7, without_evidence: 12))

    document = JSON.parse(run_command('--json')[:stdout])

    expect(document.keys).to eq(%w[accounts left_out without_customer without_evidence])
    expect(document['accounts'].first).to include('account_id' => 41, 'reasons' => ['sso'], 'sign_up_logged' => true)
    expect(document['left_out']).to eq('password_reset' => 0, 'emailed_link' => 7)
    expect(document['without_evidence']).to eq(12)
  end

  it 'has the count of accounts that nothing settles in the JSON document also when it is 0' do
    expect(JSON.parse(run_command('--json')[:stdout])).to include('without_evidence' => 0)
  end

  {
    invite: 'signed up with an invitation',
    autoverify: 'opened at sign-up, which asked for no verification',
    former_sso: 'the customer record says SSO verified it, but no SSO identity is left',
    operator: 'verified by an operator before the owner used the emailed link',
    other: 'opened without the emailed link, the log does not show how',
  }.each do |reason, words|
    it "has words for the reason #{reason}" do
      allow(op).to receive(:call).and_return(build_result(row(reasons: [reason], providers: [])))

      expect(run_command[:stdout]).to include("why:      #{words}\n")
    end
  end

  it 'does not read as clean when accounts are left that nothing settles', :aggregate_failures do
    allow(op).to receive(:call).and_return(build_result(without_evidence: 12))

    output = run_command[:stdout]

    expect(output).to include('No account found')
    expect(output).to include('Not settled: 12 other verified account(s) have a password')
    expect(output).to include('bin/ots customers show EMAIL', 'reset the password')
  end

  it 'warns about accounts without a customer record', :aggregate_failures do
    allow(op).to receive(:call).and_return(build_result(row, without_customer: 9))

    output = run_command[:stdout]

    expect(output).to include('Not checked in full: 9 other verified account(s) have no customer record', 'right Redis database')
  end

  it 'explains in its help what the list cannot tell', :aggregate_failures do
    output = run_command('--help')[:stdout]

    expect(output).to include('It is read-only', 'does not show who chose a password', 'Not found by this command')
    expect(operation).not_to have_received(:new)
  end

  it 'exits 1 when the auth database is not available', :aggregate_failures do
    allow(operation).to receive(:new).and_raise(Onetime::Problem, 'Auth database unavailable (simple auth mode?)')

    expect(run_command[:stderr]).to include('Cannot list unproven passwords: Auth database unavailable')
    expect(last_exit_code).to eq(1)

    expect(JSON.parse(run_command('--json')[:stdout])).to include('error' => /Auth database unavailable/)
    expect(last_exit_code).to eq(1)
  end

  # Not a partial report: the counts would read as complete.
  [
    Sequel::DatabaseError.new('the database went away'),
    Redis::CannotConnectError.new('the server went away'),
  ].each do |outage|
    it "exits 1 without a report on a #{outage.class}", :aggregate_failures do
      allow(op).to receive(:call).and_raise(outage)

      output = run_command
      expect(output[:stderr]).to include("Cannot list unproven passwords: #{outage.message}")
      expect(output[:stdout]).not_to include('No account found')
      expect(last_exit_code).to eq(1)

      expect(JSON.parse(run_command('--json')[:stdout])).to eq('error' => "Cannot list unproven passwords: #{outage.message}")
      expect(last_exit_code).to eq(1)
    end
  end
end
