# apps/web/auth/spec/integration/full/login_source_rate_limit_spec.rb
#
# frozen_string_literal: true

# Full mode: the per-source cap on failed sign-ins
# (Onetime::Security::LoginSourceRateLimiter, register finding
# OTS-AUTH-login-no-per-source-throttle). Rodauth's lockout feature bounds
# guesses per account; this pins that one source failing against many
# different logins is refused with 429 once it reaches the cap, before the
# login is looked up, and that a private source is never throttled.
#
# The test config ships the limiter disabled; each example enables it
# in-process.
#
# RUN:
#   tests/lanes/run full-sqlite --only apps/web/auth/spec/integration/full/login_source_rate_limit_spec.rb

require_relative '../../spec_helper'
require 'rack/test'

RSpec.describe 'Failed sign-in cap per source — full mode', type: :integration do
  include Rack::Test::Methods

  before(:all) { boot_onetime_app }

  let(:rl_redis) { Onetime::Customer.dbclient }

  def clear_limiter_keys
    stale = rl_redis.keys('login_source:*')
    rl_redis.del(*stale) unless stale.empty?
  end

  before do
    skip 'Auth database not configured' unless defined?(Auth::Database) && Auth::Database.connection

    @saved_conf = YAML.load(YAML.dump(OT.conf))
    conf        = YAML.load(YAML.dump(OT.conf))
    ((conf['site'] ||= {})['authentication'] ||= {})['login_source_rate_limit'] =
      { 'enabled' => true, 'max_failures_per_ip' => 3, 'window' => 900, 'lockout' => 900 }
    OT.send(:conf=, conf)
    allow(Onetime::ColonelAuditEvent).to receive(:record_security)
    clear_limiter_keys
  end

  after do
    OT.send(:conf=, @saved_conf) if @saved_conf
    clear_limiter_keys
  end

  def post_login(login, from:)
    clear_cookies
    rack_env = { 'REMOTE_ADDR' => from }
    # The previous call's JSON Content-Type must not reach this bodyless GET.
    header 'Content-Type', nil
    header 'Content-Length', nil
    header 'Accept', 'application/json'
    get '/auth', {}, rack_env
    token = last_response.headers['X-CSRF-Token']

    header 'Content-Type', 'application/json'
    header 'X-CSRF-Token', token if token
    post '/auth/login', JSON.generate(login: login, password: 'WrongPassword123!', shrimp: token), rack_env
    last_response
  end

  it 'refuses a source after it fails against the cap of DIFFERENT logins' do
    3.times do |i|
      expect(post_login("nobody-#{i}-#{SecureRandom.hex(3)}@example.com", from: '203.0.113.10').status).not_to eq(429)
    end

    response = post_login("another-#{SecureRandom.hex(3)}@example.com", from: '203.0.113.10')

    expect(response.status).to eq(429)
    expect(rl_redis.exists('login_source:locked:ip:203.0.113.0')).to eq(1)
  end

  it 'leaves another source unaffected' do
    3.times { |i| post_login("nobody-#{i}@example.com", from: '203.0.113.10') }

    expect(post_login('someone@example.com', from: '198.51.100.20').status).not_to eq(429)
  end

  it 'never throttles a private source (an undeclared proxy address)' do
    5.times { |i| post_login("nobody-#{i}@example.com", from: '10.0.0.5') }

    expect(post_login('someone@example.com', from: '10.0.0.5').status).not_to eq(429)
    expect(rl_redis.keys('login_source:*')).to be_empty
  end
end
