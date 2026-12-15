# spec/unit/onetime/models/custom_domain/chores/remove_orphaned_approximated_vhosts_spec.rb
#
# frozen_string_literal: true

# Unit tests for the remove_orphaned_approximated_vhosts housekeeping chore.
#
# Follows migrate_incoming_secrets_to_config_spec.rb: no datastore, no
# network. Every collaborator is injected through the chore's constructor:
#
#   client:   class_double(ApproximatedClient) returning
#             instance_double(HTTParty::Response), so stubs cannot drift from
#             the real API surface
#   resolver: instance_double(DnsLookup) answering from a Hash of snapshots
#   features: class_double(DomainValidation::Features)
#   record:   an UNSAVED Onetime::CustomDomain with save_fields / save stubbed.
#             A real instance (rather than a double) keeps parse_vhost and the
#             field setters real, which the idempotency and "state kept"
#             assertions depend on.
#
# The default world below is one where the chore WOULD delete: strategy moved
# to caddy_on_demand, API key set, DNS points outside the cluster, apply mode
# on, Approximated reports the vhost idle, DELETE answers 200. Each guard
# example flips exactly one of those and asserts nothing was deleted, so the
# guard under test is the only thing standing between the record and a DELETE.
#
# Run: tests/lanes/run unit --only spec/unit/onetime/models/custom_domain/chores/remove_orphaned_approximated_vhosts_spec.rb

require 'spec_helper'
require 'net/http'
require 'socket'

# Load the chore registration
require_relative '../../../../../../lib/onetime/models/custom_domain/chores/remove_orphaned_approximated_vhosts'
require_relative '../../../../../../lib/onetime/jobs/scheduled/housekeeping_job'

