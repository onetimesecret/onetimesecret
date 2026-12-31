# spec/unit/onetime/middleware/admin_session_reach_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'onetime/middleware/admin_session_reach'

# The absolute bound of an admin session, applied to the authority of the
# system roles outside the admin surfaces. The full stack is covered by
# spec/integration/all/colonel_session_lifetime_spec.rb.
RSpec.describe Onetime::Middleware::AdminSessionReach do
  let(:seen) { [] }
  let(:downstream) do
    lambda do |_env|
      seen << Onetime::AdminReach.refusal
      [200, {}, ['served']]
    end
  end
  let(:middleware) { described_class.new(downstream) }
  let(:bounds) { { 'enabled' => true, 'absolute_timeout' => 43_200, 'idle_timeout' => 3_600 } }
  let(:past) { { 'authenticated_at' => Familia.now.to_i - 43_260 } }

  around do |example|
    original                            = OT.conf.get('site.admin.session')
    OT.conf.get('site.admin')['session'] = bounds
    example.run
  ensure
    OT.conf.get('site.admin')['session'] = original
  end

  def refusal_for(session, script: '/api/organizations', path: '/on123')
    middleware.call('SCRIPT_NAME' => script, 'PATH_INFO' => path, 'rack.session' => session)
    seen.last
  end

  it 'serves a sign-in past the bound with the system roles not in force', :aggregate_failures do
    expect(refusal_for(past)).to eq(:admin_session_expired)
    expect(Onetime::AdminReach.refusal).to be_nil
  end

  it 'records nothing within the bound' do
    expect(refusal_for({ 'authenticated_at' => Familia.now.to_i - 43_140 })).to be_nil
  end

  it 'records nothing without a session or a sign-in time', :aggregate_failures do
    expect(refusal_for(nil)).to be_nil
    expect(refusal_for({})).to be_nil
  end

  it 'reads the configured bound', :aggregate_failures do
    bounds['absolute_timeout'] = '60'
    expect(refusal_for({ 'authenticated_at' => Familia.now.to_i - 90 })).to eq(:admin_session_expired)

    bounds['absolute_timeout'] = 0
    expect(refusal_for(past)).to be_nil

    bounds.merge!('absolute_timeout' => 60, 'enabled' => false)
    expect(refusal_for(past)).to be_nil
  end

  it 'leaves the admin surfaces to their own checks', :aggregate_failures do
    expect(refusal_for(past, script: '', path: '/colonel')).to be_nil
    expect(refusal_for(past, script: '', path: '/colonel/customers')).to be_nil
    expect(refusal_for(past, script: '/api/colonel', path: '/reauthenticate')).to be_nil
  end

  it 'exempts no path that only resembles an admin surface', :aggregate_failures do
    expect(refusal_for(past, script: '', path: '/colonels')).to eq(:admin_session_expired)
    expect(refusal_for(past, script: '', path: '/colonel/../account')).to eq(:admin_session_expired)
    expect(refusal_for(past, script: '', path: '/colonel/%2e%2e/account')).to eq(:admin_session_expired)
    expect(refusal_for(past, script: '', path: "/colonel/#{'a' * 5_000}")).to eq(:admin_session_expired)
  end

  # The age has to be seen from a refused host too: a credential made there
  # would work on every other one.
  it 'records the age beside the reason of a host or network gate', :aggregate_failures do
    expired    = nil
    middleware = described_class.new(->(_env) { expired = Onetime::AdminReach.session_expired? })
    env        = { 'SCRIPT_NAME' => '/api/account', 'PATH_INFO' => '/apitoken', 'rack.session' => past }

    Onetime::AdminReach.without_system_roles(:host_not_allowed) do
      expect(refusal_for(past)).to eq(:host_not_allowed)
      middleware.call(env)
    end

    expect(expired).to be(true)
    expect(Onetime::AdminReach.session_expired?).to be(false)
  end
end
