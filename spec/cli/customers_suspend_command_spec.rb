# spec/cli/customers_suspend_command_spec.rb
#
# frozen_string_literal: true

require_relative 'cli_spec_helper'

# The CLI translation layer only: the suspension itself is covered in
# apps/web/auth/spec/operations/customers/set_suspension_spec.rb.
RSpec.describe Onetime::CLI::CustomersSuspendCommand do
  let(:command) { described_class.new }
  let(:customer) do
    instance_double(Onetime::Customer, anonymous?: false, extid: 'ur_target', obscure_email: 't***@example.com')
  end

  # A settled auth mode, as an exported AUTHENTICATION_MODE gives: a process
  # without the variable resolves simple mode by default, and the command
  # refuses (and exits) before the paths these examples exercise. The
  # refusal examples stub it true.
  before do
    allow(Onetime.auth_config).to receive(:simple_by_default?).and_return(false)
    allow(command).to receive(:boot_application!)
    allow(command).to receive(:resolve_customer).and_return(customer)
  end

  def suspension_result(status: :success, oauth_grants_revoked: nil, oauth_grants_unchecked: nil)
    Auth::Operations::Customers::SetSuspension::Result.new(
      status: status,
      customer: customer,
      suspended: true,
      sessions_revoked: 0,
      oauth_grants_revoked: oauth_grants_revoked,
      oauth_grants_unchecked: oauth_grants_unchecked,
    )
  end

  def stub_suspension(result)
    allow(Auth::Operations::Customers::SetSuspension).to receive(:new)
      .and_return(instance_double(Auth::Operations::Customers::SetSuspension, call: result))
  end

  # Runs the command, returning stdout and the exit status (0 without exit).
  def run_suspend(**)
    original = $stdout
    $stdout  = StringIO.new
    status   = 0
    begin
      command.call(identifier: 'ur_target', yes: true, **)
    rescue SystemExit => ex
      status = ex.status
    end
    [$stdout.string, status]
  ensure
    $stdout = original
  end

  it 'suspends and reports the revoked grant count', :aggregate_failures do
    stub_suspension(suspension_result(oauth_grants_revoked: 2))

    stdout, status = run_suspend

    expect(stdout).to include('Suspended: t***@example.com')
    expect(stdout).to include('oauth grants revoked: 2')
    expect(status).to eq(0)
  end

  # A shell whose AUTH_DATABASE_URL is not the server's finds no auth account
  # for any customer, and its "0" would read as a finished retry.
  context 'when no auth account matched the customer' do
    let(:result) do
      suspension_result(status: :no_change, oauth_grants_revoked: 0, oauth_grants_unchecked: :no_auth_account)
    end

    before { stub_suspension(result) }

    it 'says the grants were not checked and exits non-zero', :aggregate_failures do
      stdout, status = run_suspend

      expect(stdout).to include('t***@example.com is already suspended')
      expect(stdout).to include('OAuth grants were not checked')
      expect(stdout).to include('AUTH_DATABASE_URL')
      expect(stdout).not_to include('oauth grants revoked: 0')
      expect(status).to eq(1)
    end

    it 'reports it in JSON and exits non-zero', :aggregate_failures do
      stdout, status = run_suspend(json: true)

      expect(JSON.parse(stdout)).to include('oauth_grants_revoked' => 0, 'oauth_grants_unchecked' => 'no_auth_account')
      expect(status).to eq(1)
    end
  end

  # bin/ots never runs the auth migrations, so a shell on another database
  # (a fresh sqlite://data/auth.db, a one-off container) finds no
  # oauth_grants table, and the sweep returns nil as it does in simple mode.
  context 'when the auth database has no oauth_grants table' do
    let(:result) do
      suspension_result(status: :no_change, oauth_grants_revoked: nil, oauth_grants_unchecked: :no_grants_table)
    end

    before { stub_suspension(result) }

    it 'says the grants were not checked and exits non-zero', :aggregate_failures do
      stdout, status = run_suspend

      expect(stdout).to include('t***@example.com is already suspended')
      expect(stdout).to include('has no oauth_grants table')
      expect(stdout).to include('OAuth grants were not checked')
      expect(status).to eq(1)
    end

    it 'reports it in JSON and exits non-zero', :aggregate_failures do
      stdout, status = run_suspend(json: true)

      expect(JSON.parse(stdout)).to include('oauth_grants_revoked' => nil, 'oauth_grants_unchecked' => 'no_grants_table')
      expect(status).to eq(1)
    end
  end

  # The revocation runs after the suspension is saved; the grants stay usable.
  it 'exits non-zero and says where to retry when the revocation failed', :aggregate_failures do
    stub_suspension(suspension_result(oauth_grants_revoked: 'failed'))

    original_stderr = $stderr
    $stderr         = StringIO.new
    begin
      stdout, status = run_suspend
      stderr         = $stderr.string
    ensure
      $stderr = original_stderr
    end

    expect(stdout).to include('oauth grants revoked: failed')
    expect(stderr).to include('Revoking the OAuth grants failed; they stay usable.')
    expect(stderr).to include("Run this command again in the server's environment")
    expect(status).to eq(1)
  end

  it 'exits 0 for a repeat suspend that found the account and revoked nothing', :aggregate_failures do
    stub_suspension(suspension_result(status: :no_change, oauth_grants_revoked: 0))

    stdout, status = run_suspend

    expect(stdout).to include('oauth grants revoked: 0')
    expect(status).to eq(0)
  end

  # bin/ots resolves simple auth mode whenever AUTHENTICATION_MODE is not
  # exported into its shell, and a simple-mode suspend revokes no OAuth
  # grants: the retry for a failed revocation would print "already
  # suspended" and exit 0.
  context 'when simple auth mode was resolved by default' do
    before do
      allow(Onetime.auth_config).to receive(:simple_by_default?).and_return(true)
      allow(Auth::Operations::Customers::SetSuspension).to receive(:new)
    end

    it 'refuses before resolving the customer', :aggregate_failures do
      stdout, status = run_suspend

      expect(status).to eq(1)
      expect(stdout).to include('AUTHENTICATION_MODE is not set')
      expect(stdout).to include('AUTH_DATABASE_URL')
      expect(command).not_to have_received(:resolve_customer)
      expect(Auth::Operations::Customers::SetSuspension).not_to have_received(:new)
    end

    it 'refuses in JSON too', :aggregate_failures do
      stdout, status = run_suspend(json: true)

      expect(status).to eq(1)
      expect(JSON.parse(stdout)['error']).to include('AUTHENTICATION_MODE is not set')
    end
  end
end
