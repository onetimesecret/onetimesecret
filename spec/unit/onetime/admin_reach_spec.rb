# spec/unit/onetime/admin_reach_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'onetime/middleware/admin_network_isolation'

# The colonel role has authority outside /colonel and /api/colonel too. It is
# in force only on a request that the admin gates would admit to those
# surfaces. The full stack is covered by
# spec/integration/all/colonel_role_reach_spec.rb.
RSpec.describe Onetime::AdminReach do
  let(:policy_class) do
    Class.new do
      include Onetime::Application::AuthorizationPolicies
      attr_reader :cust

      def initialize(cust)
        @cust = cust
      end
    end
  end

  def account(role)
    cust             = Onetime::Customer.new(email: "reach-#{SecureRandom.hex(4)}@example.com")
    cust.role        = role
    cust.verified    = true
    cust.verified_by = 'email'
    cust
  end

  describe '.without_system_roles' do
    it 'takes the roles out of force for the block only' do
      expect(described_class.system_roles_in_force?).to be(true)

      inside = described_class.without_system_roles(:network_not_allowed) do
        [described_class.system_roles_in_force?, described_class.refusal]
      end

      expect(inside).to eq([false, :network_not_allowed])
      expect(described_class.system_roles_in_force?).to be(true)
    end

    it 'puts the roles back when the block raises' do
      expect { described_class.without_system_roles(:no_host) { raise 'boom' } }.to raise_error('boom')
      expect(described_class.refusal).to be_nil
    end
  end

  describe 'AuthorizationPolicies#has_system_role?' do
    { 'colonel' => :colonel, 'admin' => :admin, 'staff' => :staff }.each do |stored, asked|
      it "refuses #{stored} while the roles are not in force" do
        policy = policy_class.new(account(stored))

        expect(policy.has_system_role?(asked)).to be(true)
        described_class.without_system_roles(:host_not_allowed) do
          expect(policy.has_system_role?(asked)).to be(false)
        end
      end
    end

    it 'names the account and the reason once in the log' do
      allow(OT).to receive(:info)
      cust   = account('colonel')
      policy = policy_class.new(cust)

      described_class.without_system_roles(:network_not_allowed) { 2.times { policy.has_system_role?(:colonel) } }

      expect(OT).to have_received(:info).once.with(
        a_string_including('role not in force'), actor: cust.extid, role: 'colonel', reason: :network_not_allowed
      )
    end

    it 'names the admin session as the cause when the sign-in is too old' do
      allow(OT).to receive(:info)
      cust = account('colonel')

      described_class.with_expired_session do
        expect(policy_class.new(cust).has_system_role?(:colonel)).to be(false)
      end

      expect(OT).to have_received(:info).once.with(
        a_string_including('past its absolute timeout'), actor: cust.extid, role: 'colonel', reason: :admin_session_expired
      )
    end

    it 'logs nothing for an account without the role' do
      allow(OT).to receive(:info)
      described_class.without_system_roles(:network_not_allowed) do
        expect(policy_class.new(account('customer')).has_system_role?(:colonel)).to be(false)
      end

      expect(OT).not_to have_received(:info)
    end
  end

  describe 'AuthorizationPolicies#require_current_admin_session!' do
    def check(role)
      policy_class.new(role && account(role)).require_current_admin_session!
    end

    it 'refuses a colonel past the admin session, from every host and network', :aggregate_failures do
      described_class.with_expired_session do
        expect { check('colonel') }.to raise_error(Onetime::Forbidden, /admin session/)
        described_class.without_system_roles(:host_not_allowed) do
          expect { check('colonel') }.to raise_error(Onetime::Forbidden, /admin session/)
        end
      end
    end

    # Only a colonel has an admin session, and the console to restore it in.
    it 'lets every other account, a visitor and any other request pass', :aggregate_failures do
      described_class.with_expired_session do
        ['customer', 'staff', 'admin', nil].each { |role| expect { check(role) }.not_to raise_error }
      end
      expect { check('colonel') }.not_to raise_error
      described_class.without_system_roles(:network_not_allowed) { expect { check('colonel') }.not_to raise_error }
    end
  end

  describe 'Middleware::AdminNetworkIsolation on a route outside the admin surfaces' do
    let(:seen) { [] }
    let(:downstream) do
      lambda do |_env|
        seen << described_class.refusal
        [200, {}, ['served']]
      end
    end

    def isolation(hosts: ['*'], cidrs: [])
      allow(OT.conf).to receive(:get).and_call_original
      allow(OT.conf).to receive(:get).with(%w[site admin allowed_hosts], nil).and_return(hosts)
      allow(OT.conf).to receive(:get).with(%w[site admin allowed_cidrs], nil).and_return(cidrs)
      Onetime::Middleware::AdminNetworkIsolation.new(downstream)
    end

    def tenant_env(host: 'admin.example.com', ip: '10.0.0.5', **extra)
      {
        'REQUEST_METHOD' => 'GET', 'SCRIPT_NAME' => '/api/organizations', 'PATH_INFO' => '/on123',
        'HTTP_HOST' => host, 'REMOTE_ADDR' => ip, 'otto.client_ip' => ip,
        Rack::DetectHost.result_field_name => host
      }.merge(extra)
    end

    def reason_for(middleware, env)
      expect(middleware.call(env).first).to eq(200)
      seen.last
    end

    it 'records nothing while neither gate is active' do
      expect(reason_for(isolation, tenant_env(ip: '203.0.113.9'))).to be_nil
    end

    it 'serves a request from outside the CIDR list with the roles not in force' do
      middleware = isolation(cidrs: ['10.0.0.0/8'])

      expect(reason_for(middleware, tenant_env)).to be_nil
      expect(reason_for(middleware, tenant_env(ip: '203.0.113.9'))).to eq(:network_not_allowed)
      expect(described_class.refusal).to be_nil
    end

    it 'judges the unmasked address through the matcher' do
      middleware = isolation(cidrs: ['10.0.0.5/32'])
      env        = tenant_env(ip: '10.0.0.0', 'otto.ip_match' => ->(ranges) { ranges.any? { it.include?(IPAddr.new('10.0.0.5')) } })

      expect(reason_for(middleware, env)).to be_nil
    end

    it 'applies the host gate, with the same rules as the admin surfaces' do
      middleware = isolation(hosts: ['admin.example.com'])

      expect(reason_for(middleware, tenant_env)).to be_nil
      expect(reason_for(middleware, tenant_env(host: 'tenant.example.org'))).to eq(:host_not_allowed)
      expect(reason_for(middleware, tenant_env(host: nil))).to eq(:no_host)
      expect(
        reason_for(middleware, tenant_env('HTTP_HOST' => 'tenant.example.org', 'HTTP_X_FORWARDED_HOST' => 'admin.example.com')),
      ).to eq(:untrusted_forwarded_host)
    end

    it 'takes the roles out of force for a list with no usable entry' do
      expect(reason_for(isolation(cidrs: ['not-a-range']), tenant_env)).to eq(:network_not_allowed)
    end

    it 'serves the request with the roles not in force when the gates cannot be judged' do
      env = tenant_env('otto.ip_match' => ->(_ranges) { raise 'matcher failed' })

      expect(reason_for(isolation(cidrs: ['10.0.0.0/8']), env)).to eq(:undetermined)
    end
  end
end
