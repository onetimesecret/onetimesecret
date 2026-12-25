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
      stored_state_for_org: :stored,
      mark_removal_started: true,
      destroy!: true,
      vhost: vhost,
      validation_strategy: stored_strategy,
    )
  end
  let(:stored_strategy) { nil }
  # Two doubles, so an example can tell which path deleted: the strategy in
  # effect for the domain (Strategy.build), or the leftover cleanup
  # (ApproximatedStrategy.new).
  let(:serving_approximated) { instance_double(Onetime::DomainValidation::ApproximatedStrategy, delete_vhost: { message: 'deleted' }) }
  let(:serving_caddy) { instance_double(Onetime::DomainValidation::CaddyOnDemandStrategy, delete_vhost: { message: 'nothing to delete' }) }
  let(:leftover) { instance_double(Onetime::DomainValidation::ApproximatedStrategy, delete_vhost: { message: 'deleted' }) }
  let(:lock) do
    double('Familia::Lock', acquire: 'lock-token', release: true, dbkey: 'sender-identity-lock', dbclient: double('Redis', eval: 1))
  end
  let(:name_lock) do
    double('Familia::Lock', acquire: 'name-token', release: true, dbkey: 'domain-vhost-lock', dbclient: double('Redis', eval: 1))
  end
  let(:sender_result) do
    Onetime::Operations::DeleteSenderDomain::Result.new(success: true, message: 'none', error: nil, outcome: :skipped)
  end

  before do
    allow(Onetime::CustomDomain::MailerConfig).to receive(:sender_identity_lock).and_return(lock)
    allow(Onetime::CustomDomain).to receive(:vhost_lock).and_return(name_lock)
    allow(Onetime::CustomDomain).to receive(:other_record_for_name).and_return(nil)
    allow(Onetime::Operations::DeleteSenderDomain).to receive(:new).and_return(double('DeleteSenderDomain', call: sender_result))
    allow(serving_approximated).to receive(:is_a?) { |klass| klass == Onetime::DomainValidation::ApproximatedStrategy }
    allow(Onetime::DomainValidation::Strategy).to receive(:build) do |name|
      { 'approximated' => serving_approximated, 'caddy_on_demand' => serving_caddy }.fetch(name)
    end
    allow(Onetime::DomainValidation::ApproximatedStrategy).to receive(:new).and_return(leftover)
  end

  after { features.reset! }

  def teardown(install:, api_key: 'key', **options)
    conf = YAML.load(YAML.dump(OT.conf))
    ((conf['features'] ||= {})['domains'] ||= {})['validation_strategy'] = install
    allow(OT).to receive(:conf).and_return(OT::Config.wrap(conf))
    features.configure(strategy_name: install, api_key: api_key)
    described_class.new(domain: domain, **options).call
  end

  context 'when the domain is served by caddy_on_demand through its own strategy' do
    let(:stored_strategy) { 'caddy_on_demand' }

    it 'deletes the vhost it left at Approximated' do
      result = teardown(install: 'approximated')

      expect(result.removal_committed).to be(true)
      expect(serving_caddy).to have_received(:delete_vhost).with(domain).once
      expect(leftover).to have_received(:delete_vhost).with(domain).once
      expect(serving_approximated).not_to have_received(:delete_vhost)
    end

    it 'does nothing at Approximated when the record stores no vhost' do
      allow(domain).to receive(:vhost).and_return(nil)
      teardown(install: 'approximated')

      expect(leftover).not_to have_received(:delete_vhost)
    end

    it 'does nothing at Approximated when the record stores only a TLS probe result' do
      allow(domain).to receive(:vhost).and_return('{"source":"tls_probe","status":"ACTIVE_SSL"}')
      teardown(install: 'approximated')

      expect(leftover).not_to have_received(:delete_vhost)
    end

    it 'deletes at Approximated for a TLS probe result that is marked for cleanup' do
      allow(domain).to receive(:vhost)
        .and_return('{"source":"tls_probe","status":"ACTIVE_SSL","approximated_vhost_pending_cleanup":true}')
      teardown(install: 'approximated')

      expect(leftover).to have_received(:delete_vhost).with(domain).once
    end

    it 'does nothing at Approximated without an API key' do
      teardown(install: 'approximated', api_key: nil)

      expect(leftover).not_to have_received(:delete_vhost)
    end

    it 'leaves both vhosts with keep_vhost' do
      teardown(install: 'approximated', keep_vhost: true)

      expect(serving_caddy).not_to have_received(:delete_vhost)
      expect(leftover).not_to have_received(:delete_vhost)
    end

    it 'leaves both vhosts while another record has the name' do
      allow(Onetime::CustomDomain).to receive(:other_record_for_name).with(domain)
        .and_return(instance_double(Onetime::CustomDomain, extid: 'cd_other'))

      expect(teardown(install: 'approximated').vhost_kept).to be(true)
      expect(serving_caddy).not_to have_received(:delete_vhost)
      expect(leftover).not_to have_received(:delete_vhost)
    end

    # Removing a domain that no longer uses Approximated must not depend on
    # Approximated being reachable.
    [Errno::ECONNREFUSED, Errno::EHOSTUNREACH, Errno::ECONNRESET, SocketError, OpenSSL::SSL::SSLError,
     Timeout::Error, EOFError, JSON::ParserError, RuntimeError].each do |error|
      it "still removes the record when the Approximated call raises #{error}" do
        allow(leftover).to receive(:delete_vhost).and_raise(error)
        allow(OT).to receive(:le)

        expect(teardown(install: 'approximated').removal_committed).to be(true)
        expect(domain).to have_received(:destroy!)
        expect(OT).to have_received(:le).with(/leftover Approximated vhost/)
      end
    end
  end

  context 'when the install has moved to caddy_on_demand' do
    it 'deletes the leftover vhost of a domain with no strategy of its own' do
      teardown(install: 'caddy_on_demand')

      expect(serving_caddy).to have_received(:delete_vhost).with(domain).once
      expect(leftover).to have_received(:delete_vhost).with(domain).once
    end
  end

  context 'when the domain is served by approximated' do
    it 'deletes the vhost once, through its strategy (install)' do
      teardown(install: 'approximated')

      expect(serving_approximated).to have_received(:delete_vhost).with(domain).once
      expect(leftover).not_to have_received(:delete_vhost)
    end

    context 'through its own strategy on a caddy_on_demand install' do
      let(:stored_strategy) { 'approximated' }

      it 'deletes the vhost once, through its strategy' do
        teardown(install: 'caddy_on_demand')

        expect(serving_approximated).to have_received(:delete_vhost).with(domain).once
        expect(serving_caddy).not_to have_received(:delete_vhost)
        expect(leftover).not_to have_received(:delete_vhost)
      end
    end
  end
end
