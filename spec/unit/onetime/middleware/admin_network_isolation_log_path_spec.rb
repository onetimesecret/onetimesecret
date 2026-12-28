# spec/unit/onetime/middleware/admin_network_isolation_log_path_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'onetime/middleware/admin_network_isolation'

# A refused admin request leaves the secret in its path unread, so the denial
# line must not repeat the identifier.
RSpec.describe Onetime::Middleware::AdminNetworkIsolation, 'the path in a denial line' do
  subject(:middleware) { described_class.allocate }

  let(:lines) { [] }
  let(:logger) { instance_double(SemanticLogger::Logger) }
  let(:env) do
    Rack::MockRequest.env_for('/secrets/bearer-secret-value', 'SCRIPT_NAME' => '/api/colonel')
  end

  # Every gate lets the request pass unless an example closes one.
  let(:gates) do
    {
      host_gate_active?: true,
      network_gate_active?: true,
      host_provenance_trusted?: true,
      detected_host: 'www.example.com',
      host_allowed?: true,
      network_allowed?: true,
      resolve_client_ip: '203.0.113.0',
    }
  end

  before do
    allow(logger).to receive(:warn) { |message, payload| lines << [message, payload] }
    middleware.instance_variable_set(:@logger, logger)
  end

  {
    'an untrusted forwarded host' => [{ host_provenance_trusted?: false }, /untrusted peer/],
    'no detected host' => [{ detected_host: nil }, /no host could be detected/],
    'a host that is not on the allowlist' => [{ host_allowed?: false }, /host allowlist/],
    'an address outside the admin networks' => [{ network_allowed?: false }, /network isolation/],
  }.each do |reason, (closed, message)|
    it "has no identifier after a refusal for #{reason}" do
      allow(middleware).to receive_messages(gates.merge(closed))

      expect(middleware.call(env).first).to eq(404)
      expect(lines).to contain_exactly([message, include(path: '/api/colonel/secrets/[REDACTED]')])
    end
  end
end
