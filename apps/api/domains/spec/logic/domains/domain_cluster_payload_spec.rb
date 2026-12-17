# apps/api/domains/spec/logic/domains/domain_cluster_payload_spec.rb
#
# frozen_string_literal: true

# The `details.cluster` object of a one-domain response names the strategy in
# effect for that domain (ADR-015): the customer and Colonel pages read the
# DNS target and the verification steps from it. The list response keeps one
# install-level cluster, and each row carries its own strategy.
#
# Allocated logic instances and unsaved records: no session or datastore.

require_relative File.join(Onetime::HOME, 'spec', 'spec_helper')
require_relative '../../../../../../apps/api/domains/application'
require_relative '../../../../../../apps/api/colonel/application'

RSpec.describe 'details.cluster for a domain with its own validation strategy' do
  let(:features) { Onetime::DomainValidation::Features }
  let(:cust) { instance_double(Onetime::Customer, objid: 'cust123') }

  before { features.configure(strategy_name: 'approximated', proxy_ip: '203.0.113.10', proxy_host: 'proxy.example.net') }
  after { features.reset! }

  def record(strategy)
    domain                     = Onetime::CustomDomain.new(display_domain: 'secrets.example.com', org_id: 'org-cluster-spec')
    domain.validation_strategy = strategy
    domain
  end

  def logic(klass, ivars)
    instance = klass.allocate
    ivars.each { |name, value| instance.instance_variable_set(name, value) }
    instance
  end

  moved_cluster = { type: 'caddy_on_demand', validation_strategy: 'caddy_on_demand', proxy_ip: '203.0.113.10' }
  plain_cluster = { type: 'approximated', validation_strategy: 'approximated', proxy_host: 'proxy.example.net' }

  describe DomainsAPI::Logic::Domains::GetDomain do
    def payload(domain)
      logic(described_class, :@cust => cust, :@custom_domain => domain).success_data
    end

    it 'names the strategy in effect for the domain' do
      data = payload(record('caddy_on_demand'))

      expect(data[:details][:cluster]).to include(moved_cluster)
      expect(data[:record]).to include(validation_strategy: 'caddy_on_demand', validation_strategy_overridden: true)
    end

    it 'names the install strategy for a domain with none of its own' do
      data = payload(record(nil))

      expect(data[:details][:cluster]).to include(plain_cluster)
      expect(data[:record]).to include(validation_strategy: 'approximated', validation_strategy_overridden: false)
      expect(data[:details]).not_to have_key(:certificate_obtained_since_probe)
    end

    it 'includes the interim issuance signal for Caddy domains' do
      domain = record('caddy_on_demand')
      allow(domain).to receive(:certificate_obtained_since_probe?).and_return(true)

      expect(payload(domain)[:details]).to include(certificate_obtained_since_probe: true)
    end

    it 'reports a passing TXT check independently of the most recent TLS status' do
      domain                       = record('caddy_on_demand')
      domain.ownership_verified    = true
      domain.verified_confirmed_at = 1_765_692_010
      domain.vhost_fetch_failed_at = 1_765_692_011

      expect(payload(domain)[:details]).to include(txt_ownership_confirmed_at: 1_765_692_010)
    end

    it 'keeps historical TXT confirmation out of the payload when verification comes from an override' do
      domain                       = record('caddy_on_demand')
      domain.ownership_verified    = true
      domain.verified_by_override  = true
      domain.verified_confirmed_at = 1_765_692_010

      expect(payload(domain)[:details]).to include(txt_ownership_confirmed_at: nil)
    end
  end

  describe DomainsAPI::Logic::Domains::AddDomain do
    def payload(domain)
      instance = logic(described_class, :@cust => cust, :@custom_domain => domain)
      allow(instance).to receive_messages(target_organization: double(safe_dump: {}), domain_context: nil)
      instance.success_data
    end

    it 'names the strategy in effect for the domain' do
      expect(payload(record('caddy_on_demand'))[:details][:cluster]).to include(moved_cluster)
      expect(payload(record(nil))[:details][:cluster]).to include(plain_cluster)
    end
  end

  describe ColonelAPI::Logic::Colonel::GetCustomDomain do
    def details(domain)
      instance = logic(described_class, {})
      allow(instance).to receive(:custom_domain).and_return(domain)
      instance.send(:domain_details)
    end

    it 'names the strategy in effect for the domain' do
      expect(details(record('caddy_on_demand'))[:cluster]).to include(moved_cluster)
      expect(details(record(nil))[:cluster]).to include(plain_cluster)
    end
  end

  describe ColonelAPI::Logic::Colonel::CreateCustomDomain do
    def details(domain)
      instance = logic(described_class, {})
      allow(instance).to receive_messages(custom_domain: domain, result: nil)
      instance.send(:domain_details)
    end

    it 'names the strategy in effect for the domain' do
      expect(details(record('caddy_on_demand'))[:cluster]).to include(moved_cluster)
      expect(details(record(nil))[:cluster]).to include(plain_cluster)
    end
  end

  describe DomainsAPI::Logic::Domains::ListDomains do
    it 'keeps one install-level cluster while each row carries its own strategy' do
      moved    = record('caddy_on_demand')
      instance = logic(described_class, :@cust => cust, :@custom_domains => [moved, record(nil)].map(&:safe_dump))
      allow(instance).to receive(:target_organization).and_return(double(safe_dump: {}))
      data     = instance.success_data

      expect(data[:details][:cluster]).to include(plain_cluster)
      expect(data[:records].map { |row| row[:validation_strategy] }).to eq(%w[caddy_on_demand approximated])
    end
  end
end
