# spec/unit/onetime/security/per_customer_action_limiters_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'onetime/security/domain_verify_rate_limiter'
require 'onetime/security/invitation_create_rate_limiter'
require 'onetime/security/organization_delete_rate_limiter'
require 'onetime/operations/ratelimit/registry'

# The three per-customer caps added for the v0.27.0 register (domain verify,
# invitation mail, organization delete). The engine is PerCustomerRateLimit;
# this pins each policy's registry row and runs the real Lua script against
# the lane's Valkey with a cap of one.
RSpec.describe 'per-customer action limiters' do
  limiters = {
    Onetime::Security::DomainVerifyRateLimiter => :enforce_domain_verify_rate_limit!,
    Onetime::Security::InvitationCreateRateLimiter => :enforce_invitation_create_rate_limit!,
    Onetime::Security::OrganizationDeleteRateLimiter => :enforce_organization_delete_rate_limit!,
  }

  limiters.each do |mod, method_name|
    describe mod.name do
      let(:policy) { mod::POLICY }
      let(:subject_extid) { "ext-#{SecureRandom.hex(4)}" }
      let(:host) { Class.new { include mod }.new }
      let(:redis) { Onetime::Customer.dbclient }
      let(:keys) { ["#{policy.kind}:attempts:#{subject_extid}", "#{policy.kind}:locked:#{subject_extid}"] }

      def with_limit(policy, settings)
        saved = YAML.load(YAML.dump(OT.conf))
        conf  = YAML.load(YAML.dump(OT.conf))
        ((conf['features'] ||= {})['organizations'] ||= {})[policy.config_key] = settings
        OT.send(:conf=, conf)
        yield
      ensure
        OT.send(:conf=, saved)
      end

      after { redis.del(*keys) }

      it 'has a registry row with the same key shape' do
        expect(Onetime::Operations::RateLimit::Registry.keys_for(policy.kind, subject_extid)).to eq(keys)
      end

      it 'refuses the request after the cap-reaching one' do
        allow(Onetime::ColonelAuditEvent).to receive(:record_security)
        with_limit(policy, { 'enabled' => true, 'max_per_customer' => 1, 'window' => 60, 'lockout' => 60 }) do
          expect { host.public_send(method_name, subject_extid) }.not_to raise_error
          expect { host.public_send(method_name, subject_extid) }.to raise_error(Onetime::LimitExceeded) do |error|
            expect(error.max_attempts).to eq(1)
            expect(error.retry_after).to be_positive
          end
        end
        expect(Onetime::ColonelAuditEvent).to have_received(:record_security)
          .with(hash_including(verb: policy.audit_verb, actor: subject_extid)).once
      end

      it 'is a no-op when disabled' do
        with_limit(policy, { 'enabled' => false, 'max_per_customer' => 1 }) do
          3.times { host.public_send(method_name, subject_extid) }
        end
        expect(redis.exists(*keys)).to eq(0)
      end
    end
  end
end
