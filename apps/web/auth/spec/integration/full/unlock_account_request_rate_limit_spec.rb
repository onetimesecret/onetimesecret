# apps/web/auth/spec/integration/full/unlock_account_request_rate_limit_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration — unlock-account-request rate limiting
# =============================================================================
#
# POST /auth/unlock-account-request mails an unlock link to a locked account.
# Rodauth's resend window limits the mails per account, not the requests per
# source. The before_unlock_account_request_route hook (config/hooks/
# unlock_account_request.rb) enforces Onetime::Security::ResetRequestRateLimiter
# under its :unlock_account_request scope BEFORE the route body runs.
#
# The suite config ships the limiter DISABLED (spec/config.test.yaml); each
# example enables it in-process with small caps and restores the config after.
# Sibling: reset_password_request_rate_limit_spec.rb.
#
# RUN:
#   tests/lanes/run full-sqlite \
#     --only apps/web/auth/spec/integration/full/unlock_account_request_rate_limit_spec.rb
# =============================================================================

require_relative '../../spec_helper'
require 'rack/test'

RSpec.describe 'Unlock-account-request rate limiting', :aggregate_failures, type: :integration do
  include Rack::Test::Methods
  include UnlockAccountHelper

  before(:all) do
    boot_onetime_app
  end

  before do
    unless defined?(Auth::Database) && Auth::Database.connection
      skip 'Auth database not configured (run with AUTH_DATABASE_URL set)'
    end

    capture_auth_emails
    @saved_conf = YAML.load(YAML.dump(OT.conf))
    clear_limiter_keys
  end

  after do
    OT.send(:conf=, @saved_conf) if @saved_conf
    clear_limiter_keys
  end

  let(:rl_redis) { Onetime::Customer.dbclient }

  # The per-IP subject is the privacy-MASKED address, so keys are matched by
  # prefix rather than assumed.
  def clear_limiter_keys
    stale = %w[unlock_account_request reset_request].flat_map do |prefix|
      rl_redis.keys("#{prefix}:attempts:*") + rl_redis.keys("#{prefix}:locked:*")
    end
    rl_redis.del(*stale) unless stale.empty?
  end

  # nil caps remove the block, which leaves the limiter on with its defaults.
  def configure_limiter(max_per_ip: nil, max_per_email: nil)
    new_conf       = YAML.load(YAML.dump(OT.conf))
    authentication = new_conf.dig('site', 'authentication')
    if max_per_ip.nil?
      authentication.delete('unlock_account_request_rate_limit')
    else
      authentication['unlock_account_request_rate_limit'] = {
        'enabled' => true,
        'max_per_ip' => max_per_ip,
        'max_per_email' => max_per_email,
        'window' => 900,
        'lockout' => 900,
      }
    end
    OT.send(:conf=, new_conf)
  end

  def request_unlock(login)
    clear_cookies
    csrf_json_post('/auth/unlock-account-request', login: login)
    last_response
  end

  def locked_account(label)
    email = unique_test_email(label)
    lock_account(seed_account_with_password(email))
    email
  end

  def mailed_addresses
    @captured_auth_emails.flat_map { |mail| Array(mail[:to]) }
  end

  describe 'per-IP tier' do
    it 'stops one source from having an unlock mail sent to account after account' do
      configure_limiter(max_per_ip: 2, max_per_email: 100)
      targets = Array.new(3) { |i| locked_account("unlock-rl-#{i}") }

      targets.first(2).each { |email| expect(request_unlock(email).status).to eq(200) }
      expect(rl_redis.keys('unlock_account_request:locked:ip:*').size).to eq(1)

      response = request_unlock(targets.last)
      expect(response.status).to eq(429)
      body     = JSON.parse(response.body)
      expect(body['error_type']).to eq('LimitExceeded')
      expect(body['error']).to eq('Too many account unlock requests. Please try again later.')
      expect(body['max_attempts']).to eq(2)
      expect(response.headers['retry-after']).to eq(body['retry_after'].to_s)

      expect(mailed_addresses).to match_array(targets.first(2))
    end

    it 'is on by default, with a cap of 10 requests' do
      configure_limiter

      10.times { |i| expect(request_unlock(unique_test_email("unlock-default-#{i}")).status).to eq(200) }
      expect(request_unlock(unique_test_email('unlock-default-over')).status).to eq(429)
    end

    it 'records the cap hit in the security trail under its own verb' do
      configure_limiter(max_per_ip: 1, max_per_email: 100)
      throttled = lambda do
        Onetime::ColonelAuditEvent.recent_security(500).count do |event|
          event['verb'] == 'auth.unlock_account_request_throttled'
        end
      end

      expect { request_unlock(unique_test_email('unlock-audit')) }.to change(&throttled).by(1)
    end
  end

  describe 'per-login backstop' do
    it 'limits requests for one login, whatever its letter case' do
      configure_limiter(max_per_ip: 100, max_per_email: 2)
      target = unique_test_email('unlock-backstop')

      2.times { expect(request_unlock(target).status).to eq(200) }
      expect(request_unlock(target.upcase).status).to eq(429)
      expect(request_unlock(unique_test_email('unlock-other')).status).to eq(200)
    end
  end

  describe 'enumeration safety of the 429' do
    it 'is the same for a locked, an unlocked and a missing account' do
      configure_limiter(max_per_ip: 100, max_per_email: 1)
      unlocked = unique_test_email('unlock-open')
      seed_account_with_password(unlocked)
      logins   = [locked_account('unlock-locked'), unlocked, unique_test_email('unlock-missing')]

      logins.each { |login| expect(request_unlock(login).status).to eq(200) }

      answers = logins.map do |login|
        response = request_unlock(login)
        [response.status, JSON.parse(response.body).values_at('error', 'error_type', 'max_attempts')]
      end
      expect(answers.first.first).to eq(429)
      expect(answers.uniq.size).to eq(1)
    end
  end

  describe 'scope separation' do
    it 'does not charge the reset-password-request budget' do
      configure_limiter(max_per_ip: 100, max_per_email: 100)

      request_unlock(unique_test_email('unlock-scoped'))

      expect(rl_redis.keys('unlock_account_request:attempts:*').size).to eq(2)
      expect(rl_redis.keys('reset_request:*')).to be_empty
    end
  end

  describe 'internal requests' do
    it 'are not limited and not counted' do
      configure_limiter(max_per_ip: 1, max_per_email: 1)
      email = locked_account('unlock-internal')

      Auth::Config.unlock_account_request(login: email)

      expect(mailed_addresses).to eq([email])
      expect(rl_redis.keys('unlock_account_request:*')).to be_empty
    end
  end
end
