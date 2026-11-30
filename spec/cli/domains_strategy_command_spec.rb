# spec/cli/domains_strategy_command_spec.rb
#
# frozen_string_literal: true
#
# `bin/ots domains strategy`: the CLI adapter over
# Operations::Domains::SetValidationStrategy (ADR-015). The operation's rules
# are covered in set_validation_strategy_spec.rb; here: argument handling,
# the dry-run default, what reaches the operation, batch behavior, output and
# exit codes.

require_relative 'cli_spec_helper'
require 'tempfile'

RSpec.describe 'Domains Strategy Command', type: :cli do
  let(:features) { Onetime::DomainValidation::Features }
  let(:operation) { Onetime::Operations::Domains::SetValidationStrategy }
  let(:op_calls) { [] }
  let(:statuses) { Hash.new(:changed) }
  let(:records) { {} }

  def record(name, strategy: nil)
    domain                     = Onetime::CustomDomain.new(display_domain: name, org_id: 'org-strategy-cli')
    domain.validation_strategy = strategy
    records[name]              = domain
  end

  def result_for(domain, strategy, dry_run)
    status    = statuses[domain.display_domain]
    status    = :planned if dry_run && status == :changed
    requested = features.canonical_strategy_name(strategy) if strategy
    refused   = operation::REFUSAL_STATUSES.include?(status)
    operation::Result.new(
      status: status, domain_id: domain.domainid, extid: domain.extid, display_domain: domain.display_domain,
      previous: nil, requested: refused ? nil : requested, effective_before: 'approximated',
      effective_after: refused ? 'approximated' : (requested || 'approximated'),
      install_strategy: 'approximated', dry_run: dry_run
    )
  end

  before do
    features.configure(strategy_name: 'approximated')
    allow(Onetime::CustomDomain).to receive(:load_by_display_domain) { |name| records[name] }
    allow(Onetime::CustomDomain).to receive(:find_by_extid).and_return(nil)
    allow(Onetime::CustomDomain).to receive(:find_by_identifier).and_return(nil)
    allow(operation).to receive(:new) do |**kwargs|
      op_calls << kwargs
      double('SetValidationStrategy', call: result_for(kwargs[:domain], kwargs[:strategy], kwargs[:dry_run]))
    end
  end

  after { features.reset! }

  def run(*args)
    output = run_cli_command_quietly('domains', 'strategy', *args)
    [output[:stdout], output[:stderr], last_exit_code]
  end

  describe 'showing' do
    it 'prints the effective strategy and where it comes from, without calling the operation' do
      record('a.example.com')
      record('b.example.com', strategy: 'caddy_on_demand')

      stdout, _, code = run('a.example.com', 'b.example.com')

      expect(stdout).to include('a.example.com: approximated (install strategy (approximated))')
      expect(stdout).to include('b.example.com: caddy_on_demand (set on the domain)')
      expect(op_calls).to be_empty
      expect(code).to eq(0)
    end

    it 'reports a domain that is not found, goes on, and exits 1' do
      record('a.example.com')

      stdout, _, code = run('missing.example.com', 'a.example.com')

      expect(stdout).to include('missing.example.com: Domain not found')
      expect(stdout).to include('a.example.com: approximated')
      expect(code).to eq(1)
    end

    it 'says when a stored value is ignored' do
      record('odd.example.com', strategy: 'passthrough')

      stdout, = run('odd.example.com')

      expect(stdout).to include("odd.example.com: approximated (install strategy (approximated); stored value 'passthrough' is ignored)")
    end

    it 'falls back to the identifier when neither the name nor the extid matches' do
      domain = Onetime::CustomDomain.new(display_domain: 'd.example.com', org_id: 'org-strategy-cli')
      allow(Onetime::CustomDomain).to receive(:find_by_identifier).with('objid1234').and_return(domain)

      stdout, _, code = run('objid1234')

      expect(Onetime::CustomDomain).to have_received(:find_by_extid).with('objid1234')
      expect(stdout).to include('d.example.com: approximated')
      expect(code).to eq(0)
    end

    it 'falls back to the extid and then the identifier' do
      domain = Onetime::CustomDomain.new(display_domain: 'c.example.com', org_id: 'org-strategy-cli')
      allow(Onetime::CustomDomain).to receive(:find_by_extid).with('cd1234').and_return(domain)

      stdout, _, code = run('cd1234')

      expect(stdout).to include('c.example.com: approximated')
      expect(code).to eq(0)
    end

    it 'emits rows as JSON' do
      record('b.example.com', strategy: 'caddy')

      stdout, = run('b.example.com', '--json')

      expect(JSON.parse(stdout)).to eq([{
        'input' => 'b.example.com', 'display_domain' => 'b.example.com', 'extid' => records['b.example.com'].extid,
        'status' => 'shown', 'override' => 'caddy_on_demand', 'stored' => 'caddy', 'effective' => 'caddy_on_demand',
        'install_strategy' => 'approximated'
      }])
    end
  end

  describe 'setting' do
    before { record('a.example.com') }

    it 'is a dry run without --apply' do
      stdout, _, code = run('a.example.com', '--set', 'caddy')

      expect(op_calls).to eq([{
        domain: records['a.example.com'], strategy: 'caddy', actor: Onetime::CLI::Customers::Shared::CLI_ACTOR,
        dry_run: true, allow_unconfirmed: false
      }])
      expect(stdout).to include('a.example.com: would change approximated -> caddy_on_demand')
      expect(stdout).not_to include('domains verify')
      expect(code).to eq(0)
    end

    it 'writes with --apply and points at verify' do
      stdout, _, code = run('a.example.com', '--set', 'caddy_on_demand', '--apply')

      expect(op_calls.first).to include(strategy: 'caddy_on_demand', dry_run: false)
      expect(stdout).to include('a.example.com: changed approximated -> caddy_on_demand')
      expect(stdout).to include('bin/ots domains verify DOMAIN')
      expect(code).to eq(0)
    end

    # WriteGate's -f alias for --apply is dropped here: beside --file it
    # reads as "file".
    it 'does not take -f for --apply' do
      run('a.example.com', '--set', 'caddy_on_demand', '-f')

      expect(op_calls).to all(include(dry_run: true))
    end

    %w[-y --yes].each do |flag|
      it "takes #{flag} for --apply" do
        run('a.example.com', '--set', 'caddy_on_demand', flag)

        expect(op_calls.first).to include(dry_run: false)
      end
    end

    it 'exits 1 with --json when a domain is refused' do
      statuses['a.example.com'] = :unconfirmed

      stdout, _, code = run('a.example.com', '--set', 'caddy_on_demand', '--apply', '--json')

      expect(JSON.parse(stdout).first).to include('status' => 'unconfirmed', 'refused' => true)
      expect(code).to eq(1)
    end

    it 'passes --allow-unconfirmed through' do
      run('a.example.com', '--set', 'caddy_on_demand', '--allow-unconfirmed', '--apply')

      expect(op_calls.first).to include(allow_unconfirmed: true)
    end

    it 'passes nil for --clear' do
      run('a.example.com', '--clear', '--apply')

      expect(op_calls.first).to include(strategy: nil, dry_run: false)
    end

    it 'reports an unchanged domain and exits 0' do
      statuses['a.example.com'] = :unchanged

      stdout, _, code = run('a.example.com', '--set', 'approximated', '--apply')

      expect(stdout).to include('a.example.com: already approximated, nothing to change')
      expect(code).to eq(0)
    end

    {
      invalid_strategy: 'not a per-domain strategy',
      install_passthrough: 'only --clear is allowed',
      unconfirmed: '--allow-unconfirmed',
    }.each do |status, hint|
      it "reports a #{status} refusal with its hint and exits 1" do
        statuses['a.example.com'] = status

        stdout, _, code = run('a.example.com', '--set', 'caddy_on_demand', '--apply')

        expect(stdout).to include("a.example.com: REFUSED (#{status})").and include(hint)
        expect(code).to eq(1)
      end
    end

    it 'goes on past a refused and a missing domain in a batch' do
      record('b.example.com')
      record('c.example.com')
      statuses['b.example.com'] = :unconfirmed

      stdout, _, code = run('a.example.com', 'b.example.com', 'missing.example.com', 'c.example.com',
        '--set', 'caddy_on_demand', '--apply')

      expect(op_calls.map { |call| call[:domain].display_domain }).to eq(%w[a.example.com b.example.com c.example.com])
      expect(stdout).to include('a.example.com: changed', 'b.example.com: REFUSED', 'missing.example.com: Domain not found',
        'c.example.com: changed')
      expect(code).to eq(1)
    end

    it 'reports an operation that raises in its row and goes on' do
      record('b.example.com')
      allow(operation).to receive(:new) do |**kwargs|
        raise 'datastore down' if kwargs[:domain].display_domain == 'a.example.com'

        double('SetValidationStrategy', call: result_for(kwargs[:domain], kwargs[:strategy], kwargs[:dry_run]))
      end

      stdout, _, code = run('a.example.com', 'b.example.com', '--set', 'caddy_on_demand', '--apply')

      expect(stdout).to include('a.example.com: Failed: datastore down', 'b.example.com: changed')
      expect(code).to eq(1)
    end

    it 'emits rows as JSON' do
      stdout, = run('a.example.com', '--set', 'caddy', '--apply', '--json')

      expect(JSON.parse(stdout).first).to include(
        'display_domain' => 'a.example.com', 'status' => 'changed', 'refused' => false,
        'requested' => 'caddy_on_demand', 'effective_before' => 'approximated',
        'effective_after' => 'caddy_on_demand', 'dry_run' => false
      )
    end
  end

  describe '--file' do
    it 'reads one domain per line, skipping blanks, comments and duplicates' do
      record('a.example.com')
      record('b.example.com')

      Tempfile.create('strategy-batch') do |file|
        file.write("# batch 1\na.example.com\n\n  b.example.com  \na.example.com\n")
        file.flush

        run('b.example.com', '--file', file.path, '--set', 'caddy_on_demand', '--apply')
      end

      expect(op_calls.map { |call| call[:domain].display_domain }).to eq(%w[b.example.com a.example.com])
    end

    it 'exits 1 for a file it cannot read' do
      stdout, stderr, code = run('--file', '/nonexistent/batch.txt', '--set', 'caddy_on_demand')

      expect(stdout + stderr).to include('Cannot read /nonexistent/batch.txt')
      expect(op_calls).to be_empty
      expect(code).to eq(1)
    end
  end

  describe 'contradictory or incomplete options' do
    before { record('a.example.com') }

    it 'refuses --set with --clear' do
      stdout, stderr, code = run('a.example.com', '--set', 'caddy_on_demand', '--clear')

      expect(stdout + stderr).to include('--set and --clear are contradictory')
      expect(op_calls).to be_empty
      expect(code).to eq(1)
    end

    it 'refuses --apply with nothing to write' do
      stdout, stderr, code = run('a.example.com', '--apply')

      expect(stdout + stderr).to include('--apply needs --set or --clear')
      expect(code).to eq(1)
    end

    it 'refuses a call with no domain' do
      stdout, stderr, code = run('--set', 'caddy_on_demand')

      expect(stdout + stderr).to include('Give at least one domain, or --file')
      expect(code).to eq(1)
    end
  end
end
