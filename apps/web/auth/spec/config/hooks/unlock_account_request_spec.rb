# apps/web/auth/spec/config/hooks/unlock_account_request_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'rodauth'

module Auth; end
Auth.const_set(:Config, Class.new(Rodauth::Auth)) unless defined?(Auth::Config)
Auth::Config.const_set(:Hooks, Module.new) unless Auth::Config.const_defined?(:Hooks, false)

require_relative '../../../config/hooks/unlock_account_request'

# rubocop:disable-next RSpec/SpecFilePathFormat -- auth config specs follow the lane-owned directory
RSpec.describe Auth::Config::Hooks::UnlockAccountRequest, :aggregate_failures do
  let(:features) { [:lockout] }
  let(:auth_class) do
    lockout_enabled = features.include?(:lockout)
    Class.new(Rodauth::Auth) do
      configure do
        enable :login
        enable :lockout if lockout_enabled
        Auth::Config::Hooks::UnlockAccountRequest.configure(self)
      end
    end
  end
  let(:auth) { auth_class.allocate }
  let(:request) { instance_double(Rack::Request, post?: true, env: { 'otto.client_ip' => '203.0.113.0' }) }

  describe 'registered POST preflight' do
    before do
      allow(auth).to receive_messages(
        request: request,
        login_param: 'login',
        param_or_nil: 'target@example.org',
      )
      allow(auth).to receive(:enforce_unlock_account_request_rate_limit!).and_return(nil)
    end

    it 'charges the client IP and the submitted login' do
      auth.send(:before_unlock_account_request_route)

      expect(auth).to have_received(:enforce_unlock_account_request_rate_limit!)
        .with('203.0.113.0', 'target@example.org').once
    end

    it 'charges the shared no-client-ip bucket when the middleware found no client IP' do
      allow(request).to receive_messages(
        env: { 'otto.ip_match' => ->(*) { false }, 'otto.peer_relayed' => true },
        ip: '10.0.0.5',
      )

      auth.send(:before_unlock_account_request_route)

      expect(auth).to have_received(:enforce_unlock_account_request_rate_limit!)
        .with('no-client-ip', 'target@example.org')
    end

    it 'does not charge a GET' do
      allow(request).to receive(:post?).and_return(false)

      auth.send(:before_unlock_account_request_route)

      expect(auth).not_to have_received(:enforce_unlock_account_request_rate_limit!)
    end
  end

  context 'without the lockout feature' do
    let(:features) { [] }

    it 'does not register a hook or include the limiter' do
      expect(auth_class.private_instance_methods + auth_class.instance_methods)
        .not_to include(:before_unlock_account_request_route)
      expect(auth_class.ancestors).not_to include(Onetime::Security::ResetRequestRateLimiter)
    end
  end
end
