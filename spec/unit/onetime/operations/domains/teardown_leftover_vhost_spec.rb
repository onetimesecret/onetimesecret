# spec/unit/onetime/operations/domains/teardown_leftover_vhost_spec.rb
#
# frozen_string_literal: true
#
# Operations::Domains::Teardown and a domain that was moved off approximated
# (ADR-015). Its Approximated vhost stays until the
# remove_orphaned_approximated_vhosts chore deletes it, and the chore finds
# vhosts through the domain record. Removing the record must therefore delete
# that vhost too, or nothing ever would.
#
# Doubles only: no datastore, DNS or provider I/O.

require 'spec_helper'
require 'onetime/operations/domains/teardown'

RSpec.describe Onetime::Operations::Domains::Teardown, 'leftover Approximated vhost' do
  let(:features) { Onetime::DomainValidation::Features }
  let(:vhost) { '{"id":4242,"incoming_address":"example.com"}' }
  let(:domain) do
    instance_double(
      Onetime::CustomDomain,
      identifier: 'domain123',
      display_domain: 'example.com',
      mailer_config: nil,
      destroy!: true,
      vhost: vhost,
      validation_strategy: stored_strategy,
    )
  end
  let(:stored_strategy) { nil }
  let(:approximated) { instance_double(Onetime::DomainValidation::ApproximatedStrategy, delete_vhost: { message: 'deleted' }) }
  let(:lock) do
    double('Familia::Lock', acquire: 'lock-token', release: true, dbkey: 'sender-identity-lock', dbclient: double('Redis', eval: 1))
  end
  let(:sender_result) do
    Onetime::Operations::DeleteSenderDomain::Result.new(success: true, message: 'none', error: nil, outcome: :skipped)
  end

  before do
    allow(Onetime::CustomDomain::MailerConfig).to receive(:sender_identity_lock).and_return(lock)
    allow(Onetime::Operations::DeleteSenderDomain).to receive(:new).and_return(double('DeleteSenderDomain', call: sender_result))
    allow(Onetime::DomainValidation::ApproximatedStrategy).to receive(:new).and_return(approximated)
    allow(approximated).to receive(:is_a?) { |klass| klass == Onetime::DomainValidation::ApproximatedStrategy }
  end

  after { features.reset! }

  def teardown(install:, api_key: 'key')
    features.configure(strategy_name: install, api_key: api_key)
    described_class.new(domain: domain).call
  end

  context 'when the domain is served by caddy_on_demand through its own strategy' do
    let(:stored_strategy) { 'caddy_on_demand' }

    it 'deletes the vhost it left at Approximated' do
      result = teardown(install: 'approximated')

      expect(result.removal_committed).to be(true)
      expect(approximated).to have_received(:delete_vhost).with(domain).once
    end

    it 'does nothing at Approximated when the record stores no vhost' do
      allow(domain).to receive(:vhost).and_return(nil)
      teardown(install: 'approximated')

      expect(approximated).not_to have_received(:delete_vhost)
    end

    it 'does nothing at Approximated without an API key' do
      teardown(install: 'approximated', api_key: nil)

      expect(approximated).not_to have_received(:delete_vhost)
    end

    it 'still removes the record when the Approximated call fails' do
      allow(approximated).to receive(:delete_vhost).and_raise(Errno::ECONNREFUSED)
      allow(OT).to receive(:le)

      expect(teardown(install: 'approximated').removal_committed).to be(true)
      expect(domain).to have_received(:destroy!)
    end
  end

  context 'when the install has moved to caddy_on_demand' do
    it 'deletes the leftover vhost of a domain with no strategy of its own' do
      teardown(install: 'caddy_on_demand')

      expect(approximated).to have_received(:delete_vhost).with(domain).once
    end
  end

  context 'when the domain is served by approximated' do
    it 'deletes the vhost once, through its strategy (install)' do
      teardown(install: 'approximated')

      expect(approximated).to have_received(:delete_vhost).with(domain).once
    end

    context 'through its own strategy on a caddy_on_demand install' do
      let(:stored_strategy) { 'approximated' }

      it 'deletes the vhost once' do
        teardown(install: 'caddy_on_demand')

        expect(approximated).to have_received(:delete_vhost).with(domain).once
      end
    end
  end
end
