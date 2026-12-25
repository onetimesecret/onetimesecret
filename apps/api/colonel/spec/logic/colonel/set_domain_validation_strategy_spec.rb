# apps/api/colonel/spec/logic/colonel/set_domain_validation_strategy_spec.rb
#
# frozen_string_literal: true
#
# SetDomainValidationStrategy: the colonel adapter over
# Operations::Domains::SetValidationStrategy (ADR-015). Covered: the role
# gate, the not-found path, the dry-run default (no confirmation, no write),
# the confirmation on apply, set and clear, and that the op's refusals come
# back as data.
#
# Runs the REAL op against a stand-in domain (no datastore): the op's rules
# are what the screen previews, so stubbing it would test nothing. Audit
# sinks are stubbed.

require_relative File.join(Onetime::HOME, 'spec', 'spec_helper')
require 'colonel/logic'

RSpec.describe ColonelAPI::Logic::Colonel::SetDomainValidationStrategy do
  let(:features) { Onetime::DomainValidation::Features }
  let(:install) { 'approximated' }
  let(:recent_pass) { Time.now.to_i - 3600 }

  let(:colonel) do
    instance_double(Onetime::Customer,
      objid: 'cust_colonel', extid: 'ur_colonel', role: 'colonel',
      account_verified?: true, mailbox_verified?: true, anonymous?: false)
  end

  let(:customer) do
    instance_double(Onetime::Customer,
      objid: 'cust_plain', extid: 'ur_plain', role: 'customer',
      account_verified?: true, mailbox_verified?: true, anonymous?: false)
  end

  # `confirm_token` is where the colonel session auth strategy puts the
  # percent-decoded X-OTS-Confirm header — never params.
  def strategy_result_for(confirm_token = nil, user: colonel)
    double('StrategyResult', session: {}, user: user,
      auth_method: 'sessionauth', metadata: { confirm_token: confirm_token })
  end

  # Mutable stand-in for Onetime::CustomDomain carrying what the op and the
  # detail read-out touch, so a write (or its absence) is directly visible.
  let(:domain_class) do
    Class.new do
      attr_accessor :validation_strategy, :ownership_verified, :verified_by_override,
        :verified_confirmed_at, :verified_unconfirmed_since, :resolving, :updated,
        :vhost, :vhost_fetch_failed_at
      attr_reader :saved_fields

      def initialize(**attrs)
        @saved_fields = []
        attrs.each { |name, value| public_send(:"#{name}=", value) }
      end

      def save_fields(*names)
        @saved_fields << names
        true
      end

      def domainid = 'cd_internal'
      def extid = 'cd_target'
      def display_domain = 'secrets.example.com'
      def org_id = 'org_internal'
      def primary_organization = nil
      def safe_dump = { extid: extid, display_domain: display_domain }
      def verification_state = ownership_verified && resolving ? :verified : :pending
      def ready? = verification_state == :verified
      def certificate_issuance_failure(detail: false) = nil
      def txt_pass_recorded? = verified_confirmed_at.to_i.positive?
      def parse_vhost = vhost || {}
      def certificate_obtained_since_probe? = false
    end
  end

  def domain(stored: nil, verified: true, override: false, confirmed: recent_pass)
    domain_class.new(
      validation_strategy: stored,
      ownership_verified: verified,
      verified_by_override: override,
      verified_confirmed_at: confirmed,
      resolving: true,
      vhost: { 'status' => 'ACTIVE_SSL', 'status_message' => 'Serving' },
    )
  end

  let(:custom_domain) { domain }

  def logic_for(params = {}, confirm_token: nil, user: colonel)
    described_class.new(strategy_result_for(confirm_token, user: user), { 'extid' => 'cd_target' }.merge(params))
  end

  def run(params = {}, confirm_token: nil)
    logic = logic_for(params, confirm_token: confirm_token)
    logic.raise_concerns
    logic.process
  end

  def apply(params = {})
    run({ 'dry_run' => 'false' }.merge(params), confirm_token: 'secrets.example.com')
  end

  before do
    features.configure(strategy_name: install)

    allow(OT).to receive(:info)
    allow(OT).to receive(:ld)
    allow(OT).to receive(:li)
    allow(Onetime::CustomDomain).to receive(:find_by_extid).and_return(custom_domain)
    allow(Onetime::CustomDomain).to receive(:load).and_return(nil)
    allow(Onetime::ColonelAuditEvent).to receive(:record).and_return({})
    allow(Onetime::ColonelAuditEvent).to receive(:record_access).and_return({})
  end

  after { features.reset! }

  it 'is a tier-2 (confirmation only) verb' do
    expect(ColonelAPI::DestructiveActions.tier2?(described_class)).to be true
  end

  describe 'access' do
    it 'refuses a caller without the colonel role' do
      logic = logic_for({ 'strategy' => 'caddy_on_demand' }, user: customer)

      expect { logic.raise_concerns }.to raise_error(Onetime::Forbidden)
      expect(custom_domain.saved_fields).to be_empty
    end

    it 'answers not found for an unknown domain' do
      allow(Onetime::CustomDomain).to receive(:find_by_extid).and_return(nil)

      expect { logic_for({ 'strategy' => 'caddy_on_demand' }).raise_concerns }
        .to raise_error(Onetime::RecordNotFound)
    end

    it 'requires a domain id' do
      expect { described_class.new(strategy_result_for, { 'extid' => '' }) }
        .to raise_error(Onetime::FormError, /Domain ID is required/)
    end
  end

  # A request that leaves the parameter out, or misspells it, must not read
  # as "clear the domain's strategy": with a valid confirmation that would
  # move the domain back to the install strategy.
  describe 'the strategy parameter' do
    let(:custom_domain) { domain(stored: 'caddy_on_demand') }

    it 'is required on a dry run' do
      expect { logic_for }.to raise_error(Onetime::FormError, /strategy is required/i)
    end

    it 'is required when applying, and nothing is written', :aggregate_failures do
      expect { logic_for({ 'dry_run' => 'false' }, confirm_token: 'secrets.example.com') }
        .to raise_error(Onetime::FormError, /strategy is required/i)
      expect(custom_domain.validation_strategy).to eq('caddy_on_demand')
      expect(custom_domain.saved_fields).to be_empty
    end

    it 'is not satisfied by a misspelled name', :aggregate_failures do
      params = { 'stratgy' => 'caddy_on_demand', 'dry_run' => 'false' }

      expect { logic_for(params, confirm_token: 'secrets.example.com') }
        .to raise_error(Onetime::FormError) { |error| expect(error.field).to eq(:strategy) }
      expect(custom_domain.saved_fields).to be_empty
    end
  end

  describe 'dry run (the default)' do
    it 'needs no confirmation and writes nothing' do
      data = run({ 'strategy' => 'caddy_on_demand' })

      expect(data[:details]).to include(
        status: 'planned',
        refused: false,
        previous: nil,
        requested: 'caddy_on_demand',
        effective_before: 'approximated',
        effective_after: 'caddy_on_demand',
        install_strategy: 'approximated',
        dry_run: true,
      )
      expect(custom_domain.validation_strategy).to be_nil
      expect(custom_domain.saved_fields).to be_empty
      # The op's preview observation, on the access trail only (#4337).
      expect(Onetime::ColonelAuditEvent).to have_received(:record_access).once
      expect(Onetime::ColonelAuditEvent).not_to have_received(:record)
    end

    it 'treats an explicit dry_run=true like the default' do
      data = run({ 'strategy' => 'caddy', 'dry_run' => 'true' })

      expect(data[:details]).to include(status: 'planned', requested: 'caddy_on_demand', dry_run: true)
      expect(custom_domain.saved_fields).to be_empty
    end

    it 'answers with the current record and validation read-out' do
      data = run({ 'strategy' => 'caddy_on_demand' })

      expect(data[:record]).to include(domain_id: 'cd_internal', extid: 'cd_target')
      expect(data[:details][:validation][:strategy]).to include(effective: 'approximated', source: 'install')
      expect(data[:details][:cluster]).to include(validation_strategy: 'approximated')
    end
  end

  describe 'confirmation' do
    let(:expected_confirm_token) { 'secrets.example.com' }

    def confirmed_logic_for(confirm_token)
      logic_for({ 'strategy' => 'caddy_on_demand', 'dry_run' => 'false' }, confirm_token: confirm_token)
    end

    it_behaves_like 'a confirmed colonel action'

    it 'does not accept the extid the URL already carried' do
      expect { confirmed_logic_for('cd_target').raise_concerns }
        .to raise_error(Onetime::ConfirmationRequired)
    end
  end

  describe 'applying' do
    it 'sets the strategy, audits once and reports the change' do
      data = apply('strategy' => 'caddy_on_demand')

      expect(data[:details]).to include(
        status: 'changed', refused: false, dry_run: false,
        effective_before: 'approximated', effective_after: 'caddy_on_demand'
      )
      expect(custom_domain.validation_strategy).to eq('caddy_on_demand')
      expect(custom_domain.saved_fields).to eq([[:validation_strategy, :updated]])
      expect(Onetime::ColonelAuditEvent).to have_received(:record).once.with(
        actor: 'ur_colonel',
        verb: 'domain.validation_strategy.set',
        target: 'cd_target',
        result: :success,
        detail: {
          previous: '',
          requested: 'caddy_on_demand',
          effective_before: 'approximated',
          effective_after: 'caddy_on_demand',
        },
      )
    end

    it 'reads the record back and reports the strategy now in effect' do
      data = apply('strategy' => 'caddy_on_demand')

      expect(Onetime::CustomDomain).to have_received(:find_by_extid).twice
      expect(data[:details][:validation][:strategy]).to include(
        effective: 'caddy_on_demand', source: 'domain', override: 'caddy_on_demand'
      )
      expect(data[:details][:cluster]).to include(validation_strategy: 'caddy_on_demand')
    end

    context 'when clearing the domain strategy' do
      let(:custom_domain) { domain(stored: 'caddy_on_demand') }

      # The parameter is present each time: null and blank are the clear.
      [nil, '', '   '].each do |blank|
        it "returns the domain to the install strategy for #{blank.inspect}" do
          data = apply('strategy' => blank)

          expect(data[:details]).to include(
            status: 'changed', previous: 'caddy_on_demand', requested: nil,
            effective_before: 'caddy_on_demand', effective_after: 'approximated'
          )
          expect(custom_domain.validation_strategy).to be_nil
          expect(data[:details][:validation][:strategy]).to include(source: 'install', override: nil)
        end
      end
    end

    it 'reports unchanged when the domain already has the strategy' do
      held = domain(stored: 'caddy_on_demand')
      allow(Onetime::CustomDomain).to receive(:find_by_extid).and_return(held)

      data = apply('strategy' => 'caddy_on_demand')

      expect(data[:details]).to include(status: 'unchanged', refused: false)
      expect(held.saved_fields).to be_empty
    end
  end

  describe 'refusals come back as data' do
    it 'passes invalid_strategy through for passthrough' do
      data = apply('strategy' => 'passthrough')

      expect(data[:details]).to include(status: 'invalid_strategy', refused: true, requested: nil)
      expect(custom_domain.saved_fields).to be_empty
    end

    it 'passes invalid_strategy through for an unknown name on a dry run' do
      data = run({ 'strategy' => 'bogus' })

      expect(data[:details]).to include(status: 'invalid_strategy', refused: true, dry_run: true)
    end

    context 'when the install strategy is passthrough' do
      let(:install) { 'passthrough' }

      it 'passes install_passthrough through and writes nothing' do
        data = apply('strategy' => 'caddy_on_demand')

        expect(data[:details]).to include(status: 'install_passthrough', refused: true)
        expect(custom_domain.saved_fields).to be_empty
        expect(data[:details][:validation][:strategy]).to include(install_allows_override: false)
      end
    end

    context 'when the domain is verified with no TXT pass on record' do
      let(:custom_domain) { domain(confirmed: nil) }

      it 'passes unconfirmed through for a move onto caddy_on_demand' do
        data = run({ 'strategy' => 'caddy_on_demand' })

        expect(data[:details]).to include(status: 'unconfirmed', refused: true)
      end

      it 'plans the move when allow_unconfirmed is set' do
        data = run({ 'strategy' => 'caddy_on_demand', 'allow_unconfirmed' => 'true' })

        expect(data[:details]).to include(status: 'planned', refused: false)
      end

      it 'applies the move when allow_unconfirmed is set' do
        data = apply('strategy' => 'caddy_on_demand', 'allow_unconfirmed' => 'true')

        expect(data[:details]).to include(status: 'changed')
        expect(custom_domain.validation_strategy).to eq('caddy_on_demand')
      end
    end
  end
end