RSpec.describe Onetime::Chores::RemoveOrphanedApproximatedVhosts do
  let(:chore_name) { :remove_orphaned_approximated_vhosts }
  let(:apply_env) { described_class::APPLY_ENV }

  # Distinctive so the secrecy examples cannot pass by accident.
  let(:api_key) { 'apx-key-DO-NOT-LOG-5f2c81d9' }

  let(:display_domain) { 'secrets.example.com' }
  let(:cluster_ip) { '203.0.113.10' }
  let(:elsewhere_ip) { '198.51.100.7' }

  # --- config / features -------------------------------------------------
  let(:strategy) { 'caddy_on_demand' }
  let(:config) { { 'features' => { 'domains' => { 'validation_strategy' => strategy } } } }
  let(:proxy_ip) { cluster_ip }
  let(:proxy_host) { nil }
  let(:features_approximated) { false }
  let(:features) do
    class_double(
      Onetime::DomainValidation::Features,
      api_key: api_key,
      proxy_ip: proxy_ip,
      proxy_host: proxy_host,
      approximated?: features_approximated,
    )
  end

  # --- DNS -----------------------------------------------------------------
  let(:dns_answers) { { display_domain => snapshot([elsewhere_ip]) } }
  let(:resolver) { instance_double(described_class::DnsLookup) }

  # --- Approximated API ------------------------------------------------------
  let(:idle_data) do
    { 'incoming_address' => display_domain, 'status' => 'ACTIVE_SSL', 'is_resolving' => false, 'apx_hit' => false }
  end
  let(:live_data) { idle_data }
  # A response, or an exception instance to raise.
  let(:get_result) { api_response(200, { 'data' => live_data }) }
  let(:delete_result) { api_response(200, { 'success' => true }) }
  let(:client) { class_double(Onetime::DomainValidation::ApproximatedClient) }

  # --- pacing / mode -------------------------------------------------------
  let(:sleeps) { [] }
  let(:sleeper) { ->(seconds) { sleeps << seconds } }
  let(:pause) { 0.5 }
  let(:apply) { true }
  # [] keeps the chore off TAKEN_OVER_ENV; nil reads it.
  let(:taken_over) { [] }

  # The chore reads features.domains.validation_strategy from OT.conf.
  before { allow(OT).to receive(:conf).and_return(OT::Config.wrap(config)) }

  let(:chore) do
    described_class.new(
      client: client,
      resolver: resolver,
      features: features,
      apply: apply,
      pause: pause,
      sleeper: sleeper,
      taken_over: taken_over,
    )
  end

  # --- record ----------------------------------------------------------------
  let(:stored_vhost) { { 'id' => 4242, 'incoming_address' => display_domain, 'status' => 'ACTIVE_SSL' } }
  let(:vhost) { JSON.generate(stored_vhost) }
  let(:old_timestamp) { 1_700_000_000 }
  let(:saved_fields) { [] }
  let(:domain) { build_domain(display_domain, vhost) }
  let(:name_lock) do
    double('Familia::Lock', acquire: 'name-token', release: true,
      dbkey: 'domain-vhost-lock', dbclient: double('Redis', eval: 1))
  end

  # --- logging -----------------------------------------------------------------
  let(:log_lines) { [] }
  let(:logger) do
    instance_double(SemanticLogger::Logger).tap do |dbl|
      [:debug, :info, :warn, :error].each do |level|
        allow(dbl).to receive(level) do |message = nil, payload = nil|
          log_lines << [level, message, payload]
          true
        end
      end
    end
  end

  let(:frozen_now) { 1_800_000_123.75 }

  # Fields the chore must never change, in memory or in the datastore.
  ownership_field_names = [
    :verified, :verified_by_override, :resolving, :txt_validation_host, :txt_validation_value, :status
  ].freeze

  define_method(:ownership_fields) do |record|
    ownership_field_names.to_h { |field| [field, record.public_send(field)] }
  end

  def snapshot(addresses, cnames = [])
    described_class::DnsLookup::Snapshot.new(addresses: addresses, cnames: cnames)
  end

  def api_response(code, body = nil)
    instance_double(
      HTTParty::Response,
      code: code,
      success?: (200..299).cover?(code),
      parsed_response: body,
    )
  end

  # Same construction ApproximatedClient.handle_error_response uses.
  def response_error(message)
    HTTParty::ResponseError.new(message)
  end

  def not_found_error(name = display_domain)
    response_error("Could not find Virtual Host: #{name}")
  end

  # CustomDomain#init parses display_domain and raises on a blank one, so the
  # record is built with a valid name and the name under test assigned after.
  def build_domain(name, vhost_value, saved: saved_fields)
    Onetime::CustomDomain.new(
      display_domain: 'placeholder.example.com',
      vhost: vhost_value,
      vhost_fetch_failed_at: old_timestamp,
      updated: old_timestamp,
      verified: true,
      verified_by_override: true,
      resolving: true,
      txt_validation_host: '_onetime-challenge-abc123',
      txt_validation_value: 'txt-value-def456',
      status: 'active',
    ).tap do |record|
      record.display_domain = name
      allow(record).to receive(:save_fields) do |*fields|
        saved << fields
        true
      end
      allow(record).to receive(:save).and_return(true)
      allow(record).to receive(:still_stored_for_org?).and_return(true)
    end
  end

  def result_or_raise(result)
    raise result if result.is_a?(Exception)

    result
  end

  def call_swallowing_errors(record = domain)
    chore.call(record)
  rescue StandardError => ex
    ex
  end

  def logged(level)
    log_lines.select { |line| line[0] == level }
  end

  around do |example|
    env_names = [described_class::APPLY_ENV, described_class::TAKEN_OVER_ENV]
    saved_env = env_names.to_h { |name| [name, ENV.fetch(name, nil)] }
    env_names.each { |name| ENV.delete(name) }
    example.run
  ensure
    saved_env.each do |name, value|
      value.nil? ? ENV.delete(name) : ENV[name] = value
    end
  end

  before do
    allow(Onetime).to receive(:get_logger).and_call_original
    allow(Onetime).to receive(:get_logger).with('Chores').and_return(logger)
    allow(OT).to receive(:now).and_return(frozen_now)

    allow(resolver).to receive(:lookup) { |host| dns_answers.fetch(host) { snapshot([]) } }
    allow(client).to receive(:get_vhost_by_incoming_address) { |*_args| result_or_raise(get_result) }
    allow(client).to receive(:delete_vhost) { |*_args| result_or_raise(delete_result) }
    allow(Onetime::CustomDomain).to receive(:vhost_lock).and_return(name_lock)
  end

  # ------------------------------------------------------------------------
  # Shared examples
  # ------------------------------------------------------------------------

  shared_examples 'ownership fields untouched' do
    it 'never changes or persists verified, verified_by_override, resolving, TXT fields or status' do
      before_call = ownership_fields(domain)
      expect(before_call.values).to all(satisfy { |value| !value.nil? && value != false })

      call_swallowing_errors

      expect(ownership_fields(domain)).to eq(before_call)
      expect(saved_fields.flatten - [:vhost, :vhost_fetch_failed_at, :updated]).to be_empty
      expect(domain).not_to have_received(:save)
    end
  end

  shared_examples 'local vhost state kept' do
    it 'keeps vhost, vhost_fetch_failed_at and updated, and writes nothing' do
      call_swallowing_errors

      expect(domain.vhost).to eq(vhost)
      expect(domain.vhost_fetch_failed_at).to eq(old_timestamp)
      expect(domain.updated).to eq(old_timestamp)
      expect(domain).not_to have_received(:save_fields)
      expect(domain).not_to have_received(:save)
    end
  end

  shared_examples 'no Approximated API call' do
    it 'calls neither GET nor DELETE and never sleeps' do
      call_swallowing_errors

      expect(client).not_to have_received(:get_vhost_by_incoming_address)
      expect(client).not_to have_received(:delete_vhost)
      expect(sleeps).to be_empty
    end
  end

  shared_examples 'no DNS lookup' do
    it 'does not resolve anything' do
      call_swallowing_errors
      expect(resolver).not_to have_received(:lookup)
    end
  end

  shared_examples 'no DELETE' do
    it 'does not delete the remote vhost' do
      call_swallowing_errors
      expect(client).not_to have_received(:delete_vhost)
    end
  end

  # A guard that stops the chore before any Approximated API call.
  shared_examples 'a skip before the API' do
    it 'returns nil' do
      expect(chore.call(domain)).to be_nil
    end

    include_examples 'local vhost state kept'
    include_examples 'no Approximated API call'
    include_examples 'ownership fields untouched'
  end

  shared_examples 'local vhost state cleared' do
    it 'returns true' do
      expect(chore.call(domain)).to be true
    end

    it 'clears vhost and vhost_fetch_failed_at and refreshes updated' do
      chore.call(domain)

      expect(domain.vhost).to be_nil
      expect(domain.vhost_fetch_failed_at).to be_nil
      expect(domain.updated).to eq(frozen_now.to_i)
      expect(domain.updated).not_to eq(old_timestamp)
    end

    it 'persists exactly vhost, vhost_fetch_failed_at and updated via save_fields, never save' do
      chore.call(domain)

      expect(saved_fields).to eq([[:vhost, :vhost_fetch_failed_at, :updated]])
      expect(domain).not_to have_received(:save)
    end

    include_examples 'ownership fields untouched'
  end

  shared_examples 'a CleanupFailed error' do |message_pattern|
    it 'raises CleanupFailed' do
      expect { chore.call(domain) }.to raise_error(described_class::CleanupFailed, message_pattern)
    end

    it 'is a StandardError, so HousekeepingJob counts it and continues' do
      expect(described_class::CleanupFailed.ancestors).to include(StandardError)
    end

    include_examples 'local vhost state kept'
    include_examples 'ownership fields untouched'
  end

  # ------------------------------------------------------------------------
  # Registration
  # ------------------------------------------------------------------------

  describe 'chore registration' do
    let(:registered) { Onetime::CustomDomain.chores[chore_name] }

    it 'is registered on Onetime::CustomDomain as an instance of the class' do
      expect(Onetime::CustomDomain.chores).to have_key(chore_name)
      expect(registered).to be_an_instance_of(described_class)
      expect(described_class::CHORE_NAME).to eq(chore_name)
    end

    it 'is callable with one record' do
      expect(registered).to respond_to(:call)
      expect(registered.method(:call).arity).to eq(1)
    end

    # The nightly HousekeepingJob runs this instance. It must not have been
    # constructed in apply mode: nil defers to the environment variable.
    it 'is registered without an explicit apply flag' do
      expect(registered.instance_variable_get(:@apply)).to be_nil
    end

    it 'accepts only the literal value "apply" from the environment' do
      expect(described_class::APPLY_ENV).to eq('APPROXIMATED_VHOST_CLEANUP')
      expect(described_class::APPLY_VALUE).to eq('apply')
    end
  end

  # ------------------------------------------------------------------------
  # Default world sanity: proves the guard examples are not vacuous
  # ------------------------------------------------------------------------

  describe 'default world (every guard open)' do
    it 'checks the live vhost and then deletes it by API key and domain' do
      chore.call(domain)

      expect(client).to have_received(:get_vhost_by_incoming_address).with(api_key, display_domain).once
      expect(client).to have_received(:delete_vhost).with(api_key, display_domain).once
    end

    it 'resolves only the display domain when no proxy_host is configured' do
      chore.call(domain)
      expect(resolver).to have_received(:lookup).with(display_domain).once
    end

    it 'logs the removal at info with the domain and remote outcome' do
      chore.call(domain)

      expect(logged(:info)).to contain_exactly(
        [:info, 'Removed orphaned Approximated vhost',
         hash_including(chore: chore_name, domain: display_domain, domain_extid: domain.extid, remote: 'deleted')],
      )
    end

    include_examples 'local vhost state cleared'
  end

  describe 'name-scoped cleanup' do
    it 'skips provider deletion while another operation has the name lock' do
      allow(name_lock).to receive(:acquire).and_return(false)

      expect(chore.call(domain)).to be_nil
      expect(client).not_to have_received(:delete_vhost)
      expect(domain).not_to have_received(:save_fields)
    end

    it 'skips provider deletion if the stored record moved before cleanup' do
      allow(domain).to receive(:still_stored_for_org?).and_return(false)

      expect(chore.call(domain)).to be_nil
      expect(client).not_to have_received(:delete_vhost)
      expect(domain).not_to have_received(:save_fields)
    end
  end

  # ------------------------------------------------------------------------
  # Guard 1: vhost state
  # ------------------------------------------------------------------------

  describe '#vhost_state?' do
    {
      'nil' => [nil, false],
      'empty string' => ['', false],
      'whitespace' => ['   ', false],
      'empty JSON object' => ['{}', false],
      'padded empty JSON object' => [" {}\n", false],
      'JSON null' => ['null', false],
      'empty Hash' => [{}, false],
      'non-empty Hash' => [{ 'id' => 1 }, true],
      'JSON object string' => ['{"id":1,"incoming_address":"secrets.example.com"}', true],
      'JSON array string' => ['[1]', true],
      'garbage string' => ['not-json-at-all', true],
    }.each do |label, (value, expected)|
      it "is #{expected} for #{label}" do
        expect(chore.vhost_state?(build_domain(display_domain, value))).to be(expected)
      end
    end
  end

  describe 'no vhost state (silent skip)' do
    [nil, '', '   ', '{}', 'null', {}].each do |value|
      context "when vhost is #{value.inspect}" do
        let(:vhost) { value }

        it 'returns nil' do
          expect(chore.call(domain)).to be_nil
        end

        it 'logs nothing' do
          chore.call(domain)
          expect(log_lines).to be_empty
        end

        it 'reads neither config, features, DNS nor the API' do
          chore.call(domain)

          expect(resolver).not_to have_received(:lookup)
          expect(client).not_to have_received(:get_vhost_by_incoming_address)
          expect(client).not_to have_received(:delete_vhost)
          expect(features).not_to have_received(:api_key)
          expect(features).not_to have_received(:approximated?)
          expect(sleeps).to be_empty
        end

        it 'writes nothing' do
          chore.call(domain)

          expect(domain).not_to have_received(:save_fields)
          expect(domain).not_to have_received(:save)
          expect(domain.vhost_fetch_failed_at).to eq(old_timestamp)
        end

        include_examples 'ownership fields untouched'
      end
    end
  end

  describe 'vhost written by the Caddy on-demand TLS probe (not Approximated state)' do
    {
      'a JSON string' => '{"source":"tls_probe","has_ssl":true}',
      'a Hash' => { 'source' => 'tls_probe', 'has_ssl' => true },
    }.each do |label, value|
      context "when the probe blob is #{label}" do
        let(:vhost) { value }

        it 'is not vhost state' do
          expect(chore.vhost_state?(domain)).to be false
        end

        it 'is a silent skip with no DNS or API call and nothing written' do
          expect(chore.call(domain)).to be_nil

          expect(log_lines).to be_empty
          expect(resolver).not_to have_received(:lookup)
          expect(client).not_to have_received(:get_vhost_by_incoming_address)
          expect(client).not_to have_received(:delete_vhost)
          expect(domain.vhost).to eq(value)
          expect(domain).not_to have_received(:save_fields)
        end

        include_examples 'ownership fields untouched'
      end
    end

    context 'when a probe blob retains an Approximated cleanup marker' do
      let(:stored_vhost) do
        {
          'incoming_address' => display_domain,
          'source' => 'tls_probe',
          'status' => 'PENDING_SSL',
          'approximated_vhost_pending_cleanup' => true,
        }
      end

      it 'remains cleanup state and is deleted' do
        expect(chore.vhost_state?(domain)).to be true
        expect(chore.call(domain)).to be true
      end

      context 'when stored as a Hash' do
        let(:vhost) { stored_vhost }

        it 'remains cleanup state' do
          expect(chore.vhost_state?(domain)).to be true
        end
      end
    end

    context 'when an Approximated blob merely mentions tls_probe' do
      let(:stored_vhost) { { 'incoming_address' => display_domain, 'source' => 'other', 'note' => 'tls_probe' } }

      it 'is still vhost state and is deleted' do
        expect(chore.vhost_state?(domain)).to be true
        expect(chore.call(domain)).to be true
      end
    end
  end

  # Fails closed: content that is not a JSON object cannot say which hostname
  # the vhost was created for, so the rename guard cannot be evaluated.
  describe 'vhost state that does not parse to a Hash' do
    before do
      allow(OT).to receive(:le)
      allow(domain).to receive(:parse_vhost).and_call_original
    end

    {
      'a garbage string' => 'not-json-at-all',
      'truncated JSON' => '{"incoming_address":"secrets.example.com"',
      'a JSON array' => '[{"incoming_address":"secrets.example.com"}]',
      'a JSON string' => '"secrets.example.com"',
      'a JSON number' => '42',
      'JSON true' => 'true',
      'garbage that mentions tls_probe' => 'source: tls_probe (not json)',
    }.each do |label, value|
      context "when vhost is #{label}" do
        let(:vhost) { value }

        it 'counts as state but is not parseable and does not match' do
          expect(chore.vhost_state?(domain)).to be true
          expect(chore.vhost_parseable?(domain)).to be false
          expect(chore.vhost_matches_domain?(domain)).to be false
        end

        it 'logs one warn asking for manual review' do
          chore.call(domain)

          expect(log_lines).to eq(
            [[:warn,
              'Skipping: unparseable vhost data; needs manual review',
              { chore: chore_name, domain: display_domain, domain_extid: domain.extid }]],
          )
        end

        it 'does not go through CustomDomain#parse_vhost and its error log' do
          chore.call(domain)

          expect(domain).not_to have_received(:parse_vhost)
          expect(OT).not_to have_received(:le)
        end

        include_examples 'a skip before the API'
        include_examples 'no DNS lookup'
      end
    end

    context 'when the corrupt record is a dry run candidate otherwise' do
      let(:vhost) { 'not-json-at-all' }
      let(:apply) { false }

      it 'still warns instead of listing it as a deletion candidate' do
        chore.call(domain)
        expect(log_lines.map { |line| line[0] }).to eq([:warn])
      end
    end

    context 'when the strategy is still approximated' do
      let(:vhost) { 'not-json-at-all' }
      let(:strategy) { 'approximated' }

      it 'skips on the strategy guard without the warn' do
        chore.call(domain)
        expect(logged(:warn)).to be_empty
      end
    end

    context 'when vhost is a non-empty Hash without incoming_address' do
      let(:vhost) { { 'id' => 4242 } }

      it 'is parseable and proceeds to the delete' do
        expect(chore.vhost_parseable?(domain)).to be true
        expect(chore.call(domain)).to be true
        expect(client).to have_received(:delete_vhost).with(api_key, display_domain)
      end
    end

    context 'when vhost is a JSON object without incoming_address' do
      let(:vhost) { '{"id":4242}' }

      it 'is parseable and proceeds to the delete' do
        expect(chore.vhost_parseable?(domain)).to be true
        expect(chore.call(domain)).to be true
      end
    end
  end

  # ------------------------------------------------------------------------
  # Guard 2: display_domain
  # ------------------------------------------------------------------------

  describe 'blank display_domain' do
    [nil, '', '   '].each do |value|
      context "when display_domain is #{value.inspect}" do
        let(:domain) { build_domain(value, vhost) }

        it 'logs the skip at debug' do
          chore.call(domain)
          expect(log_lines).to eq(
            [[:debug, 'Skipping: record has no display_domain',
              { chore: chore_name, domain: value, domain_extid: domain.extid }]],
          )
        end

        include_examples 'a skip before the API'
        include_examples 'no DNS lookup'
      end
    end
  end

  describe 'display_domain normalization' do
    let(:domain) { build_domain('  Secrets.Example.COM ', vhost) }

    it 'resolves and deletes by the stripped, lowercased name' do
      expect(chore.call(domain)).to be true

      expect(resolver).to have_received(:lookup).with(display_domain)
      expect(client).to have_received(:get_vhost_by_incoming_address).with(api_key, display_domain)
      expect(client).to have_received(:delete_vhost).with(api_key, display_domain)
    end

    context 'with a Unicode display domain' do
      let(:display_domain) { 'bücher.example' }
      let(:a_label) { 'xn--bcher-kva.example' }
      let(:domain) { build_domain(display_domain, vhost) }
      let(:dns_answers) { { a_label => snapshot([elsewhere_ip]) } }

      it 'uses the A-label for DNS and the display name for the provider API' do
        expect(chore.call(domain)).to be true

        expect(resolver).to have_received(:lookup).with(a_label)
        expect(client).to have_received(:get_vhost_by_incoming_address).with(api_key, display_domain)
        expect(client).to have_received(:delete_vhost).with(api_key, display_domain)
      end
    end
  end

  # ------------------------------------------------------------------------
  # Guard 3: strategy
  # ------------------------------------------------------------------------

  describe '#strategy_permits_cleanup?' do
    ['approximated', 'Approximated', 'APPROXIMATED', '  approximated  ', nil, '', '   '].each do |value|
      context "when validation_strategy is #{value.inspect}" do
        let(:strategy) { value }

        it 'is false' do
          expect(chore.strategy_permits_cleanup?).to be false
        end

        it 'logs the skip at debug' do
          chore.call(domain)
          expect(logged(:debug).map { |line| line[1] })
            .to eq(['Skipping: strategy for this domain is approximated or not set'])
        end

        include_examples 'a skip before the API'
        include_examples 'no DNS lookup'
      end
    end

    %w[caddy_on_demand caddy passthrough Caddy_On_Demand].each do |value|
      context "when validation_strategy is #{value.inspect}" do
        let(:strategy) { value }

        it 'is true and the vhost is deleted' do
          expect(chore.strategy_permits_cleanup?).to be true
          expect(chore.call(domain)).to be true
          expect(client).to have_received(:delete_vhost).with(api_key, display_domain)
        end
      end
    end

    context 'when the config has no features.domains section' do
      let(:config) { { 'features' => {} } }

      it 'is false (no passthrough default)' do
        expect(chore.strategy_permits_cleanup?).to be false
      end

      include_examples 'a skip before the API'
    end

    context 'when the config says caddy but Features still reports approximated' do
      let(:features_approximated) { true }

      it 'is false' do
        expect(chore.strategy_permits_cleanup?).to be false
        expect(features).to have_received(:approximated?)
      end

      include_examples 'a skip before the API'
      include_examples 'no DNS lookup'
    end

    # ADR-015: the domain's own strategy decides before the system's.
    context 'when the domain has its own strategy' do
      context 'caddy_on_demand, while the system is still on approximated' do
        let(:strategy) { 'approximated' }
        let(:features_approximated) { true }

        before { domain.validation_strategy = 'caddy_on_demand' }

        it 'is true for that domain and false for the system' do
          expect(chore.strategy_permits_cleanup?(domain)).to be true
          expect(chore.strategy_permits_cleanup?).to be false
        end

        it 'deletes the vhost once DNS has moved' do
          expect(chore.call(domain)).to be true
          expect(client).to have_received(:delete_vhost).with(api_key, display_domain)
        end

        context 'and DNS still points at the cluster' do
          let(:dns_answers) { { display_domain => snapshot([cluster_ip]) } }

          it 'skips without calling the API' do
            expect(chore.call(domain)).to be_nil
            expect(client).not_to have_received(:delete_vhost)
          end
        end
      end

      context 'approximated, after the system has moved to caddy_on_demand' do
        before { domain.validation_strategy = 'approximated' }

        it 'is false for that domain and true for the system' do
          expect(chore.strategy_permits_cleanup?(domain)).to be false
          expect(chore.strategy_permits_cleanup?).to be true
        end

        include_examples 'a skip before the API'
        include_examples 'no DNS lookup'
      end

      # Stored spellings are read through the alias table, like the config.
      context 'stored as an alias or in another letter case' do
        it 'skips a domain stored as "Approximated" after the system has moved' do
          domain.validation_strategy = ' Approximated '

          expect(chore.call(domain)).to be_nil
          expect(client).not_to have_received(:delete_vhost)
        end

        context 'while the system is still on approximated' do
          let(:strategy) { 'approximated' }
          let(:features_approximated) { true }

          it 'deletes the vhost of a domain stored as "caddy"' do
            domain.validation_strategy = 'caddy'

            expect(chore.call(domain)).to be true
            expect(client).to have_received(:delete_vhost).with(api_key, display_domain)
          end
        end
      end

      context 'a value that is not an overridable strategy' do
        before { domain.validation_strategy = 'passthrough' }

        it 'falls back to the system strategy' do
          expect(chore.strategy_permits_cleanup?(domain)).to be true
          expect(chore.call(domain)).to be true
        end
      end
    end

    context 'when OT.conf is swapped' do
      it 'reads OT.conf: approximated blocks' do
        allow(OT).to receive(:conf)
          .and_return(OT::Config.wrap({ 'features' => { 'domains' => { 'validation_strategy' => 'approximated' } } }))

        expect(chore.strategy_permits_cleanup?).to be false
        expect(chore.call(domain)).to be_nil
        expect(client).not_to have_received(:delete_vhost)
      end

      it 'reads OT.conf: caddy_on_demand permits' do
        allow(OT).to receive(:conf)
          .and_return(OT::Config.wrap({ 'features' => { 'domains' => { 'validation_strategy' => 'caddy_on_demand' } } }))

        expect(chore.strategy_permits_cleanup?).to be true
      end

      it 'fails closed when OT.conf is not loaded' do
        allow(OT).to receive(:conf).and_return(nil)
        expect(chore.strategy_permits_cleanup?).to be false
      end
    end
  end

  # ------------------------------------------------------------------------
  # Guard 4: API key
  # ------------------------------------------------------------------------

  describe '#api_key_configured?' do
    [nil, '', '   '].each do |value|
      context "when the API key is #{value.inspect}" do
        let(:api_key) { value }

        it 'is false' do
          expect(chore.api_key_configured?).to be false
        end

        it 'logs the skip at debug' do
          chore.call(domain)
          expect(logged(:debug).map { |line| line[1] }).to eq(['Skipping: no Approximated API key configured'])
        end

        include_examples 'a skip before the API'
        include_examples 'no DNS lookup'
      end
    end

    it 'is true for a non-blank key' do
      expect(chore.api_key_configured?).to be true
    end
  end

  # ------------------------------------------------------------------------
  # Guard 5: stored incoming_address
  # ------------------------------------------------------------------------

  describe '#vhost_matches_domain?' do
    context 'when incoming_address is absent' do
      let(:stored_vhost) { { 'id' => 4242 } }

      it 'matches and the vhost is deleted' do
        expect(chore.vhost_matches_domain?(domain)).to be true
        expect(chore.call(domain)).to be true
      end
    end

    context 'when incoming_address is blank' do
      let(:stored_vhost) { { 'incoming_address' => '  ' } }

      it 'matches' do
        expect(chore.vhost_matches_domain?(domain)).to be true
      end
    end

    context 'when incoming_address differs only by case and padding' do
      let(:stored_vhost) { { 'incoming_address' => ' SECRETS.Example.Com ' } }

      it 'matches and the vhost is deleted' do
        expect(chore.vhost_matches_domain?(domain)).to be true
        expect(chore.call(domain)).to be true
        expect(client).to have_received(:delete_vhost).with(api_key, display_domain)
      end
    end

    context 'when the stored vhost is a Hash rather than a JSON string' do
      let(:vhost) { { 'incoming_address' => 'old-name.example.com' } }

      it 'does not match' do
        expect(chore.vhost_matches_domain?(domain)).to be false
      end
    end

    context 'when incoming_address names another hostname (renamed domain)' do
      let(:stored_vhost) { { 'id' => 4242, 'incoming_address' => 'old-name.example.com' } }

      it 'does not match' do
        expect(chore.vhost_matches_domain?(domain)).to be false
      end

      it 'logs the skip at warn, and only there' do
        chore.call(domain)

        expect(log_lines).to eq(
          [[:warn, 'Skipping: stored vhost belongs to another hostname',
            { chore: chore_name, domain: display_domain, domain_extid: domain.extid }]],
        )
      end

      it 'never sends the old hostname to the API' do
        chore.call(domain)
        expect(client).not_to have_received(:delete_vhost)
        expect(client).not_to have_received(:get_vhost_by_incoming_address)
      end

      include_examples 'a skip before the API'
      include_examples 'no DNS lookup'
    end
  end

  # ------------------------------------------------------------------------
  # Guard 6: DNS evidence
  # ------------------------------------------------------------------------

  describe '#dns_evidence' do
    shared_examples 'DNS evidence that blocks cleanup' do |expected|
      it "classifies as #{expected.inspect}" do
        expect(chore.dns_evidence(display_domain)).to eq(expected)
      end

      it 'logs the evidence at debug' do
        chore.call(domain)
        expect(log_lines).to eq(
          [[:debug, "Skipping: DNS evidence is #{expected}",
            { chore: chore_name, domain: display_domain, domain_extid: domain.extid }]],
        )
      end

      include_examples 'a skip before the API'
    end

    context 'with neither proxy_ip nor proxy_host configured' do
      let(:proxy_ip) { nil }
      let(:proxy_host) { nil }

      include_examples 'DNS evidence that blocks cleanup', :indeterminate
    end

    context 'with blank proxy_ip and proxy_host' do
      let(:proxy_ip) { '  ' }
      let(:proxy_host) { '' }

      include_examples 'DNS evidence that blocks cleanup', :indeterminate
    end

    context 'with a proxy_ip list that contains no valid address' do
      let(:proxy_ip) { 'not-an-ip, 999.1.1.1' }

      include_examples 'DNS evidence that blocks cleanup', :indeterminate
    end

    context 'when proxy_host does not resolve' do
      let(:proxy_ip) { nil }
      let(:proxy_host) { 'cluster.approximated.example' }

      include_examples 'DNS evidence that blocks cleanup', :indeterminate

      it 'does not go on to resolve the domain' do
        chore.dns_evidence(display_domain)

        expect(resolver).to have_received(:lookup).with(proxy_host)
        expect(resolver).not_to have_received(:lookup).with(display_domain)
      end
    end

    context 'when proxy_host does not resolve but proxy_ip is configured' do
      let(:proxy_host) { 'cluster.approximated.example' }

      # Fails closed: a known proxy_ip does not rescue a blind proxy_host.
      include_examples 'DNS evidence that blocks cleanup', :indeterminate
    end

    context 'when the domain has no address answer' do
      let(:dns_answers) { { display_domain => snapshot([]) } }

      include_examples 'DNS evidence that blocks cleanup', :indeterminate
    end

    context 'when the domain answers only with unparseable addresses' do
      let(:dns_answers) { { display_domain => snapshot(['garbage']) } }

      include_examples 'DNS evidence that blocks cleanup', :indeterminate
    end

    context 'when an A record matches proxy_ip' do
      let(:dns_answers) { { display_domain => snapshot([cluster_ip]) } }

      include_examples 'DNS evidence that blocks cleanup', :on_approximated
    end

    context 'when only one of several addresses is in the cluster' do
      let(:dns_answers) { { display_domain => snapshot([elsewhere_ip, cluster_ip]) } }

      include_examples 'DNS evidence that blocks cleanup', :on_approximated
    end

    context "when an address matches one of proxy_host's addresses" do
      let(:proxy_ip) { nil }
      let(:proxy_host) { 'cluster.approximated.example' }
      let(:dns_answers) do
        {
          proxy_host => snapshot(['203.0.113.20', '203.0.113.21']),
          display_domain => snapshot(['203.0.113.21']),
        }
      end

      include_examples 'DNS evidence that blocks cleanup', :on_approximated
    end

    context 'when an AAAA record matches proxy_ip in another case and compression' do
      let(:proxy_ip) { '2001:DB8:0:0:0:0:0:10' }
      let(:dns_answers) { { display_domain => snapshot(['2001:db8::10']) } }

      include_examples 'DNS evidence that blocks cleanup', :on_approximated
    end

    context 'when the domain CNAMEs to proxy_host (configured with case and trailing dot)' do
      let(:proxy_host) { 'Cluster.Approximated.Example.' }
      let(:dns_answers) do
        {
          'cluster.approximated.example' => snapshot([cluster_ip]),
          # Addresses differ from the ones we saw for proxy_host (geo / round
          # robin), so only the CNAME ties the domain to the cluster.
          display_domain => snapshot([elsewhere_ip], ['cluster.approximated.example']),
        }
      end

      include_examples 'DNS evidence that blocks cleanup', :on_approximated

      it 'looks proxy_host up lowercased and without the trailing dot' do
        chore.dns_evidence(display_domain)
        expect(resolver).to have_received(:lookup).with('cluster.approximated.example')
      end
    end

    context 'when proxy_ip lists several addresses, one of them invalid' do
      let(:proxy_ip) { "not-an-ip, #{cluster_ip} 203.0.113.11" }

      it 'does not raise and still classifies a cluster address' do
        expect(chore.classify_dns(snapshot(['203.0.113.11']), [cluster_ip, '203.0.113.11'], '')).to eq(:on_approximated)

        dns_answers[display_domain] = snapshot(['203.0.113.11'])
        expect(chore.dns_evidence(display_domain)).to eq(:on_approximated)
      end

      it 'does not raise and still classifies an outside address as moved' do
        expect(chore.dns_evidence(display_domain)).to eq(:moved)
      end
    end

    context 'when proxy_ip is an IPv4 CIDR range and the domain resolves inside it' do
      let(:proxy_ip) { '203.0.113.0/24' }
      let(:dns_answers) { { display_domain => snapshot(['203.0.113.77']) } }

      include_examples 'DNS evidence that blocks cleanup', :on_approximated
    end

    context 'when proxy_ip is an IPv4 CIDR range and the domain resolves just outside it' do
      let(:proxy_ip) { '203.0.113.0/25' }
      let(:dns_answers) { { display_domain => snapshot(['203.0.113.128']) } }

      it 'classifies as :moved and proceeds to the API' do
        expect(chore.dns_evidence(display_domain)).to eq(:moved)
        expect(chore.call(domain)).to be true
        expect(client).to have_received(:delete_vhost).with(api_key, display_domain)
      end
    end

    context 'when proxy_ip is an IPv6 CIDR range and the domain resolves inside it' do
      let(:proxy_ip) { '2001:DB8:ABCD::/48' }
      let(:dns_answers) { { display_domain => snapshot(['2001:db8:abcd:0:0:0:0:1']) } }

      include_examples 'DNS evidence that blocks cleanup', :on_approximated
    end

    context 'when proxy_ip is an IPv6 CIDR range and the domain resolves outside it' do
      let(:proxy_ip) { '2001:db8:abcd::/48' }
      let(:dns_answers) { { display_domain => snapshot(['2001:db8:abce::1']) } }

      it 'classifies as :moved' do
        expect(chore.dns_evidence(display_domain)).to eq(:moved)
      end
    end

    context 'when proxy_ip mixes a single address, a CIDR range and invalid entries' do
      let(:proxy_ip) { "#{cluster_ip}, 192.0.2.0/28 not-an-ip 10.0.0.0/99" }

      {
        'the single address' => ['203.0.113.10', :on_approximated],
        'an address inside the range' => ['192.0.2.15', :on_approximated],
        'the address after the range' => ['192.0.2.16', :moved],
        'a neighbour of the single address' => ['203.0.113.11', :moved],
      }.each do |label, (address, expected)|
        it "classifies #{label} as #{expected.inspect} without raising" do
          dns_answers[display_domain] = snapshot([address])
          expect(chore.dns_evidence(display_domain)).to eq(expected)
        end
      end
    end

    context 'when the cluster is IPv4 only and the domain answers with IPv6 as well' do
      let(:proxy_ip) { '0.0.0.0/0' }

      it 'compares within one address family and does not raise' do
        dns_answers[display_domain] = snapshot(['2001:db8::99'])
        expect(chore.dns_evidence(display_domain)).to eq(:moved)
      end

      it 'still matches the IPv4 answer' do
        dns_answers[display_domain] = snapshot(['2001:db8::99', elsewhere_ip])
        expect(chore.dns_evidence(display_domain)).to eq(:on_approximated)
      end
    end

    context "when proxy_host's addresses are combined with a proxy_ip range" do
      let(:proxy_ip) { '192.0.2.0/28' }
      let(:proxy_host) { 'cluster.approximated.example' }
      let(:dns_answers) do
        { proxy_host => snapshot(['203.0.113.20']), display_domain => snapshot(['192.0.2.3']) }
      end

      include_examples 'DNS evidence that blocks cleanup', :on_approximated
    end

    context 'when every address is outside the cluster' do
      let(:proxy_host) { 'cluster.approximated.example' }
      let(:dns_answers) do
        {
          proxy_host => snapshot(['203.0.113.20']),
          display_domain => snapshot([elsewhere_ip, '2001:db8::99'], ['edge.other-cdn.example']),
        }
      end

      it 'classifies as :moved and proceeds to the API' do
        expect(chore.dns_evidence(display_domain)).to eq(:moved)
        expect(chore.call(domain)).to be true
        expect(client).to have_received(:delete_vhost).with(api_key, display_domain)
      end
    end
  end

  describe 'edge takeover (APPROXIMATED_VHOST_CLEANUP_TAKEN_OVER)' do
    let(:proxy_host) { 'cluster.approximated.example' }
    let(:edge_ip) { '192.0.2.50' }
    let(:ingress_ip) { '203.0.113.11' }
    let(:proxy_ip) { "#{cluster_ip}, #{ingress_ip}" }
    let(:idle_data) { super().merge('last_monitored_unix' => frozen_now.to_i - 30) }

    it 'names the environment variable' do
      expect(described_class::TAKEN_OVER_ENV).to eq('APPROXIMATED_VHOST_CLEANUP_TAKEN_OVER')
    end

    context 'when proxy_host now points at this edge and the domain CNAMEs to it' do
      let(:dns_answers) do
        {
          # Only consulted when proxy_host is not taken over.
          proxy_host => snapshot([edge_ip]),
          display_domain => snapshot([edge_ip], [proxy_host]),
        }
      end

      context 'without the takeover list' do
        it 'still sees the cluster and skips' do
          expect(chore.dns_evidence(display_domain)).to eq(:on_approximated)
          expect(chore.call(domain)).to be_nil
          expect(client).not_to have_received(:delete_vhost)
        end
      end

      context 'with proxy_host listed (any case, trailing dot)' do
        let(:taken_over) { ['Cluster.Approximated.Example.'] }

        it 'requires both address families without resolving the listed proxy_host separately' do
          expect(chore.dns_evidence(display_domain)).to eq(:taken_over)
          expect(resolver).to have_received(:lookup).with(display_domain, require_complete: true)
          expect(resolver).not_to have_received(:lookup).with(proxy_host, any_args)
        end

        it 'deletes the idle vhost' do
          expect(chore.call(domain)).to be true
          expect(client).to have_received(:delete_vhost).with(api_key, display_domain).once
        end

        context 'when Approximated still reports the domain resolving' do
          let(:live_data) { idle_data.merge('is_resolving' => true) }

          it 'does not let is_resolving block the delete' do
            expect(chore.call(domain)).to be true
            expect(client).to have_received(:delete_vhost)
          end
        end

        {
          'ACTIVE_SSL_PROXIED' => { 'status' => 'ACTIVE_SSL_PROXIED' },
          'apx_hit true' => { 'apx_hit' => true },
          'apx_hit null' => { 'apx_hit' => nil },
          'a missing monitoring timestamp' => { 'last_monitored_unix' => nil },
          'a stale monitoring check' => { 'last_monitored_unix' => 1_700_000_000 },
          'status UNKNOWN' => { 'status' => 'UNKNOWN' },
        }.each do |label, change|
          context "when the live vhost is #{label}" do
            let(:live_data) { idle_data.merge(change) }

            it 'still does not delete' do
              expect(chore.call(domain)).to be_nil
              expect(client).not_to have_received(:delete_vhost)
              expect(saved_fields).to be_empty
            end
          end
        end

        context 'in a dry run' do
          let(:apply) { false }

          it 'reports an idle vhost after a read, without deleting or writing locally' do
            expect(chore.call(domain)).to be_nil
            expect(logged(:info).last[2]).to include(
              evidence: :taken_over, verdict: :idle, apx_hit: false,
              last_monitored_unix: idle_data['last_monitored_unix'],
            )
            expect(client).to have_received(:get_vhost_by_incoming_address).with(api_key, display_domain).once
            expect(client).not_to have_received(:delete_vhost)
            expect(saved_fields).to be_empty
          end

          context 'when the monitoring check is stale' do
            let(:live_data) { idle_data.merge('last_monitored_unix' => frozen_now.to_i - 301) }

            it 'reports an indeterminate verdict' do
              chore.call(domain)
              expect(logged(:info).last[2]).to include(evidence: :taken_over, verdict: :indeterminate)
              expect(client).not_to have_received(:delete_vhost)
              expect(saved_fields).to be_empty
            end
          end

          context 'when the provider reports that the vhost is gone' do
            let(:get_result) { api_response(404) }

            it 'reports the vhost gone and keeps the local record' do
              chore.call(domain)
              expect(logged(:info).last[2]).to include(evidence: :taken_over, verdict: :gone)
              expect(client).not_to have_received(:delete_vhost)
              expect(saved_fields).to be_empty
            end
          end
        end

        context 'when the domain is held on approximated (an ingress IP customer)' do
          let(:strategy) { 'caddy_on_demand' }

          before { domain.validation_strategy = 'approximated' }

          it 'is skipped by the strategy guard before any DNS lookup' do
            expect(chore.call(domain)).to be_nil
            expect(resolver).not_to have_received(:lookup)
          end
        end

        context 'when the domain points an A record at an address still in proxy_ip' do
          let(:dns_answers) { { display_domain => snapshot([ingress_ip]) } }

          it 'is still :on_approximated' do
            expect(chore.dns_evidence(display_domain)).to eq(:on_approximated)
            expect(chore.call(domain)).to be_nil
          end
        end

        context 'when the CNAME has an address still in proxy_ip' do
          let(:dns_answers) { { display_domain => snapshot([edge_ip, '2001:db8::11'], [proxy_host]) } }
          let(:proxy_ip) { super() + ', 2001:db8::11' }

          it 'is still :on_approximated when AAAA points to the cluster' do
            expect(chore.dns_evidence(display_domain)).to eq(:on_approximated)
            expect(chore.call(domain)).to be_nil
          end
        end
      end

      context 'with the list read from the environment' do
        let(:taken_over) { nil }

        it 'honors TAKEN_OVER_ENV' do
          ENV[described_class::TAKEN_OVER_ENV] = " #{proxy_host} ,"
          expect(chore.dns_evidence(display_domain)).to eq(:taken_over)
        end

        it 'is off when the variable is unset' do
          expect(chore.dns_evidence(display_domain)).to eq(:on_approximated)
        end
      end
    end

    context 'when only proxy_ip is listed and the domain still CNAMEs to proxy_host' do
      let(:taken_over) { [cluster_ip] }
      let(:dns_answers) do
        {
          proxy_host => snapshot([cluster_ip]),
          display_domain => snapshot([cluster_ip], [proxy_host]),
        }
      end

      it 'keeps the hostname guard until proxy_host is explicitly listed' do
        expect(chore.dns_evidence(display_domain)).to eq(:on_approximated)
        expect(chore.call(domain)).to be_nil
        expect(client).not_to have_received(:get_vhost_by_incoming_address)
      end
    end

    context 'when a proxy_ip address moved to this edge' do
      let(:proxy_host) { nil }
      let(:taken_over) { [cluster_ip] }

      context 'and the domain resolves only to it' do
        let(:dns_answers) { { display_domain => snapshot([cluster_ip]) } }
        let(:live_data) { idle_data.merge('is_resolving' => true) }

        it 'classifies as :taken_over and deletes despite is_resolving' do
          expect(chore.dns_evidence(display_domain)).to eq(:taken_over)
          expect(chore.call(domain)).to be true
        end
      end

      context 'when either address family fails to answer' do
        let(:dns_answers) { { display_domain => snapshot([]) } }

        it 'treats the lookup as indeterminate and skips the API' do
          expect(chore.dns_evidence(display_domain)).to eq(:indeterminate)
          expect(chore.call(domain)).to be_nil
          expect(client).not_to have_received(:get_vhost_by_incoming_address)
        end
      end

      context 'and the domain resolves to it and to an address still in proxy_ip' do
        let(:dns_answers) { { display_domain => snapshot([cluster_ip, ingress_ip]) } }

        it 'is :on_approximated' do
          expect(chore.dns_evidence(display_domain)).to eq(:on_approximated)
        end
      end

      context 'and the domain resolves to it and somewhere else' do
        let(:dns_answers) { { display_domain => snapshot([cluster_ip, elsewhere_ip]) } }
        let(:live_data) { idle_data.merge('is_resolving' => true) }

        it 'is :moved, so is_resolving still blocks' do
          expect(chore.dns_evidence(display_domain)).to eq(:moved)
          expect(chore.call(domain)).to be_nil
          expect(client).not_to have_received(:delete_vhost)
        end
      end
    end

    context 'when one address of a proxy_ip range moved to this edge' do
      let(:proxy_host) { nil }
      let(:proxy_ip) { '203.0.113.0/28' }
      let(:taken_over) { ['203.0.113.5'] }

      it 'counts that address as ours and the rest of the range as the cluster' do
        allow(resolver).to receive(:lookup).with(display_domain, require_complete: true)
          .and_return(snapshot(['203.0.113.5']))
        expect(chore.dns_evidence(display_domain)).to eq(:taken_over)

        allow(resolver).to receive(:lookup).with(display_domain, require_complete: true)
          .and_return(snapshot(['203.0.113.6']))
        expect(chore.dns_evidence(display_domain)).to eq(:on_approximated)
      end
    end

    context 'when every Approximated address is taken over' do
      let(:proxy_host) { nil }
      let(:proxy_ip) { cluster_ip }
      let(:taken_over) { [cluster_ip] }
      let(:dns_answers) { { display_domain => snapshot([elsewhere_ip]) } }

      it 'classifies a domain pointing elsewhere as :moved' do
        expect(chore.dns_evidence(display_domain)).to eq(:moved)
      end
    end

    context 'with entries that are not Approximated addresses' do
      let(:proxy_host) { nil }
      let(:proxy_ip) { cluster_ip }
      let(:taken_over) { ['other.example.net', elsewhere_ip, '203.0.113.0/24'] }
      let(:dns_answers) { { display_domain => snapshot([elsewhere_ip]) } }
      let(:live_data) { idle_data.merge('is_resolving' => true) }

      it 'ignores them, so the domain is merely :moved and is_resolving still blocks' do
        expect(chore.dns_evidence(display_domain)).to eq(:moved)
        expect(chore.call(domain)).to be_nil
        expect(client).not_to have_received(:delete_vhost)
      end

      it 'warns once per entry, not once per domain' do
        2.times { chore.dns_evidence(display_domain) }

        warnings = logged(:warn)
        expect(warnings.map { |line| line[2][:entry] })
          .to contain_exactly('other.example.net', elsewhere_ip, '203.0.113.0/24')
        expect(warnings.map { |line| line[1] }.uniq).to eq(
          ["Ignoring #{described_class::TAKEN_OVER_ENV} entry: it is neither proxy_host nor inside proxy_ip"],
        )
      end
    end

    context 'with no proxy_ip or proxy_host configured at all' do
      let(:proxy_host) { nil }
      let(:proxy_ip) { nil }
      let(:taken_over) { [cluster_ip] }
      let(:dns_answers) { { display_domain => snapshot([cluster_ip]) } }

      it 'stays :indeterminate (nothing to take over)' do
        expect(chore.dns_evidence(display_domain)).to eq(:indeterminate)
      end
    end
  end

  describe '#classify_dns' do
    it 'is :indeterminate for an empty cluster even when the domain resolves' do
      expect(chore.classify_dns(snapshot([elsewhere_ip]), [], '')).to eq(:indeterminate)
    end

    it 'ignores CNAMEs when no proxy_host is configured' do
      expect(chore.classify_dns(snapshot([elsewhere_ip], ['']), [cluster_ip], '')).to eq(:moved)
    end

    it 'is :moved when addresses and CNAMEs are all foreign' do
      expect(chore.classify_dns(snapshot([elsewhere_ip], ['other.example']), [cluster_ip], 'cluster.example'))
        .to eq(:moved)
    end
  end

  describe 'DnsLookup#lookup' do
    let(:dns) { instance_double(Resolv::DNS) }
    let(:lookup) { described_class::DnsLookup.new }

    before do
      allow(Resolv::DNS).to receive(:open).and_yield(dns)
      allow(dns).to receive(:timeouts=)
    end

    it 'queries the rooted name and normalizes addresses and CNAMEs' do
      allow(dns).to receive(:getaddresses).with('secrets.example.com.')
        .and_return([Resolv::IPv4.create('198.51.100.7'), Resolv::IPv6.create('2001:db8::1')])
      allow(dns).to receive(:getresources)
        .with('secrets.example.com.', Resolv::DNS::Resource::IN::CNAME)
        .and_return([Resolv::DNS::Resource::IN::CNAME.new(Resolv::DNS::Name.create('Edge.Example.NET.'))])

      result = lookup.lookup(' secrets.example.com. ')

      expect(result.addresses.map(&:downcase)).to eq(['198.51.100.7', '2001:db8::1'])
      expect(result.cnames).to eq(['edge.example.net'])
      expect(dns).to have_received(:timeouts=).with(described_class::DnsLookup::TIMEOUTS)
    end

    it 'returns an empty snapshot instead of raising when the resolver fails' do
      allow(dns).to receive(:getaddresses).and_raise(Resolv::ResolvError, 'no answer')
      allow(OT).to receive(:ld)

      result = lookup.lookup('secrets.example.com')

      expect(result.addresses).to eq([])
      expect(result.cnames).to eq([])
    end

    it 'returns no evidence for a takeover when either address family fails' do
      strict_resolver = instance_double(Onetime::DomainValidation::AddressResolver)
      allow(Onetime::DomainValidation::AddressResolver).to receive(:new).and_return(strict_resolver)
      allow(strict_resolver).to receive(:lookup_complete).with(display_domain)
        .and_raise(Onetime::DomainValidation::AddressResolver::NoReplyError)
      allow(OT).to receive(:ld)

      expect(lookup.lookup(display_domain, require_complete: true)).to eq(snapshot([]))
      expect(Resolv::DNS).not_to have_received(:open)
    end
  end

  # ------------------------------------------------------------------------
  # Guard 7: dry run
  # ------------------------------------------------------------------------

  describe 'dry run' do
    shared_examples 'a dry run' do
      it 'logs the candidate at info, naming the domain and how to apply' do
        chore.call(domain)

        expect(log_lines).to eq(
          [[:info, 'Dry run: DNS has moved off Approximated; vhost is a deletion candidate',
            {
              chore: chore_name,
              domain: display_domain,
              domain_extid: domain.extid,
              evidence: :moved,
              apply_with: 'APPROXIMATED_VHOST_CLEANUP=apply',
            }]],
        )
      end

      it 'reaches the gate only after the DNS check' do
        chore.call(domain)
        expect(resolver).to have_received(:lookup).with(display_domain)
      end

      include_examples 'a skip before the API'
    end

    context 'with apply: false' do
      let(:apply) { false }

      include_examples 'a dry run'
    end

    context 'with apply: false while the environment says apply' do
      let(:apply) { false }

      before { ENV[apply_env] = 'apply' }

      include_examples 'a dry run'
    end

    # Only the literal `true` applies; a truthy non-boolean must not delete.
    {
      "'false'" => 'false',
      "'true'" => 'true',
      "'apply'" => 'apply',
      '1' => 1,
      ':apply' => :apply,
      'an arbitrary object' => Object.new.freeze,
    }.each do |label, value|
      context "with apply: #{label}" do
        let(:apply) { value }

        include_examples 'a dry run'
      end

      context "with apply: #{label} while the environment says apply" do
        let(:apply) { value }

        before { ENV[apply_env] = 'apply' }

        include_examples 'a dry run'
      end
    end

    context 'with apply: nil and the environment variable unset' do
      let(:apply) { nil }

      before { ENV.delete(apply_env) }

      include_examples 'a dry run'
    end

    ['true', '1', 'yes', 'APPLY', 'Apply', 'apply ', ' apply', ''].each do |value|
      context "with apply: nil and #{described_class::APPLY_ENV}=#{value.inspect}" do
        let(:apply) { nil }

        before { ENV[apply_env] = value }

        include_examples 'a dry run'
      end
    end

    context 'with apply: nil and the environment variable set to "apply"' do
      let(:apply) { nil }

      before { ENV[apply_env] = 'apply' }

      it 'deletes the vhost' do
        expect(chore.call(domain)).to be true
        expect(client).to have_received(:delete_vhost).with(api_key, display_domain).once
      end

      include_examples 'local vhost state cleared'
    end

    context 'with apply: true and the environment variable unset' do
      let(:apply) { true }

      it 'deletes the vhost' do
        expect(ENV.key?(apply_env)).to be false
        expect(chore.call(domain)).to be true
      end
    end
  end

  # ------------------------------------------------------------------------
  # Guard 8: live vhost check (apply mode)
  # ------------------------------------------------------------------------

  describe '#classify_live_vhost' do
    {
      'idle (ACTIVE_SSL, not resolving, no hits)' =>
        [{ 'status' => 'ACTIVE_SSL', 'is_resolving' => false, 'apx_hit' => false }, :idle],
      'idle without an apx_hit key' => [{ 'status' => 'PENDING', 'is_resolving' => false }, :idle],
      'ACTIVE_SSL_PROXIED even when not resolving' =>
        [{ 'status' => 'ACTIVE_SSL_PROXIED', 'is_resolving' => false, 'apx_hit' => false }, :serving],
      'is_resolving true' => [{ 'status' => 'ACTIVE_SSL', 'is_resolving' => true }, :serving],
      'apx_hit true' => [{ 'status' => 'ACTIVE_SSL', 'is_resolving' => false, 'apx_hit' => true }, :serving],
      'status UNKNOWN' => [{ 'status' => 'UNKNOWN', 'is_resolving' => false }, :indeterminate],
      'status UNKNOWN while resolving' => [{ 'status' => 'UNKNOWN', 'is_resolving' => true }, :indeterminate],
      'blank status' => [{ 'status' => '', 'is_resolving' => false }, :indeterminate],
      'missing status' => [{ 'is_resolving' => false }, :indeterminate],
      'is_resolving nil' => [{ 'status' => 'ACTIVE_SSL', 'is_resolving' => nil, 'apx_hit' => false }, :indeterminate],
      'is_resolving as the string "false"' =>
        [{ 'status' => 'ACTIVE_SSL', 'is_resolving' => 'false' }, :indeterminate],
      'nil data' => [nil, :indeterminate],
      'Array data' => [[{ 'status' => 'ACTIVE_SSL', 'is_resolving' => false }], :indeterminate],
      'String data' => ['ACTIVE_SSL', :indeterminate],
    }.each do |label, (data, expected)|
      it "is #{expected.inspect} for #{label}" do
        expect(chore.classify_live_vhost(data)).to eq(expected)
      end
    end

    context 'with ignore_resolving: true' do
      {
        'missing apx_hit' => [{ 'status' => 'ACTIVE_SSL', 'is_resolving' => nil }, :indeterminate],
        'ACTIVE_SSL_PROXIED' => [{ 'status' => 'ACTIVE_SSL_PROXIED', 'is_resolving' => false }, :serving],
        'apx_hit true' => [{ 'status' => 'ACTIVE_SSL', 'is_resolving' => true, 'apx_hit' => true }, :serving],
        'status UNKNOWN' => [{ 'status' => 'UNKNOWN', 'is_resolving' => false }, :indeterminate],
        'nil data' => [nil, :indeterminate],
      }.each do |label, (data, expected)|
        it "is #{expected.inspect} for #{label}" do
          expect(chore.classify_live_vhost(data, ignore_resolving: true)).to eq(expected)
        end
      end

      it 'accepts an explicit false at the five-minute boundary regardless of is_resolving' do
        data = idle_data.merge('is_resolving' => nil, 'last_monitored_unix' => frozen_now.to_i - 300)
        expect(chore.classify_live_vhost(data, ignore_resolving: true)).to eq(:idle)
      end

      it 'skips a future monitoring timestamp' do
        data = idle_data.merge('last_monitored_unix' => frozen_now.to_i + 1)
        expect(chore.classify_live_vhost(data, ignore_resolving: true)).to eq(:indeterminate)
      end
    end
  end

  describe 'live vhost check' do
    shared_examples 'a live vhost that is not deleted' do |verdict, status|
      it 'returns nil' do
        expect(chore.call(domain)).to be_nil
      end

      it 'asks Approximated once and does not DELETE' do
        chore.call(domain)

        expect(client).to have_received(:get_vhost_by_incoming_address).with(api_key, display_domain).once
        expect(client).not_to have_received(:delete_vhost)
      end

      it 'logs the verdict and remote status at info' do
        chore.call(domain)

        expect(log_lines).to eq(
          [[:info, 'Skipping: DNS has moved but Approximated does not report the vhost idle',
            {
              chore: chore_name,
              domain: display_domain,
              domain_extid: domain.extid,
              verdict: verdict,
              status: status,
            }]],
        )
      end

      include_examples 'local vhost state kept'
      include_examples 'ownership fields untouched'
    end

    context 'when the vhost is ACTIVE_SSL_PROXIED' do
      let(:live_data) { idle_data.merge('status' => 'ACTIVE_SSL_PROXIED') }

      include_examples 'a live vhost that is not deleted', :serving, 'ACTIVE_SSL_PROXIED'
    end

    context 'when the vhost status is UNKNOWN' do
      let(:live_data) { idle_data.merge('status' => 'UNKNOWN') }

      include_examples 'a live vhost that is not deleted', :indeterminate, 'UNKNOWN'
    end

    context 'when the vhost status is blank' do
      let(:live_data) { idle_data.merge('status' => '') }

      include_examples 'a live vhost that is not deleted', :indeterminate, ''
    end

    context 'when is_resolving is true' do
      let(:live_data) { idle_data.merge('is_resolving' => true) }

      include_examples 'a live vhost that is not deleted', :serving, 'ACTIVE_SSL'
    end

    context 'when is_resolving is nil' do
      let(:live_data) { idle_data.merge('is_resolving' => nil) }

      include_examples 'a live vhost that is not deleted', :indeterminate, 'ACTIVE_SSL'
    end

    context 'when apx_hit is true' do
      let(:live_data) { idle_data.merge('apx_hit' => true) }

      include_examples 'a live vhost that is not deleted', :serving, 'ACTIVE_SSL'
    end

    context 'when data is not a Hash' do
      let(:live_data) { ['unexpected'] }

      include_examples 'a live vhost that is not deleted', :indeterminate, nil
    end

    context 'when the response body has no data key' do
      let(:get_result) { api_response(200, { 'unexpected' => true }) }

      include_examples 'a live vhost that is not deleted', :indeterminate, nil
    end

    context 'when the response body is not a Hash' do
      let(:get_result) { api_response(200, '<html>gateway</html>') }

      include_examples 'a live vhost that is not deleted', :indeterminate, nil
    end

    shared_examples 'a vhost that is already gone' do
      it 'does not DELETE' do
        chore.call(domain)

        expect(client).to have_received(:get_vhost_by_incoming_address).with(api_key, display_domain).once
        expect(client).not_to have_received(:delete_vhost)
      end

      it 'logs the removal as already gone' do
        chore.call(domain)

        expect(log_lines).to eq(
          [[:info, 'Removed orphaned Approximated vhost',
            { chore: chore_name, domain: display_domain, domain_extid: domain.extid, remote: 'already gone' }]],
        )
      end

      include_examples 'local vhost state cleared'
    end

    context 'when GET raises the not-found ResponseError' do
      let(:get_result) { not_found_error }

      include_examples 'a vhost that is already gone'
    end

    context 'when GET returns 404' do
      let(:get_result) { api_response(404, { 'error' => 'not found' }) }

      include_examples 'a vhost that is already gone'
    end

    context 'when GET returns 500' do
      let(:get_result) { api_response(500, nil) }

      include_examples 'a CleanupFailed error', 'vhost status check for secrets.example.com returned 500'
      include_examples 'no DELETE'
    end

    context 'when GET returns 429' do
      let(:get_result) { api_response(429, nil) }

      include_examples 'a CleanupFailed error', /returned 429/
      include_examples 'no DELETE'
    end

    context 'when GET returns a 2xx other than 200' do
      let(:get_result) { api_response(204, nil) }

      include_examples 'a CleanupFailed error', /returned 204/
      include_examples 'no DELETE'
    end

    context 'when GET raises the invalid-key ResponseError' do
      let(:get_result) { response_error('Invalid API key') }

      include_examples 'a CleanupFailed error',
        'vhost status check for secrets.example.com failed: Invalid API key'
      include_examples 'no DELETE'
    end

    [Net::OpenTimeout.new('execution expired'), SocketError.new('getaddrinfo: nodename nor servname provided')]
      .each do |error|
      context "when GET raises #{error.class}" do
        let(:get_result) { error }

        it 'propagates the error unwrapped' do
          expect { chore.call(domain) }.to raise_error(error.class, error.message)
        end

        include_examples 'local vhost state kept'
        include_examples 'no DELETE'
        include_examples 'ownership fields untouched'
      end
    end
  end

  # ------------------------------------------------------------------------
  # Guard 9: DELETE
  # ------------------------------------------------------------------------

  describe 'delete' do
    [200, 204].each do |code|
      context "when DELETE returns #{code}" do
        let(:delete_result) { api_response(code, nil) }

        it 'issues exactly one DELETE with the API key and domain' do
          chore.call(domain)
          expect(client).to have_received(:delete_vhost).with(api_key, display_domain).once
        end

        include_examples 'local vhost state cleared'
      end
    end

    context 'when DELETE raises the not-found ResponseError' do
      let(:delete_result) { not_found_error }

      it 'logs the removal' do
        chore.call(domain)
        expect(logged(:info).map { |line| line[1] }).to eq(['Removed orphaned Approximated vhost'])
      end

      include_examples 'local vhost state cleared'
    end

    context 'when DELETE returns 404' do
      let(:delete_result) { api_response(404, nil) }

      include_examples 'local vhost state cleared'
    end

    context 'when DELETE returns 429' do
      let(:delete_result) { api_response(429, nil) }

      include_examples 'a CleanupFailed error', 'vhost delete for secrets.example.com returned 429'
    end

    context 'when DELETE returns 500' do
      let(:delete_result) { api_response(500, nil) }

      include_examples 'a CleanupFailed error', 'vhost delete for secrets.example.com returned 500'

      it 'logs no removal' do
        call_swallowing_errors
        expect(log_lines).to be_empty
      end
    end

    context 'when DELETE raises the invalid-key ResponseError (401)' do
      let(:delete_result) { response_error('Invalid API key') }

      include_examples 'a CleanupFailed error', 'vhost delete for secrets.example.com failed: Invalid API key'
    end

    [Net::OpenTimeout.new('execution expired'), SocketError.new('getaddrinfo: nodename nor servname provided')]
      .each do |error|
      context "when DELETE raises #{error.class}" do
        let(:delete_result) { error }

        it 'propagates the error unwrapped' do
          expect { chore.call(domain) }.to raise_error(error.class, error.message)
        end

        include_examples 'local vhost state kept'
        include_examples 'ownership fields untouched'
      end
    end
  end

  # ------------------------------------------------------------------------
  # Idempotency
  # ------------------------------------------------------------------------

  describe 'idempotency' do
    it 'is a silent no-op on the second call after a successful removal' do
      expect(chore.call(domain)).to be true

      calls_after_first = {
        get: 1, delete: 1, lookups: 1, logs: log_lines.size, saves: saved_fields.size, sleeps: sleeps.size
      }

      expect(chore.call(domain)).to be_nil

      expect(client).to have_received(:get_vhost_by_incoming_address).exactly(calls_after_first[:get]).times
      expect(client).to have_received(:delete_vhost).exactly(calls_after_first[:delete]).times
      expect(resolver).to have_received(:lookup).exactly(calls_after_first[:lookups]).times
      expect(log_lines.size).to eq(calls_after_first[:logs])
      expect(saved_fields.size).to eq(calls_after_first[:saves])
      expect(sleeps.size).to eq(calls_after_first[:sleeps])
    end

    it 'retries the whole sequence after a failed delete' do
      responses = [api_response(500, nil), api_response(200, nil)]
      allow(client).to receive(:delete_vhost) { |*_args| responses.shift }

      expect { chore.call(domain) }.to raise_error(described_class::CleanupFailed)
      expect(domain.vhost).to eq(vhost)

      expect(chore.call(domain)).to be true
      expect(domain.vhost).to be_nil
      expect(client).to have_received(:delete_vhost).twice
    end
  end

  # ------------------------------------------------------------------------
  # Pacing
  # ------------------------------------------------------------------------

  describe 'pacing' do
    it 'sleeps once after the GET and once after the DELETE' do
      chore.call(domain)
      expect(sleeps).to eq([0.5, 0.5])
    end

    it 'uses the configured pause' do
      described_class.new(
        client: client,
        resolver: resolver,
        features: features,
        apply: true,
        pause: 2,
        sleeper: sleeper,
      ).call(domain)

      expect(sleeps).to eq([2, 2])
    end

    it 'defaults the pause to API_PAUSE' do
      described_class.new(
        client: client, resolver: resolver, features: features, apply: true, sleeper: sleeper,
      ).call(domain)

      expect(sleeps).to eq([described_class::API_PAUSE, described_class::API_PAUSE])
    end

    context 'when the vhost is already gone' do
      let(:get_result) { not_found_error }

      it 'sleeps once, for the GET' do
        chore.call(domain)
        expect(sleeps).to eq([0.5])
      end
    end

    context 'when the GET fails' do
      let(:get_result) { api_response(500, nil) }

      it 'still sleeps once' do
        call_swallowing_errors
        expect(sleeps).to eq([0.5])
      end
    end

    context 'when the GET raises a transport error' do
      let(:get_result) { Net::OpenTimeout.new('execution expired') }

      it 'still sleeps once' do
        call_swallowing_errors
        expect(sleeps).to eq([0.5])
      end
    end

    context 'when the DELETE fails' do
      let(:delete_result) { SocketError.new('connection reset') }

      it 'sleeps once per API call' do
        call_swallowing_errors
        expect(sleeps).to eq([0.5, 0.5])
      end
    end

    context 'when the live vhost is still serving' do
      let(:live_data) { idle_data.merge('is_resolving' => true) }

      it 'sleeps once, for the GET' do
        chore.call(domain)
        expect(sleeps).to eq([0.5])
      end
    end

    [0, 0.0, nil, -1].each do |value|
      context "with pause: #{value.inspect}" do
        let(:pause) { value }

        it 'makes the API calls without sleeping' do
          expect(chore.call(domain)).to be true
          expect(client).to have_received(:delete_vhost).once
          expect(sleeps).to be_empty
        end
      end
    end

    it 'falls back to Kernel#sleep when no sleeper is injected' do
      allow(Kernel).to receive(:sleep)

      # Kernel.method(:sleep) is captured per call, after the stub above.
      described_class.new(
        client: client, resolver: resolver, features: features, apply: true, pause: 0.25,
      ).call(domain)

      expect(Kernel).to have_received(:sleep).with(0.25).twice
    end
  end

  # ------------------------------------------------------------------------
  # Secrecy
  # ------------------------------------------------------------------------

  describe 'API key secrecy' do
    # One scenario per log line / error message the chore can produce.
    scenarios = {
      'successful delete' => {},
      'already gone' => { get_result: -> { not_found_error } },
      'still serving' => { live_data: -> { idle_data.merge('status' => 'ACTIVE_SSL_PROXIED') } },
      'GET 500' => { get_result: -> { api_response(500, nil) } },
      'GET invalid key' => { get_result: -> { response_error('Invalid API key') } },
      'DELETE 500' => { delete_result: -> { api_response(500, nil) } },
      'DELETE invalid key' => { delete_result: -> { response_error('Invalid API key') } },
      'dry run' => { apply: -> { false } },
      'renamed domain' => { stored_vhost: -> { { 'incoming_address' => 'old-name.example.com' } } },
      'corrupt vhost data' => { vhost: -> { 'not-json-at-all' } },
      'DNS still on cluster' => { dns_answers: -> { { display_domain => snapshot([cluster_ip]) } } },
      'strategy still approximated' => { strategy: -> { 'approximated' } },
    }

    scenarios.each do |label, overrides|
      context "when #{label}" do
        overrides.each { |name, value| let(name) { instance_exec(&value) } }

        it 'keeps the key out of every log line and error message' do
          outcome = call_swallowing_errors
          output  = log_lines.inspect
          output += outcome.message if outcome.is_a?(StandardError)

          expect(output).not_to be_empty
          expect(output).to include(display_domain)
          expect(output).not_to include(api_key)
        end
      end
    end

    it 'does pass the key to the client (the examples above are not vacuous)' do
      chore.call(domain)
      expect(client).to have_received(:delete_vhost).with(api_key, anything)
    end
  end

  # ------------------------------------------------------------------------
  # Sweep through HousekeepingJob
  # ------------------------------------------------------------------------

  describe 'HousekeepingJob sweep' do
    let(:job) { Onetime::Jobs::Scheduled::HousekeepingJob }

    let(:names) do
      {
        idle_first: 'first.sweep.example.com',
        delete_fails: 'broken.sweep.example.com',
        idle_after_failure: 'after.sweep.example.com',
        still_on_cluster: 'pointed.sweep.example.com',
        no_state: 'clean.sweep.example.com',
        corrupt: 'corrupt.sweep.example.com',
      }
    end

    let(:records) do
      names.to_h do |key, name|
        state = { no_state: nil, corrupt: 'not-json-at-all' }.fetch(key) { JSON.generate('incoming_address' => name) }
        [key, build_domain(name, state)]
      end
    end

    let(:dns_answers) do
      names.to_h { |key, name| [name, snapshot([key == :still_on_cluster ? cluster_ip : elsewhere_ip])] }
    end

    let(:instances) { instance_double(Onetime::CustomDomain.instances.class) }

    # The registered instance talks to the real API and resolver, so the sweep
    # runs with the injected one in its place. Swapped in a before/after pair
    # because the doubles do not exist outside the example lifecycle.
    before do
      @registered_chore                        = Onetime::CustomDomain.chores[chore_name]
      Onetime::CustomDomain.chores[chore_name] = chore
    end

    after do
      Onetime::CustomDomain.chores[chore_name] = @registered_chore
    end

    before do
      # No datastore: the job iterates `instances.each_record`.
      yielder = allow(instances).to receive(:each_record)
      records.each_value { |record| yielder.and_yield(record) }
      allow(Onetime::CustomDomain).to receive(:instances).and_return(instances)

      allow(client).to receive(:get_vhost_by_incoming_address) do |_key, name|
        api_response(200, { 'data' => idle_data.merge('incoming_address' => name) })
      end
      allow(client).to receive(:delete_vhost) do |_key, name|
        api_response(name == names[:delete_fails] ? 500 : 200, nil)
      end
      allow(OT).to receive(:le)
    end

    it 'counts modified and errored records and keeps going after a CleanupFailed' do
      report = job.perform(Onetime::CustomDomain, chore_name)

      expect(report).to eq(
        model: 'Onetime::CustomDomain',
        scanned: 6,
        chores: { chore_name => { modified: 2, errors: 1 } },
      )
    end

    it 'clears only the records whose remote vhost was removed' do
      job.perform('Onetime::CustomDomain', chore_name.to_s)

      expect(records[:idle_first].vhost).to be_nil
      expect(records[:idle_after_failure].vhost).to be_nil
      expect(records[:delete_fails].vhost).to eq(JSON.generate('incoming_address' => names[:delete_fails]))
      expect(records[:still_on_cluster].vhost).to eq(JSON.generate('incoming_address' => names[:still_on_cluster]))
      expect(saved_fields).to eq([[:vhost, :vhost_fetch_failed_at, :updated]] * 2)
    end

    it 'deletes exactly the moved domains, the failing one included' do
      job.perform(Onetime::CustomDomain, chore_name)

      expect(client).to have_received(:delete_vhost).exactly(3).times
      expect(client).not_to have_received(:delete_vhost).with(anything, names[:still_on_cluster])
      expect(client).not_to have_received(:delete_vhost).with(anything, names[:no_state])
      expect(client).not_to have_received(:delete_vhost).with(anything, names[:corrupt])
      expect(records[:corrupt].vhost).to eq('not-json-at-all')
    end

    it 'reports the failure through OT.le without the API key' do
      job.perform(Onetime::CustomDomain, chore_name)

      expect(OT).to have_received(:le).once.with(
        a_string_including(records[:delete_fails].identifier, "chore=#{chore_name}", 'returned 500')
          .and(satisfy { |line| !line.include?(api_key) }),
      )
    end

    it 'runs as a dry run sweep when apply is off: nothing modified, nothing called' do
      Onetime::CustomDomain.chores[chore_name] = described_class.new(
        client: client,
        resolver: resolver,
        features: features,
        apply: false,
        pause: pause,
        sleeper: sleeper,
      )

      report = job.perform(Onetime::CustomDomain, chore_name)

      expect(report[:chores][chore_name]).to eq(modified: 0, errors: 0)
      expect(client).not_to have_received(:get_vhost_by_incoming_address)
      expect(client).not_to have_received(:delete_vhost)
      expect(logged(:info).map { |line| line[2][:domain] })
        .to contain_exactly(names[:idle_first], names[:delete_fails], names[:idle_after_failure])
    end
  end
end
