# spec/unit/onetime/security/login_source_rate_limiter_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'onetime/security/login_source_rate_limiter'
require 'onetime/operations/ratelimit/registry'

RSpec.describe Onetime::Security::LoginSourceRateLimiter do
  let(:ip) { '203.0.113.0' }
  let(:redis) { Onetime::Customer.dbclient }
  let(:keys) { ["login_source:attempts:ip:#{ip}", "login_source:locked:ip:#{ip}"] }

  def with_limit(settings)
    saved = YAML.load(YAML.dump(OT.conf))
    conf  = YAML.load(YAML.dump(OT.conf))
    ((conf['site'] ||= {})['authentication'] ||= {})['login_source_rate_limit'] = settings
    OT.send(:conf=, conf)
    yield
  ensure
    OT.send(:conf=, saved)
  end

  let(:enabled) { { 'enabled' => true, 'max_failures_per_ip' => 3, 'window' => 60, 'lockout' => 60 } }

  before { allow(Onetime::ColonelAuditEvent).to receive(:record_security) }
  after { redis.del(*keys) }

  it 'has a registry row with the same key shape' do
    expect(Onetime::Operations::RateLimit::Registry.keys_for('login_source_ip', ip)).to eq(keys)
  end

  it 'locks a public source once its failures reach the cap, and not before' do
    with_limit(enabled) do
      2.times { described_class.record_login_source_failure!(ip) }
      expect { described_class.check_login_source_rate_limit!(ip) }.not_to raise_error

      described_class.record_login_source_failure!(ip)
      expect { described_class.check_login_source_rate_limit!(ip) }.to raise_error(Onetime::LimitExceeded) do |error|
        expect(error.retry_after).to be_positive
        expect(error.max_attempts).to eq(3)
      end
    end
    expect(Onetime::ColonelAuditEvent).to have_received(:record_security)
      .with(hash_including(verb: 'auth.login_source_throttled', target: 'ip:203.0.x.x')).once
  end

  it 'does not count a check as a failure' do
    with_limit(enabled) do
      5.times { described_class.check_login_source_rate_limit!(ip) }
    end
    expect(redis.exists(*keys)).to eq(0)
  end

  ['10.1.2.0', '127.0.0.1', '192.168.1.0', '::1', 'fd00::', nil, '', 'not-an-ip'].each do |subject|
    it "never throttles the shared or non-public subject #{subject.inspect}" do
      with_limit(enabled) do
        5.times { expect(described_class.record_login_source_failure!(subject)).to eq(0) }
        expect { described_class.check_login_source_rate_limit!(subject) }.not_to raise_error
      end
    end
  end

  it 'is a no-op when disabled' do
    with_limit(enabled.merge('enabled' => false)) do
      5.times { described_class.record_login_source_failure!(ip) }
      expect { described_class.check_login_source_rate_limit!(ip) }.not_to raise_error
    end
    expect(redis.exists(*keys)).to eq(0)
  end
end
