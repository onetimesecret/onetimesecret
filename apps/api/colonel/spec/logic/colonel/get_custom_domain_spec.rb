# apps/api/colonel/spec/logic/colonel/get_custom_domain_spec.rb
#
# frozen_string_literal: true
#
# GetCustomDomain: the colonel detail read. Covered here: the role gate and
# the details.validation read-out (DomainDetailPresenter), which reports the
# strategy in effect for the domain and where each validation step stands.
# A stand-in domain keeps it free of datastore I/O.

require_relative File.join(Onetime::HOME, 'spec', 'spec_helper')
require 'colonel/logic'

RSpec.describe ColonelAPI::Logic::Colonel::GetCustomDomain do
  let(:features) { Onetime::DomainValidation::Features }
  let(:install) { 'approximated' }
  let(:pass_at) { 1_700_000_000 }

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

  def strategy_result_for(user)
    double('StrategyResult', session: {}, user: user, auth_method: 'sessionauth', metadata: {})
  end

  let(:domain_class) do
    Class.new do
      attr_accessor :validation_strategy, :ownership_verified, :verified_by_override,
        :verified_confirmed_at, :verified_unconfirmed_since, :resolving,
        :vhost, :vhost_fetch_failed_at, :obtained_since_probe

      def initialize(**attrs)
        attrs.each { |name, value| public_send(:"#{name}=", value) }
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
      def certificate_obtained_since_probe? = obtained_since_probe == true
    end
  end

  def domain(**overrides)
    domain_class.new(
      validation_strategy: nil,
      ownership_verified: true,
      verified_by_override: false,
      verified_confirmed_at: pass_at,
      verified_unconfirmed_since: nil,
      resolving: true,
      vhost: { 'status' => 'ACTIVE_SSL', 'status_message' => 'Serving over SSL' },
      vhost_fetch_failed_at: nil,
      obtained_since_probe: true,
      **overrides,
    )
  end

  let(:custom_domain) { domain }

  def read(user: colonel)
    logic = described_class.new(strategy_result_for(user), { 'extid' => 'cd_target' })
    logic.raise_concerns
    logic.process
  end

  def validation
    read[:details][:validation]
  end

  before do
    features.configure(strategy_name: install)
    allow(Onetime::CustomDomain).to receive(:find_by_extid).and_return(custom_domain)
    allow(Onetime::CustomDomain).to receive(:load).and_return(nil)
    allow(Onetime::ColonelAuditEvent).to receive(:record)
  end

  after { features.reset! }

  it 'refuses a caller without the colonel role' do
    expect { read(user: customer) }.to raise_error(Onetime::Forbidden)
  end

  it 'answers not found for an unknown domain' do
    allow(Onetime::CustomDomain).to receive(:find_by_extid).and_return(nil)

    expect { read }.to raise_error(Onetime::RecordNotFound)
  end

  it 'returns the record, the cluster and the validation read-out, writing no audit event' do
    data = read

    expect(data[:record]).to include(domain_id: 'cd_internal', verification_state: 'verified', ready: true)
    expect(data[:details].keys).to contain_exactly(:cluster, :validation)
    expect(Onetime::ColonelAuditEvent).not_to have_received(:record)
  end

  describe 'validation.strategy' do
    it 'names the install strategy when the domain has none of its own' do
      expect(validation[:strategy]).to eq(
        effective: 'approximated',
        source: 'install',
        override: nil,
        stored: nil,
        stored_ignored: false,
        install: 'approximated',
        install_allows_override: true,
        choices: %w[approximated caddy_on_demand],
      )
    end

    context 'with an override on the domain' do
      let(:custom_domain) { domain(validation_strategy: 'caddy') }

      it 'names the override, in canonical form, as the strategy in effect' do
        expect(validation[:strategy]).to include(
          effective: 'caddy_on_demand', source: 'domain', override: 'caddy_on_demand',
          stored: 'caddy', stored_ignored: false
        )
      end
    end

    context 'with a stored value that is not an overridable strategy' do
      let(:custom_domain) { domain(validation_strategy: 'passthrough') }

      it 'flags the stored value as ignored' do
        expect(validation[:strategy]).to include(
          effective: 'approximated', source: 'install', stored: 'passthrough', stored_ignored: true
        )
      end
    end

    context 'on a passthrough install' do
      let(:install) { 'passthrough' }
      let(:custom_domain) { domain(validation_strategy: 'caddy_on_demand') }

      it 'ignores the stored override and says the install allows none' do
        expect(validation[:strategy]).to include(
          effective: 'passthrough', source: 'install', override: nil,
          stored_ignored: true, install_allows_override: false
        )
      end
    end
  end

  describe 'validation.ownership' do
    it 'reports the last TXT pass as epoch seconds' do
      expect(validation[:ownership]).to eq(
        verified: true, by_override: false, txt_pass_at: pass_at, unconfirmed_since: nil
      )
    end

    context 'when verified by an operator override with no TXT pass' do
      let(:custom_domain) { domain(verified_by_override: true, verified_confirmed_at: nil) }

      it 'says so and leaves txt_pass_at empty' do
        expect(validation[:ownership]).to eq(
          verified: true, by_override: true, txt_pass_at: nil, unconfirmed_since: nil
        )
      end
    end

    context 'when TXT checks have been inconclusive since the last pass' do
      let(:custom_domain) { domain(verified_unconfirmed_since: '1700000500') }

      it 'reports when the run of inconclusive checks started, as an integer' do
        expect(validation[:ownership]).to eq(
          verified: true, by_override: false, txt_pass_at: pass_at, unconfirmed_since: 1_700_000_500
        )
      end
    end
  end

  describe 'validation.routing' do
    it 'shows the edge status and names Approximated as its source' do
      expect(validation[:routing]).to eq(
        resolving: true,
        vhost_status: 'ACTIVE_SSL',
        vhost_status_message: 'Serving over SSL',
        vhost_source: 'approximated',
        vhost_fetch_failed_at: nil,
      )
    end

    context 'when the last edge status fetch failed' do
      let(:custom_domain) { domain(vhost_fetch_failed_at: '1700000900') }

      it 'reports the failure time as an integer' do
        expect(validation[:routing][:vhost_fetch_failed_at]).to eq(1_700_000_900)
      end
    end

    context 'under caddy_on_demand with a status from its own TLS probe' do
      let(:custom_domain) do
        domain(
          validation_strategy: 'caddy_on_demand',
          resolving: false,
          vhost: { 'status' => 'DNS_INCORRECT', 'status_message' => 'Points elsewhere', 'source' => 'tls_probe' },
        )
      end

      it 'shows the probe status and names caddy_on_demand as its source' do
        expect(validation[:routing]).to include(
          resolving: false,
          vhost_status: 'DNS_INCORRECT',
          vhost_status_message: 'Points elsewhere',
          vhost_source: 'caddy_on_demand',
        )
      end
    end

    context 'under caddy_on_demand with a status left over from approximated' do
      let(:custom_domain) { domain(validation_strategy: 'caddy_on_demand') }

      it 'keeps the status and names approximated as its source' do
        expect(validation[:routing]).to include(vhost_status: 'ACTIVE_SSL', vhost_source: 'approximated')
      end
    end

    context 'under approximated with a status left by the caddy_on_demand probe' do
      let(:custom_domain) do
        domain(vhost: { 'status' => 'ACTIVE_SSL', 'source' => 'tls_probe' })
      end

      it 'names caddy_on_demand as its source' do
        expect(validation[:routing]).to include(vhost_status: 'ACTIVE_SSL', vhost_source: 'caddy_on_demand')
      end
    end

    context 'with no edge status stored' do
      let(:custom_domain) { domain(vhost: nil) }

      it 'reports no status and no source' do
        expect(validation[:routing]).to include(vhost_status: nil, vhost_status_message: nil, vhost_source: nil)
      end
    end
  end

  describe 'validation.certificate' do
    it 'reports no certificate-since-probe signal outside caddy_on_demand' do
      expect(validation[:certificate]).to eq(ready: true, has_ssl: nil, certificate_obtained_since_probe: nil)
    end

    context 'under caddy_on_demand' do
      let(:custom_domain) { domain(validation_strategy: 'caddy_on_demand') }

      it 'reports whether a certificate was issued since the last status check' do
        expect(validation[:certificate]).to eq(ready: true, has_ssl: nil, certificate_obtained_since_probe: true)
      end
    end

    # ready is the domain's lifecycle state (ownership accepted and
    # resolving). Whether a certificate was seen is has_ssl, from the stored
    # edge status, and the two can differ.
    context 'when the last check saw no certificate on a ready domain' do
      let(:custom_domain) do
        domain(vhost: { 'status' => 'PENDING_SSL', 'has_ssl' => false, 'source' => 'tls_probe' })
      end

      it 'reports has_ssl false beside ready true' do
        expect(validation[:certificate]).to include(ready: true, has_ssl: false)
      end
    end

    context 'when the last check saw a certificate' do
      let(:custom_domain) { domain(vhost: { 'status' => 'ACTIVE_SSL', 'has_ssl' => true }) }

      it 'reports has_ssl true' do
        expect(validation[:certificate]).to include(has_ssl: true)
      end
    end

    context 'with no edge status stored' do
      let(:custom_domain) { domain(vhost: nil) }

      it 'reports has_ssl as not observed' do
        expect(validation[:certificate]).to include(ready: true, has_ssl: nil)
      end
    end

    context 'with a stored has_ssl that is not a boolean' do
      let(:custom_domain) { domain(vhost: { 'status' => 'ACTIVE_SSL', 'has_ssl' => 'true' }) }

      it 'reports has_ssl as not observed' do
        expect(validation[:certificate]).to include(has_ssl: nil)
      end
    end
  end
end
