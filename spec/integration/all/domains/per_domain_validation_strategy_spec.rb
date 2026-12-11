# spec/integration/all/domains/per_domain_validation_strategy_spec.rb
#
# frozen_string_literal: true

# Per-domain validation strategy (ADR-015) against the real datastore: the
# write, the copies of a record that other code holds while it happens, the
# CLI command over the real operation, verification, the DNS widget token
# and the ACME permission answer.
#
# Only the strategies' network calls are replaced.

require 'spec_helper'
require 'securerandom'
require 'stringio'
require 'onetime/cli'
require 'onetime/operations/verify_domain'
require 'onetime/operations/domains/set_validation_strategy'
require 'domains/logic/base'
require 'domains/logic/domains/get_dns_widget_token'
require_relative '../../../../apps/internal/acme/application'

RSpec.describe 'Per-domain validation strategy', :datastore, type: :integration do
  let(:suffix) { "#{Familia.now.to_i}#{SecureRandom.hex(4)}" }
  let(:features) { Onetime::DomainValidation::Features }
  let(:set_strategy) { Onetime::Operations::Domains::SetValidationStrategy }

  before do
    @customers = []
    @orgs      = []
    @domains   = []
    configure_install('approximated')
  end

  after do
    features.reset!
    @domains.each { |domain| domain.destroy! if domain.exists? }
    @orgs.each do |org|
      org.domains.delete!
      org.destroy! if org.exists?
    end
    @customers.each { |cust| cust.destroy! if cust.exists? }
  end

  # The install strategy for this example, in both places it is read from.
  def configure_install(install)
    conf = YAML.load(YAML.dump(OT.conf))
    ((conf['features'] ||= {})['domains'] ||= {})['validation_strategy'] = install
    allow(OT).to receive(:conf).and_return(OT::Config.wrap(conf))
    features.configure(strategy_name: install, api_key: 'key')
  end

  def create_customer(label)
    Onetime::Customer.create!(email: "per_domain_#{label}_#{suffix}@onetimesecret.com").tap { |cust| @customers << cust }
  end

  def create_org(label, owner = create_customer(label))
    Onetime::Organization.create!("Per-domain #{label} #{suffix}", owner).tap { |org| @orgs << org }
  end

  def create_domain(org, label)
    Onetime::CustomDomain.create!("#{label}-#{suffix}.example.com", org.objid).tap { |domain| @domains << domain }
  end

  def reload(domain)
    Onetime::CustomDomain.find_by_identifier(domain.identifier)
  end

  def stored_strategy(domain)
    reload(domain).validation_strategy
  end

  def apply(domain, strategy, **options)
    set_strategy.new(domain: reload(domain), strategy: strategy, actor: 'cli', dry_run: false, **options).call
  end

  def strategy_double(name)
    instance_double(
      Onetime::DomainValidation::BaseStrategy,
      "#{name} strategy",
      validate_ownership: { validated: true, message: 'TXT check', data: [{ 'match' => true }], mode: name },
      check_status: { ready: true, has_ssl: true, is_resolving: true, data: { 'status' => 'ACTIVE_SSL' } },
      request_certificate: { status: 'requested', data: { 'status' => 'PENDING' } },
      proves_ownership?: true,
      bulk_rate_limit: 0,
    )
  end

  describe 'the write' do
    let(:domain) { create_domain(create_org('write'), 'write') }

    it 'stores the canonical name and changes no other field' do
      domain.ownership_verified = true
      domain.resolving          = true
      domain.vhost              = '{"id":4242}'
      domain.save
      before = Familia.dbclient.hgetall(domain.dbkey)

      expect(apply(domain, 'caddy', allow_unconfirmed: true).status).to eq(:changed)

      after = Familia.dbclient.hgetall(domain.dbkey)
      expect(reload(domain).validation_strategy).to eq('caddy_on_demand')
      expect(reload(domain).effective_validation_strategy).to eq('caddy_on_demand')
      expect(after.keys - before.keys).to eq(['validation_strategy'])
      expect(after.except('validation_strategy', 'updated')).to eq(before.except('updated'))
    end

    it 'removes the field on a clear' do
      apply(domain, 'caddy_on_demand')

      expect(apply(domain, nil).status).to eq(:changed)
      expect(Familia.dbclient.hexists(domain.dbkey, 'validation_strategy')).to be(false)
      expect(reload(domain).effective_validation_strategy).to eq('approximated')
    end

    it 'rewrites a stored alias to the canonical name' do
      domain.validation_strategy = 'caddy'
      domain.save_fields(:validation_strategy)

      expect(apply(domain, 'caddy_on_demand').status).to eq(:changed)
      expect(reload(domain).validation_strategy).to eq('caddy_on_demand')
    end

    it 'goes through the audit model for a plan, a no-change attempt and a refusal' do
      expect(set_strategy.new(domain: reload(domain), strategy: 'caddy', actor: 'cli').call.status).to eq(:planned)
      expect(apply(domain, nil).status).to eq(:unchanged)
      expect(apply(domain, 'passthrough').status).to eq(:invalid_strategy)
      expect(stored_strategy(domain)).to be_nil
    end

    it 'shows in the record and cluster payloads of a reloaded record' do
      apply(domain, 'caddy')

      expect(reload(domain).safe_dump).to include(validation_strategy: 'caddy_on_demand', validation_strategy_overridden: true)
      expect(features.safe_dump_for(reload(domain))).to include(type: 'caddy_on_demand', validation_strategy: 'caddy_on_demand')
    end
  end

  # A bulk verification loads its records up front and reaches each one
  # later; its full save must not write an old strategy back.
  describe 'a copy of the record loaded before the change' do
    let(:domain) { create_domain(create_org('stale'), 'stale') }

    def verify(record, **options)
      Onetime::Operations::VerifyDomain.new(persist: true, **options, **(record.is_a?(Array) ? { domains: record } : { domain: record })).call
    end

    it 'does not undo a strategy set after it was loaded' do
      stale = reload(domain)
      apply(domain, 'caddy_on_demand')

      result = verify(stale, strategy: strategy_double('approximated'))

      expect(result.persisted).to be(true)
      expect(stored_strategy(domain)).to eq('caddy_on_demand')
      expect(reload(domain).ownership_verified).to be(true)
    end

    it 'does not restore a strategy cleared after it was loaded' do
      apply(domain, 'caddy_on_demand')
      stale = reload(domain)
      apply(domain, nil)

      verify(stale, strategy: strategy_double('approximated'))

      expect(Familia.dbclient.hexists(domain.dbkey, 'validation_strategy')).to be(false)
    end

    it 'verifies under the strategy in effect now, in a bulk run too' do
      approximated = strategy_double('approximated')
      caddy        = strategy_double('caddy_on_demand')
      allow(Onetime::DomainValidation::Strategy).to receive(:build) do |name|
        { 'approximated' => approximated, 'caddy_on_demand' => caddy }.fetch(name)
      end
      org   = create_org('bulk')
      plain = create_domain(org, 'plain')
      moved = create_domain(org, 'moved')
      stale = [reload(plain), reload(moved)]
      apply(moved, 'caddy_on_demand')

      result = verify(stale)

      expect(result.total).to eq(2)
      expect(approximated).to have_received(:validate_ownership).once
      expect(caddy).to have_received(:validate_ownership).once
      expect(caddy).to have_received(:validate_ownership).with(have_attributes(identifier: moved.identifier))
      expect(stored_strategy(moved)).to eq('caddy_on_demand')
      expect(stored_strategy(plain)).to be_nil
      [plain, moved].each do |record|
        expect(reload(record)).to have_attributes(ownership_verified: true, ownership_proven?: true)
        expect(reload(record).verified_confirmed_at.to_i).to be_positive
      end
    end

    it 'keeps the strategy when verification creates the vhost' do
      strategy = strategy_double('approximated')
      allow(strategy).to receive(:check_status).and_return(
        { ready: false, message: "Error: Could not find Virtual Host: #{domain.display_domain}" },
        { ready: true, has_ssl: true, is_resolving: true, data: { 'status' => 'ACTIVE_SSL' } },
      )
      stale = reload(domain)
      apply(domain, 'caddy_on_demand')

      verify(stale, strategy: strategy)

      expect(strategy).to have_received(:request_certificate)
      expect(stored_strategy(domain)).to eq('caddy_on_demand')
    end
  end

  describe 'CustomDomain#reload_validation_strategy!' do
    it 'changes nothing on a record that is not stored' do
      record = Onetime::CustomDomain.new(display_domain: "unsaved-#{suffix}.example.com", org_id: 'org-unsaved')
      record.validation_strategy = 'caddy_on_demand'

      expect(record.reload_validation_strategy!.validation_strategy).to eq('caddy_on_demand')
    end

    it 'changes nothing when the read fails' do
      record = create_domain(create_org('readfail'), 'readfail')
      record.validation_strategy = 'approximated'
      allow(record.dbclient).to receive(:hmget).and_raise(Redis::CannotConnectError)

      expect(record.reload_validation_strategy!.validation_strategy).to eq('approximated')
    end
  end

  describe 'bin/ots domains strategy over the real operation' do
    let(:domain) { create_domain(create_org('cli'), 'cli') }

    def run_command(**options)
      command = Onetime::CLI::DomainsStrategyCommand.new
      allow(command).to receive(:boot_application!)
      original = $stdout
      $stdout  = StringIO.new
      begin
        command.call(domains: [domain.display_domain], **options)
        $stdout.string
      ensure
        $stdout = original
      end
    end

    it 'sets, shows and clears' do
      expect(run_command(set: 'caddy', apply: true)).to include("#{domain.display_domain}: changed approximated -> caddy_on_demand")
      expect(stored_strategy(domain)).to eq('caddy_on_demand')

      expect(run_command).to include("#{domain.display_domain}: caddy_on_demand (set on the domain)")

      expect(run_command(clear: true)).to include("#{domain.display_domain}: would change caddy_on_demand -> approximated")
      expect(stored_strategy(domain)).to eq('caddy_on_demand')

      expect(run_command(clear: true, apply: true)).to include('changed caddy_on_demand -> approximated')
      expect(stored_strategy(domain)).to be_nil
    end

    it 'finds the domain by extid' do
      command = Onetime::CLI::DomainsStrategyCommand.new
      expect(command.send(:find_domain, domain.extid).identifier).to eq(domain.identifier)
      expect(command.send(:find_domain, domain.identifier).identifier).to eq(domain.identifier)
    end
  end

  describe 'the DNS widget token for a named domain' do
    let(:owner) { create_customer('owner') }
    let(:outsider) { create_customer('outsider') }
    let(:org) { create_org('widget', owner) }
    let(:held) { create_domain(org, 'held') }
    let(:token) { { available: true, token: 'tok', api_url: 'https://apx.example', expires_in: 600 } }

    before do
      allow_any_instance_of(Onetime::DomainValidation::ApproximatedStrategy)
        .to receive(:get_dns_widget_token).and_return(token)
      apply(held, 'approximated')
      configure_install('caddy_on_demand')
    end

    def request(cust, name)
      logic = DomainsAPI::Logic::Domains::GetDnsWidgetToken.allocate
      logic.instance_variable_set(:@params, { 'domain' => name })
      logic.instance_variable_set(:@cust, cust)
      allow(logic).to receive(:require_organization!)
      logic.process_params
      logic.raise_concerns
      logic.process
    end

    it 'is issued to a member of the organization that owns the domain' do
      expect(request(owner, held.display_domain)).to include(token: 'tok')
      expect(request(owner, held.display_domain.upcase)).to include(token: 'tok')
    end

    it 'answers for the install when the caller is not a member' do
      expect { request(outsider, held.display_domain) }.to raise_error(OT::FormError, /DNS widget not available/)
    end

    it 'answers for the install for an unknown name' do
      expect { request(owner, "unknown-#{suffix}.example.com") }.to raise_error(OT::FormError, /DNS widget not available/)
    end
  end

  # ADR-015: the endpoint is not tied to a strategy. It answers yes for any
  # domain that is authorized to be served and ready.
  describe 'the ACME permission answer' do
    let(:org) { create_org('acme') }

    def ready_domain(label, strategy:, verified:)
      domain                    = create_domain(org, label)
      domain.ownership_verified = verified
      domain.resolving          = true
      domain.save
      apply(domain, strategy, allow_unconfirmed: true) if strategy
      domain
    end

    def allowed?(domain)
      Internal::ACME::Application.domain_allowed?(domain.display_domain)
    end

    %w[approximated caddy_on_demand].each do |install|
      [nil, 'approximated', 'caddy_on_demand'].each do |strategy|
        it "is yes exactly when ownership is verified (install #{install}, domain #{strategy.inspect})" do
          verified   = ready_domain("v#{strategy.to_s[0]}", strategy: strategy, verified: true)
          unverified = ready_domain("u#{strategy.to_s[0]}", strategy: strategy, verified: false)
          configure_install(install)

          expect(allowed?(verified)).to be(true)
          expect(allowed?(unverified)).to be(false)
        end
      end
    end
  end
end
