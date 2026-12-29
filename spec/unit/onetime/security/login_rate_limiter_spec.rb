# spec/unit/onetime/security/login_rate_limiter_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'onetime/security/login_rate_limiter'
require 'onetime/operations/ratelimit/registry'

RSpec.describe Onetime::Security::LoginRateLimiter do
  let(:limiter) { Object.new.extend(described_class) }
  let(:redis) { Onetime::Customer.dbclient }
  let(:ip) { '203.0.113.0' }
  let(:prefix) { "limit-#{SecureRandom.hex(6)}" }
  # The longest legal address: 64 local, '@', 255 domain.
  let(:max_length) { 320 }

  after do
    keys = limiter_keys
    redis.del(*keys) unless keys.empty?
  end

  def limiter_keys
    redis.scan_each(match: "login:*:#{prefix}*").to_a.uniq
  end

  it 'uses the whole address in the key, up to the longest legal one' do
    email = "#{prefix}@".ljust(max_length, 'd')
    limiter.record_failed_login_attempt!(email, ip)

    global = Onetime::Operations::RateLimit::Registry.keys_for('login', email).first
    expect(limiter_keys).to contain_exactly(global, "#{global}:#{ip}")
  end

  it 'limits the size of the keys for a longer login' do
    limiter.record_failed_login_attempt!("#{prefix}#{'x' * 100_000}", ip)

    expect(limiter_keys.size).to eq(2)
    expect(limiter_keys.map(&:length).max).to be <= "login:attempts::#{ip}".length + max_length
  end

  it 'limits the size of the log lines for a longer login' do
    lines = []
    allow(OT).to receive(:li) { |line| lines << line }
    allow(OT).to receive(:le) { |line| lines << line }
    login = "#{prefix}#{'x' * 100_000}"
    (described_class::MAX_ATTEMPTS - 1).times { limiter.record_failed_login_attempt!(login, ip) }
    limiter.check_login_rate_limit!(login, ip)
    limiter.record_failed_login_attempt!(login, ip)

    expect(lines.size).to eq(2)
    expect(lines.map(&:length).max).to be < 1000
  end

  it 'still locks a longer login after the same number of failures, and clears it' do
    login = "#{prefix}#{'x' * 1000}"
    described_class::MAX_ATTEMPTS.times { limiter.record_failed_login_attempt!(login, ip) }

    expect { limiter.check_login_rate_limit!(login, ip) }.to raise_error(Onetime::LimitExceeded)

    limiter.clear_login_rate_limit!(login, ip)
    expect { limiter.check_login_rate_limit!(login, ip) }.not_to raise_error
    expect(limiter_keys).to be_empty
  end
end
