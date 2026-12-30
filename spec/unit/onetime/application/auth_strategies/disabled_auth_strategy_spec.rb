# spec/unit/onetime/application/auth_strategies/disabled_auth_strategy_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'

# The parts of accounts-off registration (#4971). The routes are covered by
# spec/support/shared_examples/api_v2_accounts_off_examples.rb.
RSpec.describe Onetime::Application::AuthStrategies::DisabledAuthStrategy do
  let(:session) { { 'authenticated' => true, 'external_id' => 'ur_abc' } }

  def authenticate(env)
    described_class.new.authenticate(env, 'basicauth')
  end

  it 'fails without halting the chain when no credential is presented', :aggregate_failures do
    [{}, { 'HTTP_AUTHORIZATION' => nil }, { 'HTTP_AUTHORIZATION' => '' }, { 'rack.session' => session }].each do |env|
      result = authenticate(env)
      expect(result).to be_a(Otto::Security::Authentication::AuthFailure)
      expect(result.terminal?).to be(false), env.inspect
    end
  end

  it 'halts the chain for any Authorization header, also beside a session', :aggregate_failures do
    ['Basic eDp5', 'Bearer token', 'anything'].each do |header|
      env    = { 'HTTP_AUTHORIZATION' => header, 'rack.session' => session }
      result = authenticate(env)
      expect(result.terminal?).to be(true), header
      expect(result.failure_reason).to eq(described_class::FAILURE_REASON)
      expect(Onetime::Session::FailureCode.scheme(env)).to be_nil
      expect(env).not_to have_key(Onetime::Session::FailureCode::ENV_KEY)
    end
  end

  describe Onetime::Application::AuthStrategies::NoAuthStrategy do
    it 'identifies nobody from a session when accounts are off', :aggregate_failures do
      expect(Onetime::Customer).not_to receive(:find_by_extid)
      env    = { 'rack.session' => session.dup, 'REMOTE_ADDR' => '127.0.0.1' }
      result = described_class.new(accounts: false).authenticate(env, 'noauth')

      expect(result.user).to be_nil
      expect(result.auth_method).to eq('noauth')
      expect(env['rack.session']).to eq(session)

      # Later readers of the same request get the same answer.
      verdict = Onetime::Session::CustomerSessionEvaluator.evaluate(env['rack.session'], env: env)
      expect(verdict).to be_anonymous
    end
  end
end
