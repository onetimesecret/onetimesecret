# spec/unit/onetime/jobs/publisher_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'onetime/jobs/publisher'
require 'onetime/operations/validate_sender_domain'

RSpec.describe Onetime::Jobs::Publisher do
  describe 'class methods' do
    it 'responds to enqueue_email' do
      expect(described_class).to respond_to(:enqueue_email)
    end

    it 'responds to enqueue_email_raw' do
      expect(described_class).to respond_to(:enqueue_email_raw)
    end

    # The delayed path published to a queue nothing consumed (#4844).
    it 'has no schedule_email' do
      expect(described_class).not_to respond_to(:schedule_email)
    end
  end

  describe 'instance methods' do
    subject(:publisher) { described_class.new }

    it 'responds to enqueue_email' do
      expect(publisher).to respond_to(:enqueue_email)
    end

    it 'responds to publish' do
      expect(publisher).to respond_to(:publish)
    end
  end

  describe 'constants' do
    it 'defines FALLBACK_STRATEGIES with valid options' do
      expect(described_class::FALLBACK_STRATEGIES).to eq(%i[async_thread sync sync_raise raise none])
    end

    it 'defines DEFAULT_FALLBACK as :async_thread' do
      expect(described_class::DEFAULT_FALLBACK).to eq(:async_thread)
    end
  end

  describe '#publish with RabbitMQ' do
    subject(:publisher) { described_class.new }

    # The example installs a pool double in the global; clear it so the
    # double does not reach a later example that publishes.
    after do
      $rmq_channel_pool = nil
    end

    it 'includes message_id in UUID format when publishing' do
      mock_channel = instance_double(Bunny::Channel)
      mock_exchange = instance_double(Bunny::Exchange)
      mock_channel_pool = instance_double(ConnectionPool)

      allow(mock_channel_pool).to receive(:with).and_yield(mock_channel)
      allow(mock_channel).to receive(:default_exchange).and_return(mock_exchange)
      allow(mock_exchange).to receive(:publish)

      $rmq_channel_pool = mock_channel_pool

      publisher.publish('test.queue', { data: 'test' })

      expect(mock_exchange).to have_received(:publish) do |_payload, options|
        expect(options[:message_id]).to match(/^[0-9a-f-]{36}$/)
      end
    end
  end

  # ==========================================================================
  # Sentry Distributed Tracing Tests
  # ==========================================================================
  # These tests verify that Sentry trace headers are correctly extracted
  # from the current request context and included in published messages
  # for distributed tracing across RabbitMQ message boundaries.
  # ==========================================================================

  describe 'trace header propagation' do
    subject(:publisher) { described_class.new }

    let(:mock_channel) { instance_double(Bunny::Channel) }
    let(:mock_exchange) { instance_double(Bunny::Exchange) }
    let(:mock_channel_pool) { instance_double(ConnectionPool) }

    before do
      allow(mock_channel_pool).to receive(:with).and_yield(mock_channel)
      allow(mock_channel).to receive(:default_exchange).and_return(mock_exchange)
      allow(mock_exchange).to receive(:publish)
      $rmq_channel_pool = mock_channel_pool

      # Stub Sentry module for tests if not defined
      unless defined?(Sentry)
        stub_const('Sentry', Module.new do
          def self.initialized?
            false
          end

          def self.get_current_scope
            nil
          end

          def self.get_trace_propagation_headers
            nil
          end
        end)
      end
    end

    after do
      $rmq_channel_pool = nil
    end

    context 'when Sentry has active trace context' do
      let(:trace_headers) do
        {
          'sentry-trace' => '00-abcd1234-5678ef90-01',
          'baggage' => 'sentry-environment=production,sentry-release=1.0.0'
        }
      end

      before do
        allow(Onetime::Jobs::TracePropagation).to receive(:extract_trace_headers).and_return(trace_headers)
      end

      it 'includes sentry-trace header in published message headers' do
        publisher.publish('test.queue', { data: 'test' })

        expect(mock_exchange).to have_received(:publish) do |_payload, options|
          expect(options[:headers]['sentry-trace']).to eq('00-abcd1234-5678ef90-01')
        end
      end

      it 'includes baggage header in published message headers' do
        publisher.publish('test.queue', { data: 'test' })

        expect(mock_exchange).to have_received(:publish) do |_payload, options|
          expect(options[:headers]['baggage']).to eq('sentry-environment=production,sentry-release=1.0.0')
        end
      end

      it 'merges trace headers with schema version header' do
        publisher.publish('test.queue', { data: 'test' })

        expect(mock_exchange).to have_received(:publish) do |_payload, options|
          headers = options[:headers]
          expect(headers['x-schema-version']).to eq(Onetime::Jobs::QueueConfig::CURRENT_SCHEMA_VERSION)
          expect(headers['sentry-trace']).not_to be_nil
          expect(headers['baggage']).not_to be_nil
        end
      end

      it 'propagates trace headers via enqueue_email' do
        publisher.enqueue_email(:secret_link, { secret_key: 'abc' })

        expect(mock_exchange).to have_received(:publish) do |_payload, options|
          expect(options[:headers]['sentry-trace']).to eq('00-abcd1234-5678ef90-01')
        end
      end

      it 'propagates trace headers via enqueue_email_raw' do
        raw_email = { to: 'test@example.com', from: 'noreply@example.com', subject: 'Test', body: 'Hello' }
        publisher.enqueue_email_raw(raw_email)

        expect(mock_exchange).to have_received(:publish) do |_payload, options|
          expect(options[:headers]['sentry-trace']).to eq('00-abcd1234-5678ef90-01')
        end
      end
    end

    context 'when Sentry has no active trace context' do
      before do
        allow(Onetime::Jobs::TracePropagation).to receive(:extract_trace_headers).and_return({})
      end

      it 'publishes message without trace headers' do
        publisher.publish('test.queue', { data: 'test' })

        expect(mock_exchange).to have_received(:publish) do |_payload, options|
          expect(options[:headers]).not_to have_key('sentry-trace')
          expect(options[:headers]).not_to have_key('baggage')
        end
      end

      it 'still includes schema version header' do
        publisher.publish('test.queue', { data: 'test' })

        expect(mock_exchange).to have_received(:publish) do |_payload, options|
          expect(options[:headers]['x-schema-version']).to eq(Onetime::Jobs::QueueConfig::CURRENT_SCHEMA_VERSION)
        end
      end
    end

    context 'when Sentry is not initialized' do
      before do
        allow(Sentry).to receive(:initialized?).and_return(false)
        # Let the actual module handle this - it should return empty hash
        allow(Onetime::Jobs::TracePropagation).to receive(:extract_trace_headers).and_call_original
      end

      it 'publishes message successfully without trace headers' do
        expect {
          publisher.publish('test.queue', { data: 'test' })
        }.not_to raise_error

        expect(mock_exchange).to have_received(:publish) do |_payload, options|
          # Schema version should still be present
          expect(options[:headers]['x-schema-version']).not_to be_nil
        end
      end
    end
  end

  describe '#enqueue_email without RabbitMQ' do
    subject(:publisher) { described_class.new }

    before do
      $rmq_channel_pool = nil
    end

    context 'with fallback: :sync' do
      it 'falls back to synchronous email delivery' do
        allow(Onetime::Mail).to receive(:deliver)

        publisher.enqueue_email(:welcome, { email: 'test@example.com' }, fallback: :sync)

        expect(Onetime::Mail).to have_received(:deliver).with(:welcome, { email: 'test@example.com' }, locale: 'en', sender_config: nil)
      end

      # Regression for #3486: a :sync delivery failure (e.g. unreachable SMTP)
      # must not raise out of the publisher. The caller has already persisted
      # its record, so blocking-and-delivering should degrade gracefully rather
      # than 500 the request. Contrast with :raise, which propagates.
      context 'when synchronous delivery fails' do
        let(:delivery_error) do
          Onetime::Mail::DeliveryError.new('SMTP unreachable', transient: true)
        end

        before do
          allow(Onetime::Mail).to receive(:deliver).and_raise(delivery_error)
        end

        it 'does not raise to the caller' do
          expect {
            publisher.enqueue_email(:welcome, { email: 'test@example.com' }, fallback: :sync)
          }.not_to raise_error
        end

        it 'returns false (fallback used, not queued)' do
          result = publisher.enqueue_email(:welcome, { email: 'test@example.com' }, fallback: :sync)

          expect(result).to be false
        end

        it 'routes the failure to out-of-band reporting (log + Sentry)' do
          # Stubbed as a no-op so the assertion is independent of Sentry/logger
          # state in the test env; the helper's contents are exercised separately.
          allow(publisher).to receive(:report_delivery_failure)

          publisher.enqueue_email(:welcome, { email: 'test@example.com' }, fallback: :sync)

          expect(publisher).to have_received(:report_delivery_failure).with(delivery_error, :templated, :sync)
        end
      end

      # A skipped message is an expected outcome here, not a failure to report:
      # an install can run with delivery turned off.
      it 'does not report a message that the mailer skipped' do
        allow(Onetime::Mail).to receive(:deliver).and_return(nil)
        allow(publisher).to receive(:report_delivery_failure)

        expect(publisher.enqueue_email(:welcome, { email: 'test@example.com' }, fallback: :sync)).to be false
        expect(publisher).not_to have_received(:report_delivery_failure)
      end

      # Narrowed rescue (PR #3545 review): only Onetime::Mail::DeliveryError is
      # swallowed. A non-delivery error (e.g. a template bug) is a programming
      # fault and must propagate so it surfaces in dev/test/CI instead of the
      # request silently "succeeding".
      it 'propagates a non-delivery error instead of swallowing it' do
        allow(Onetime::Mail).to receive(:deliver).and_raise(NoMethodError.new("undefined method 'foo'"))

        expect {
          publisher.enqueue_email(:welcome, { email: 'test@example.com' }, fallback: :sync)
        }.to raise_error(NoMethodError)
      end
    end

    context 'with fallback: :sync_raise' do
      it 'returns true when synchronous delivery succeeds' do
        allow(Onetime::Mail).to receive(:deliver).and_return('250 OK')

        result = publisher.enqueue_email(:welcome, { email: 'test@example.com' }, fallback: :sync_raise)

        expect(result).to be true
        expect(Onetime::Mail).to have_received(:deliver)
      end

      # The logger backend answers with NotTransmitted: the link is in the log.
      it 'returns true when a backend that does not transmit handled the message' do
        handled = Onetime::Mail::Delivery::NotTransmitted.new(reason: 'log_only', response: nil)
        allow(Onetime::Mail).to receive(:deliver).and_return(handled)

        expect(publisher.enqueue_email(:welcome, { email: 'test@example.com' }, fallback: :sync_raise)).to be true
      end

      # nil is how the mailer reports a suppressed recipient or delivery that
      # is turned off. It read as sent (!5188, MR5188-R3).
      it 'returns false when the mailer skipped the message', :aggregate_failures do
        allow(Onetime::Mail).to receive_messages(deliver: nil, deliver_raw: nil)

        expect(publisher.enqueue_email(:welcome, { email: 'test@example.com' }, fallback: :sync_raise)).to be false
        expect(
          publisher.enqueue_email_raw({ to: 'test@example.com', subject: 's', body: 'b' }, fallback: :sync_raise),
        ).to be false
      end

      it 'raises a delivery error when synchronous delivery fails' do
        allow(Onetime::Mail).to receive(:deliver)
          .and_raise(Onetime::Mail::DeliveryError.new('SMTP unreachable', transient: true))

        expect {
          publisher.enqueue_email(:welcome, { email: 'test@example.com' }, fallback: :sync_raise)
        }.to raise_error(Onetime::Mail::DeliveryError, 'SMTP unreachable')
      end
    end

    context 'with fallback: :async_thread (default)' do
      it 'spawns a thread for email delivery' do
        delivered = Concurrent::AtomicBoolean.new(false)
        allow(Onetime::Mail).to receive(:deliver) { delivered.make_true }

        # Default fallback spawns a thread
        publisher.enqueue_email(:welcome, { email: 'test@example.com' })

        # Wait for thread to complete with timeout
        Timeout.timeout(5) { sleep 0.05 until delivered.true? }

        expect(Onetime::Mail).to have_received(:deliver).with(:welcome, { email: 'test@example.com' }, locale: 'en', sender_config: nil)
      end
    end

    context 'with fallback: :none' do
      it 'does not attempt to send email' do
        allow(Onetime::Mail).to receive(:deliver)

        publisher.enqueue_email(:welcome, { email: 'test@example.com' }, fallback: :none)

        expect(Onetime::Mail).not_to have_received(:deliver)
      end
    end

    context 'with fallback: :raise' do
      it 'raises DeliveryError' do
        expect {
          publisher.enqueue_email(:welcome, { email: 'test@example.com' }, fallback: :raise)
        }.to raise_error(Onetime::Mail::DeliveryError, /RabbitMQ unavailable/)
      end
    end

    context 'with invalid fallback strategy' do
      it 'raises ArgumentError' do
        expect {
          publisher.enqueue_email(:welcome, { email: 'test@example.com' }, fallback: :invalid)
        }.to raise_error(ArgumentError, /Invalid fallback strategy/)
      end
    end
  end

  describe '#enqueue_email_raw without RabbitMQ' do
    subject(:publisher) { described_class.new }

    before do
      $rmq_channel_pool = nil
    end

    let(:raw_email) { { to: 'test@example.com', from: 'noreply@example.com', subject: 'Test', body: 'Hello' } }

    context 'with fallback: :sync' do
      it 'falls back to synchronous raw email delivery' do
        allow(Onetime::Mail).to receive(:deliver_raw)

        publisher.enqueue_email_raw(raw_email, fallback: :sync)

        expect(Onetime::Mail).to have_received(:deliver_raw).with(raw_email, sender_config: nil)
      end

      # Regression for #3486: the Rodauth delivery hook uses enqueue_email_raw
      # with fallback: :sync. An unreachable SMTP host must not surface as a 500.
      it 'does not raise when synchronous raw delivery fails' do
        allow(Onetime::Mail).to receive(:deliver_raw)
          .and_raise(Onetime::Mail::DeliveryError.new('SMTP unreachable', transient: true))

        result = nil
        expect {
          result = publisher.enqueue_email_raw(raw_email, fallback: :sync)
        }.not_to raise_error
        expect(result).to be false
      end
    end
  end

  # ==========================================================================
  # Fallback Delivery Reporting Tests
  # ==========================================================================
  # report_delivery_failure is the shared log + Sentry sink for the best-effort
  # :sync and :async_thread strategies. It must record the failure without
  # raising, and only touch Sentry when it is initialized.
  # ==========================================================================

  describe '#report_delivery_failure' do
    subject(:publisher) { described_class.new }

    let(:error) { Onetime::Mail::DeliveryError.new('SMTP unreachable', transient: true) }
    let(:logger_double) { double('logger', error: nil) }

    before do
      allow(publisher).to receive(:logger).and_return(logger_double)
      # Sentry is require: false; ensure a constant exists with the methods we
      # stub (self-methods so verify_partial_doubles is satisfied). Default to
      # not-initialized for determinism across environments.
      stub_const('Sentry', Module.new do
        def self.initialized?; end

        def self.capture_exception(_exception); end
      end)
      allow(Sentry).to receive(:initialized?).and_return(false)
      allow(Sentry).to receive(:capture_exception)
    end

    it 'logs the failure at error level and does not raise' do
      expect {
        publisher.send(:report_delivery_failure, error, :templated, :sync)
      }.not_to raise_error

      expect(logger_double).to have_received(:error).with(
        'Fallback email delivery failed',
        hash_including(mode: :sync, email_type: :templated, error: 'SMTP unreachable')
      )
    end

    it 'does not capture to Sentry when it is not initialized' do
      publisher.send(:report_delivery_failure, error, :templated, :sync)

      expect(Sentry).not_to have_received(:capture_exception)
    end

    context 'when Sentry is initialized' do
      let(:scope) { double('Sentry::Scope', set_tags: nil, set_context: nil) }

      before do
        allow(Sentry).to receive(:initialized?).and_return(true)
        allow(Sentry).to receive(:capture_exception).and_yield(scope)
      end

      it 'captures the exception with component tags and email context' do
        publisher.send(:report_delivery_failure, error, :raw, :async_thread)

        expect(Sentry).to have_received(:capture_exception).with(error)
        expect(scope).to have_received(:set_tags).with(component: 'jobs.publisher', fallback: :async_thread)
        expect(scope).to have_received(:set_context).with('email_delivery', { email_type: :raw })
      end
    end
  end

  # ==========================================================================
  # Domain ID Threading Tests
  # ==========================================================================
  # These tests verify that domain_id is correctly included in published
  # message payloads and threaded through to fallback delivery paths.
  # ==========================================================================

  describe 'domain_id threading' do
    subject(:publisher) { described_class.new }

    describe '#enqueue_email with RabbitMQ' do
      let(:mock_channel) { instance_double(Bunny::Channel) }
      let(:mock_exchange) { instance_double(Bunny::Exchange) }
      let(:mock_channel_pool) { instance_double(ConnectionPool) }

      before do
        allow(mock_channel_pool).to receive(:with).and_yield(mock_channel)
        allow(mock_channel).to receive(:default_exchange).and_return(mock_exchange)
        allow(mock_exchange).to receive(:publish)
        $rmq_channel_pool = mock_channel_pool
      end

      after do
        $rmq_channel_pool = nil
      end

      it 'includes domain_id in published message payload when provided' do
        publisher.enqueue_email(:secret_link, { secret_key: 'abc' }, domain_id: 'dom_xyz789')

        expect(mock_exchange).to have_received(:publish) do |payload_json, _options|
          payload = JSON.parse(payload_json, symbolize_names: true)
          expect(payload[:domain_id]).to eq('dom_xyz789')
          expect(payload[:template]).to eq('secret_link')
          expect(payload[:data]).to eq({ secret_key: 'abc' })
        end
      end

      it 'includes nil domain_id when not provided (backward compat)' do
        publisher.enqueue_email(:secret_link, { secret_key: 'abc' })

        expect(mock_exchange).to have_received(:publish) do |payload_json, _options|
          payload = JSON.parse(payload_json, symbolize_names: true)
          expect(payload[:domain_id]).to be_nil
        end
      end

      it 'includes domain_id in raw email payload' do
        raw_email = { to: 'user@example.com', from: 'noreply@example.com', subject: 'Test', body: 'Body' }
        publisher.enqueue_email_raw(raw_email, domain_id: 'dom_raw123')

        expect(mock_exchange).to have_received(:publish) do |payload_json, _options|
          payload = JSON.parse(payload_json, symbolize_names: true)
          expect(payload[:domain_id]).to eq('dom_raw123')
          expect(payload[:raw]).to be true
        end
      end
    end

    describe 'fallback delivery with domain_id' do
      before do
        $rmq_channel_pool = nil
      end

      context 'with fallback: :sync and domain_id' do
        it 'loads sender_config and passes it to Mail.deliver' do
          mock_config = instance_double(
            Onetime::CustomDomain::MailerConfig,
            domain_id: 'dom_fallback',
            from_address: 'custom@fallback.example.com',
            enabled?: true,
            verified?: true
          )
          allow(Onetime::CustomDomain::MailerConfig)
            .to receive(:find_by_domain_id)
            .with('dom_fallback')
            .and_return(mock_config)
          allow(Onetime::Mail).to receive(:deliver)

          publisher.enqueue_email(:welcome, { email: 'test@example.com' }, fallback: :sync, domain_id: 'dom_fallback')

          expect(Onetime::Mail).to have_received(:deliver).with(:welcome, { email: 'test@example.com' }, locale: 'en', sender_config: mock_config)
        end
      end

      context 'with fallback: :sync and no domain_id' do
        it 'passes nil sender_config to Mail.deliver' do
          allow(Onetime::Mail).to receive(:deliver)

          publisher.enqueue_email(:welcome, { email: 'test@example.com' }, fallback: :sync)

          expect(Onetime::Mail).to have_received(:deliver).with(:welcome, { email: 'test@example.com' }, locale: 'en', sender_config: nil)
        end
      end

      context 'with fallback: :sync for raw email with domain_id' do
        it 'loads sender_config and passes it to Mail.deliver_raw' do
          mock_config = instance_double(
            Onetime::CustomDomain::MailerConfig,
            domain_id: 'dom_rawfb',
            from_address: 'custom@rawfb.example.com',
            enabled?: true,
            verified?: true
          )
          allow(Onetime::CustomDomain::MailerConfig)
            .to receive(:find_by_domain_id)
            .with('dom_rawfb')
            .and_return(mock_config)
          allow(Onetime::Mail).to receive(:deliver_raw)

          raw_email = { to: 'user@example.com', from: 'noreply@example.com', subject: 'Test', body: 'Body' }
          publisher.enqueue_email_raw(raw_email, fallback: :sync, domain_id: 'dom_rawfb')

          expect(Onetime::Mail).to have_received(:deliver_raw).with(raw_email, sender_config: mock_config)
        end
      end
    end

    # Every enqueue site puts the recipient's locale in the template data;
    # templates read it from the `locale:` argument. The fallback path used to
    # drop it, so with jobs disabled (the default install) every templated
    # email rendered in English. It must lift the locale out exactly the way
    # EmailWorker#deliver_templated_email does.
    describe 'fallback delivery locale' do
      before do
        $rmq_channel_pool = nil
        allow(Onetime::Mail).to receive(:deliver)
      end

      it 'renders the template in the locale carried by the payload' do
        publisher.enqueue_email(:welcome, { email: 'test@example.com', locale: 'de' }, fallback: :sync)

        expect(Onetime::Mail).to have_received(:deliver)
          .with(:welcome, { email: 'test@example.com' }, locale: 'de', sender_config: nil)
      end

      it 'accepts a string locale key and strips surrounding whitespace' do
        publisher.enqueue_email(:welcome, { email: 'test@example.com', 'locale' => ' fr ' }, fallback: :sync)

        expect(Onetime::Mail).to have_received(:deliver)
          .with(:welcome, { email: 'test@example.com' }, locale: 'fr', sender_config: nil)
      end

      it 'falls back to the configured default locale when the payload locale is blank' do
        allow(OT).to receive(:default_locale).and_return('es')

        publisher.enqueue_email(:welcome, { email: 'test@example.com', locale: '' }, fallback: :sync)

        expect(Onetime::Mail).to have_received(:deliver)
          .with(:welcome, { email: 'test@example.com' }, locale: 'es', sender_config: nil)
      end

      it 'leaves the caller-supplied data hash untouched' do
        data = { email: 'test@example.com', locale: 'de' }

        publisher.enqueue_email(:welcome, data, fallback: :sync)

        expect(data).to eq(email: 'test@example.com', locale: 'de')
      end
    end
  end

  # Jobs disabled (no RabbitMQ pool): the sender-domain checks run inline and
  # must reach the same conclusions the workers do. Writes go through
  # MailerConfig.record_job_result!, stubbed to yield the same double as the
  # stored record; `writes` captures what it was assigned.
  describe 'inline sender-domain checks without RabbitMQ' do
    subject(:publisher) { described_class.new }

    let(:writes) { {} }
    let(:dns_results) { double('dns_check_results', :value= => nil) }
    let(:written_fields) do
      [:dns_verified, :dns_check_status, :dns_check_completed_at, :provider_check_status,
       :provider_check_completed_at, :updated]
    end
    let(:mailer_config) do
      cfg = double(
        'MailerConfig',
        domain_id: 'dom_inline', from_address: 'sender@example.com', effective_provider: 'ses',
        dns_check_results: dns_results, derive_verification_status: nil, assign_sender_domain_proof: nil
      )
      written_fields.each do |field|
        allow(cfg).to receive(:"#{field}=") { |value| writes[field] = value }
      end
      cfg
    end

    before do
      $rmq_channel_pool = nil
      require 'onetime/models/custom_domain/mailer_config'
      require 'onetime/mail/sender_strategies'
      require 'onetime/operations/validate_sender_domain'
      allow(Onetime::CustomDomain).to receive(:find_by_identifier)
        .with('dom_inline').and_return(instance_double(Onetime::CustomDomain, identifier: 'dom_inline'))
      allow(Onetime::CustomDomain::MailerConfig).to receive(:find_by_domain_id).with('dom_inline').and_return(mailer_config)
      allow(Onetime::CustomDomain::MailerConfig).to receive(:record_job_result!)
        .with('dom_inline', 'sender@example.com', any_args) { |*_args, &block| [mailer_config, block.call(mailer_config)] }
    end

    describe '#enqueue_dns_record_check' do
      let(:strategy) { double('SenderStrategy') }

      before do
        allow(Onetime::Mail::SenderStrategies).to receive(:for_provider).with('ses').and_return(strategy)
      end

      # [].all? is true. An unprovisioned domain (no records yet) used to be
      # marked dns_verified here while DnsRecordCheckWorker said the opposite.
      it 'does not mark an empty record set as verified' do
        allow(strategy).to receive(:check_dns_records).and_return({ records: [] })

        publisher.enqueue_dns_record_check('dom_inline')

        expect(writes[:dns_verified]).to be(false)
        expect(writes[:dns_check_status]).to eq('completed')
        expect(dns_results).to have_received(:value=).with([])
      end

      it 'marks verified only when every checked record matched' do
        allow(strategy).to receive(:check_dns_records).and_return(
          { records: [{ 'value_matches' => true }, { 'value_matches' => true }] },
        )

        publisher.enqueue_dns_record_check('dom_inline')

        expect(writes[:dns_verified]).to be(true)
      end

      it 'marks unverified when any record did not match' do
        allow(strategy).to receive(:check_dns_records).and_return(
          { records: [{ 'value_matches' => true }, { 'value_matches' => false }] },
        )

        publisher.enqueue_dns_record_check('dom_inline')

        expect(writes[:dns_verified]).to be(false)
      end

      it 'leaves the outcome unknown when a record got no answer and none was wrong' do
        allow(strategy).to receive(:check_dns_records).and_return(
          { records: [{ 'value_matches' => true }, { 'value_matches' => false, 'error' => 'timeout' }] },
        )

        publisher.enqueue_dns_record_check('dom_inline')

        expect(writes).to include(dns_verified: nil, dns_check_status: 'completed')
      end
    end

    # The stored record is a real (unsaved) MailerConfig and both checks run
    # as they do for a request: only the lookups are stubbed.
    describe 'the status the config reads after an inline request' do
      let(:status_before) { 'verified' }
      let(:mailer_config) do
        Onetime::CustomDomain::MailerConfig.new(
          domain_id: 'dom_inline', from_address: 'sender@example.com', provider: 'ses',
          verification_status: status_before, verified_at: '100',
          dns_check_status: 'queued', provider_check_status: 'queued'
        )
      end
      let(:dns_facts) { [{ 'value_matches' => true }] }
      let(:validated_records) { [{ verified: true }] }
      let(:provider_answer) { { verified: true, status: 'verified' } }
      let(:sender_strategy) do
        double('SenderStrategy',
          check_dns_records: { records: dns_facts }, check_provider_verification_status: provider_answer)
      end

      before do
        require 'onetime/operations/check_provider_verification'
        # The proof of the sender domain has its own spec (sender_domain_proof_spec.rb).
        allow(mailer_config).to receive(:sender_domain_proven?).and_return(true)
        allow(mailer_config).to receive_messages(dns_check_results: dns_results, provider_dns_data: double(value: {}, :value= => nil))
        allow(Onetime::Mail::SenderStrategies).to receive(:for_provider).with('ses').and_return(sender_strategy)
        allow(Onetime::Mail::Mailer).to receive(:provider_credentials).with('ses')
          .and_return('access_key_id' => 'a', 'secret_access_key' => 'b', 'region' => 'c')
        allow(Onetime::DomainValidation::SenderStrategies::SenderStrategy).to receive(:for_provider)
          .and_return(double('ValidationStrategy', verify_dns_records: validated_records))
        allow_any_instance_of(Onetime::Operations::ValidateSenderDomain).to receive(:check_dns_rate_limit!).and_return({ remaining: 9 })
      end

      def request
        publisher.enqueue_dns_record_check('dom_inline')
        publisher.enqueue_domain_validation('dom_inline')
        mailer_config.verification_status
      end

      it 'is verified when both checks pass' do
        expect(request).to eq('verified')
      end

      context 'when a nameserver did not answer' do
        let(:dns_facts) { [{ 'value_matches' => false, 'error' => 'timeout' }] }

        it('stays verified for a verified sender') { expect(request).to eq('verified') }

        context 'when the DNS validation found a mismatch' do
          let(:validated_records) { [{ verified: false }] }

          it('is failed for a verified sender') { expect(request).to eq('failed') }
        end

        context 'when the sender was never verified' do
          let(:status_before) { 'pending' }

          it('is failed') { expect(request).to eq('failed') }
        end
      end

      context 'when the provider could not be asked' do
        let(:provider_answer) { { verified: nil, status: 'error', message: 'HTTP 503' } }

        it('stays verified for a verified sender') { expect(request).to eq('verified') }
      end

      # SES TEMPORARY_FAILURE
      context 'when the provider cannot determine the status' do
        let(:provider_answer) { { verified: nil, undetermined: true, status: 'temporary_failure', message: 'not completed' } }

        it('stays verified for a verified sender') { expect(request).to eq('verified') }

        context 'when the sender was never verified' do
          let(:status_before) { 'pending' }

          it('is failed') { expect(request).to eq('failed') }
        end
      end

      context 'when the validation is rate limited' do
        before do
          allow_any_instance_of(Onetime::Operations::ValidateSenderDomain).to receive(:check_dns_rate_limit!)
            .and_raise(Onetime::LimitExceeded.new('DNS verification rate limit exceeded.', retry_after: 60))
        end

        it('stays verified for a verified sender') { expect(request).to eq('verified') }
      end

      context 'when a record is missing' do
        let(:dns_facts) { [{ 'value_matches' => false }] }

        it('is failed for a verified sender') { expect(request).to eq('failed') }
      end

      # The DNS record check was requested too, and its result was dropped:
      # the domain moved, or the sender address changed, while it ran. The
      # DNS validation does not stand in for it.
      context 'when the DNS record check left no result' do
        def request
          publisher.enqueue_domain_validation('dom_inline')
          mailer_config.verification_status
        end

        {
          'the provider says verified' => { verified: true, status: 'verified' },
          'the provider could not be asked' => { verified: nil, status: 'error', message: 'HTTP 503' },
        }.each do |answer, result|
          context "when #{answer}" do
            let(:provider_answer) { result }

            it 'stays verified for a verified sender, with the time it was verified', :aggregate_failures do
              expect(request).to eq('verified')
              expect(mailer_config.verified_at).to eq('100')
            end

            context 'when the sender was never verified' do
              let(:status_before) { 'pending' }

              it 'is failed', :aggregate_failures do
                expect(request).to eq('failed')
                expect(mailer_config.verified_at.to_s).to eq('')
              end
            end
          end
        end
      end

      # A call without the DNS record check: the status is settled from the
      # DNS validation and the provider check alone.
      context 'when no DNS record check ran alongside' do
        def request
          mailer_config.dns_check_status = nil
          publisher.enqueue_domain_validation('dom_inline')
          mailer_config.verification_status
        end

        context 'when the DNS validation got no answer' do
          let(:validated_records) { [{ verified: false, error_type: 'timeout' }] }

          it 'stays verified for a verified sender, with the time it was verified' do
            expect(request).to eq('verified')
            expect(mailer_config.verified_at).to eq('100')
          end

          context 'when the sender was never verified' do
            let(:status_before) { 'pending' }

            it('is failed') { expect(request).to eq('failed') }
          end
        end

        context 'when the DNS validation found a mismatch' do
          let(:validated_records) { [{ verified: false }] }

          it 'is failed for a verified sender' do
            expect(request).to eq('failed')
            expect(mailer_config.verified_at.to_s).to eq('')
          end
        end

        # The DNS validation passed. It does not verify a sender by itself
        # when the provider says that it cannot tell (SES TEMPORARY_FAILURE).
        context 'when the provider cannot determine the status' do
          let(:provider_answer) { { verified: nil, undetermined: true, status: 'temporary_failure', message: 'not completed' } }

          it 'stays verified for a verified sender, with the time it was verified', :aggregate_failures do
            expect(request).to eq('verified')
            expect(mailer_config.verified_at).to eq('100')
          end

          context 'when the sender was never verified' do
            let(:status_before) { 'pending' }

            it 'is failed', :aggregate_failures do
              expect(request).to eq('failed')
              expect(mailer_config.verified_at.to_s).to eq('')
            end
          end

          context 'when the DNS validation found a mismatch' do
            let(:validated_records) { [{ verified: false }] }

            it('is failed for a verified sender') { expect(request).to eq('failed') }
          end
        end
      end
    end

    describe '#enqueue_domain_validation' do
      let(:dns_records) { [{ verified: true }] }
      let(:dns_error) { nil }
      let(:dns_result) do
        Onetime::Operations::ValidateSenderDomain::Result.new(
          domain: 'example.com', provider: 'ses', dns_records: dns_records, all_verified: dns_error.nil?,
          verification_status: dns_error ? 'failed' : 'verified', verified_at: nil, persisted: false,
          error: dns_error, rate_limit: nil
        )
      end
      let(:operation) { double('ValidateSenderDomain', call: dns_result) }
      let(:provider_check) { double('CheckProviderVerification', call: nil, undetermined?: false) }
      let(:jobs_completed) { true }

      before do
        require 'onetime/operations/check_provider_verification'
        allow(Onetime::Operations::ValidateSenderDomain).to receive(:new).and_return(operation)
        allow(Onetime::Operations::CheckProviderVerification).to receive(:new).and_return(provider_check)
        allow(mailer_config).to receive(:last_error=) { |value| writes[:last_error] = value }
        allow(mailer_config).to receive(:jobs_completed?).and_return(jobs_completed)
        allow(mailer_config).to receive_messages(verified?: false, provider_verified: 'true', parse_boolean_field: true)
        allow(mailer_config).to receive(:verification_status=) { |value| writes[:verification_status] = value }
        allow(mailer_config).to receive(:verified_at=) { |value| writes[:verified_at] = value }
        allow(mailer_config).to receive(:verification_status) { writes[:verification_status] }
        allow(mailer_config).to receive(:permitted_verification_status) { |status| status }
      end

      # The worker passes persist: false so verification_status is derived from
      # BOTH outcomes, never written from DNS alone ahead of the provider
      # check. The fallback must not differ.
      it 'validates DNS without persisting a DNS-only verification_status' do
        publisher.enqueue_domain_validation('dom_inline', bypass_cache: true)

        expect(Onetime::Operations::ValidateSenderDomain).to have_received(:new)
          .with(mailer_config: mailer_config, persist: false, bypass_cache: true)
      end

      # ValidateSenderConfig sets provider_check_status = queued; no worker
      # runs on a jobs-disabled install. The same provider check the worker
      # runs closes it here, instead of a bare "completed" with
      # provider_verified left unknown.
      it 'runs the same provider check the worker runs, fed the DNS outcome' do
        publisher.enqueue_domain_validation('dom_inline')

        expect(Onetime::Operations::CheckProviderVerification).to have_received(:new)
          .with(mailer_config: mailer_config, dns_outcome: true, domain_id: 'dom_inline', logger: anything)
        expect(provider_check).to have_received(:call)
      end

      it 'derives the user-facing status from both outcomes once both checks are terminal' do
        publisher.enqueue_domain_validation('dom_inline')

        expect(mailer_config).to have_received(:derive_verification_status)
        expect(writes).not_to have_key(:verification_status)
      end

      # Nothing will ever complete a DNS record check this call did not run on
      # a jobs-disabled install, so a bare call settles the status from its
      # own two answers instead of leaving 'pending' for good.
      context 'when no DNS record check ran alongside' do
        let(:jobs_completed) { false }
        let(:provider_verified) { 'true' }

        before do
          allow(mailer_config).to receive_messages(provider_verified: provider_verified, dns_check_status: nil)
          allow(mailer_config).to receive(:verified?) { writes[:verification_status] == 'verified' }
          allow(mailer_config).to receive(:parse_boolean_field) do |value|
            { 'true' => true, 'false' => false }[value]
          end
        end

        it 'marks verified when DNS validated and the provider agreed (or could not say)' do
          publisher.enqueue_domain_validation('dom_inline')

          expect(mailer_config).not_to have_received(:derive_verification_status)
          expect(writes[:verification_status]).to eq('verified')
          expect(writes[:verified_at]).to match(/\A\d+\z/)
        end

        context 'when the provider answered an authoritative no' do
          let(:provider_verified) { 'false' }

          it 'marks failed even though DNS validated' do
            publisher.enqueue_domain_validation('dom_inline')

            expect(writes[:verification_status]).to eq('failed')
            expect(writes[:verified_at]).to be_nil
          end
        end
      end

      context 'when DNS validation itself errored' do
        let(:dns_records) { [] }
        let(:dns_error) { 'DNS lookup timed out' }

        it 'fails the provider check instead of leaving it queued, and skips the provider API' do
          publisher.enqueue_domain_validation('dom_inline')

          expect(writes[:provider_check_status]).to eq('failed')
          expect(writes[:last_error]).to eq('DNS lookup timed out')
          expect(Onetime::Operations::CheckProviderVerification).not_to have_received(:new)
        end
      end
    end
  end

  # ==========================================================================
  # Chaos/Failure Injection Tests
  # ==========================================================================
  # These tests verify behavior during mid-operation failures such as
  # connection drops, pool exhaustion, and network errors.
  # ==========================================================================

  describe 'chaos/failure scenarios' do
    subject(:publisher) { described_class.new }

    describe 'channel pool exhaustion' do
      let(:mock_pool) { instance_double(ConnectionPool) }

      before do
        $rmq_channel_pool = mock_pool
      end

      after do
        $rmq_channel_pool = nil
      end

      context 'when ConnectionPool::TimeoutError occurs' do
        before do
          allow(mock_pool).to receive(:with).and_raise(ConnectionPool::TimeoutError.new('Timed out waiting for connection'))
        end

        it 'triggers fallback for enqueue_email with default strategy' do
          delivered = Concurrent::AtomicBoolean.new(false)
          allow(Onetime::Mail).to receive(:deliver) { delivered.make_true }

          result = publisher.enqueue_email(:welcome, { email: 'test@example.com' })

          # Fallback returns false, but spawns thread for delivery
          expect(result).to be false
          Timeout.timeout(5) { sleep 0.05 until delivered.true? }
          expect(Onetime::Mail).to have_received(:deliver)
        end

        it 'raises with fallback: :raise' do
          expect {
            publisher.enqueue_email(:welcome, { email: 'test@example.com' }, fallback: :raise)
          }.to raise_error(Onetime::Mail::DeliveryError, /RabbitMQ unavailable/)
        end

        it 'delivers synchronously with fallback: :sync' do
          allow(Onetime::Mail).to receive(:deliver)

          result = publisher.enqueue_email(:welcome, { email: 'test@example.com' }, fallback: :sync)

          expect(result).to be false
          expect(Onetime::Mail).to have_received(:deliver)
        end

        # Regression for #3486: even when RabbitMQ is unavailable AND the sync
        # fallback delivery itself fails, :sync must not raise to the caller.
        it 'does not raise when the sync fallback delivery also fails' do
          allow(Onetime::Mail).to receive(:deliver)
            .and_raise(Onetime::Mail::DeliveryError.new('SMTP unreachable', transient: true))

          result = nil
          expect {
            result = publisher.enqueue_email(:welcome, { email: 'test@example.com' }, fallback: :sync)
          }.not_to raise_error
          expect(result).to be false
        end
      end
    end

    describe 'connection closed mid-publish' do
      let(:mock_pool) { instance_double(ConnectionPool) }
      let(:mock_channel) { instance_double(Bunny::Channel) }

      before do
        $rmq_channel_pool = mock_pool
      end

      after do
        $rmq_channel_pool = nil
      end

      context 'when Bunny::ConnectionClosedError occurs during publish' do
        before do
          allow(mock_pool).to receive(:with).and_yield(mock_channel)
          allow(mock_channel).to receive(:default_exchange).and_raise(Bunny::ConnectionClosedError.new(nil))
        end

        it 'triggers fallback with default strategy' do
          delivered = Concurrent::AtomicBoolean.new(false)
          allow(Onetime::Mail).to receive(:deliver) { delivered.make_true }

          result = publisher.enqueue_email(:welcome, { email: 'test@example.com' })

          expect(result).to be false
          Timeout.timeout(5) { sleep 0.05 until delivered.true? }
          expect(Onetime::Mail).to have_received(:deliver)
        end

        it 'respects fallback: :none by not delivering' do
          allow(Onetime::Mail).to receive(:deliver)

          result = publisher.enqueue_email(:welcome, { email: 'test@example.com' }, fallback: :none)

          expect(result).to be false
          expect(Onetime::Mail).not_to have_received(:deliver)
        end
      end

      context 'when Bunny::NetworkFailure occurs during publish' do
        before do
          mock_exchange = instance_double(Bunny::Exchange)
          allow(mock_pool).to receive(:with).and_yield(mock_channel)
          allow(mock_channel).to receive(:default_exchange).and_return(mock_exchange)
          # NetworkFailure requires (message, cause)
          allow(mock_exchange).to receive(:publish).and_raise(Bunny::NetworkFailure.new('Network unreachable', nil))
        end

        it 'triggers fallback' do
          allow(Onetime::Mail).to receive(:deliver)

          result = publisher.enqueue_email(:welcome, { email: 'test@example.com' }, fallback: :sync)

          expect(result).to be false
          expect(Onetime::Mail).to have_received(:deliver)
        end
      end
    end

    describe 'unexpected errors during publish' do
      let(:mock_pool) { instance_double(ConnectionPool) }
      let(:mock_channel) { instance_double(Bunny::Channel) }
      let(:mock_exchange) { instance_double(Bunny::Exchange) }

      before do
        $rmq_channel_pool = mock_pool
        allow(mock_pool).to receive(:with).and_yield(mock_channel)
        allow(mock_channel).to receive(:default_exchange).and_return(mock_exchange)
      end

      after do
        $rmq_channel_pool = nil
      end

      context 'when an unexpected StandardError occurs' do
        before do
          allow(mock_exchange).to receive(:publish).and_raise(StandardError.new('Unexpected error'))
        end

        it 'still triggers fallback (caught by rescue StandardError)' do
          allow(Onetime::Mail).to receive(:deliver)

          result = publisher.enqueue_email(:welcome, { email: 'test@example.com' }, fallback: :sync)

          expect(result).to be false
          expect(Onetime::Mail).to have_received(:deliver)
        end
      end
    end

    describe '#publish without pool' do
      before do
        $rmq_channel_pool = nil
      end

      it 'raises Onetime::Problem with descriptive message' do
        expect {
          publisher.publish('some.queue', { data: 'test' })
        }.to raise_error(Onetime::Problem, /RabbitMQ channel pool not initialized/)
      end
    end

    describe 'fallback thread error handling' do
      let(:mock_pool) { instance_double(ConnectionPool) }

      before do
        $rmq_channel_pool = mock_pool
        allow(mock_pool).to receive(:with).and_raise(Bunny::ConnectionClosedError.new(nil))
      end

      after do
        $rmq_channel_pool = nil
      end

      context 'when async_thread fallback delivery itself fails' do
        it 'does not raise to caller (fire-and-forget)' do
          attempted = Concurrent::AtomicBoolean.new(false)
          allow(Onetime::Mail).to receive(:deliver) do
            attempted.make_true
            raise StandardError.new('SMTP connection failed')
          end

          # The fallback spawns a thread that may fail, but the caller should not see it
          expect {
            publisher.enqueue_email(:welcome, { email: 'test@example.com' })
          }.not_to raise_error

          # Wait for thread to attempt delivery (will fail silently)
          Timeout.timeout(5) { sleep 0.05 until attempted.true? }
        end
      end
    end
  end

  # ==========================================================================
  # Billing Event Fallback Tests
  # ==========================================================================
  # These tests verify billing event publishing behavior when jobs are
  # disabled or RabbitMQ is unavailable.
  # ==========================================================================

  describe '#enqueue_billing_event' do
    subject(:publisher) { described_class.new }

    let(:mock_event) do
      instance_double(Stripe::Event, id: 'evt_123', type: 'invoice.paid')
    end
    let(:payload) { '{"id":"evt_123","type":"invoice.paid"}' }

    # Note: The 'jobs disabled' synchronous fallback test is skipped because
    # Billing::Operations::ProcessWebhookEvent is loaded dynamically and
    # defining stub modules in unit tests is fragile. This path is covered
    # by integration tests.
    #
    # See: spec/integration/all/jobs/rabbitmq_publishing_spec.rb for full coverage

    # Sync-fallback bookkeeping semantics (#4347): when jobs are disabled the
    # publisher must transition the event record the same way the async worker
    # does — mark_success! on happy path, mark_failed! + re-raise on
    # processing failure — and MUST swallow any bookkeeping failure that
    # happens AFTER side effects have been applied so that a Redis blip
    # doesn't cause Stripe to redeliver an already-applied event.
    context 'when jobs are disabled (sync fallback)' do
      let(:webhook_record) { instance_double(Billing::StripeWebhookEvent) }
      let(:operation) { instance_double(Billing::Operations::ProcessWebhookEvent) }
      let(:logger_double) { double('logger', info: nil, warn: nil, error: nil) }

      before do
        $rmq_channel_pool = nil
        # The publisher does a lazy `require 'apps/web/billing/operations/process_webhook_event'`
        # inside the sync-fallback branch. The project root is on $LOAD_PATH
        # at boot in the real app but not for a bare unit spec — add it here
        # so the require resolves, and preload the model so the constant is
        # available to stub.
        project_root = File.expand_path('../../../..', __dir__)
        $LOAD_PATH.unshift(project_root) unless $LOAD_PATH.include?(project_root)
        require 'apps/web/billing/models/stripe_webhook_event'
        require 'apps/web/billing/operations/process_webhook_event'
        allow(Billing::Operations::ProcessWebhookEvent).to receive(:new).and_return(operation)
        allow(Billing::StripeWebhookEvent).to receive(:find_by_identifier)
          .with('evt_123').and_return(webhook_record)
        allow(webhook_record).to receive(:mark_success!)
        allow(webhook_record).to receive(:mark_failed!)
        allow(publisher).to receive(:logger).and_return(logger_double)
      end

      it 'runs the processing op inline and marks the event success with the outcome' do
        allow(operation).to receive(:call).and_return(:applied)

        expect(publisher.enqueue_billing_event(mock_event, payload)).to be true

        expect(Billing::Operations::ProcessWebhookEvent).to have_received(:new).with(
          event: mock_event,
          context: { source: :sync_fallback },
        )
        expect(webhook_record).to have_received(:mark_success!).with(outcome: :applied)
        expect(webhook_record).not_to have_received(:mark_failed!)
      end

      it 'marks the event failed and re-raises when processing raises' do
        boom = StandardError.new('processing exploded')
        allow(operation).to receive(:call).and_raise(boom)

        expect {
          publisher.enqueue_billing_event(mock_event, payload)
        }.to raise_error(StandardError, 'processing exploded')

        expect(webhook_record).to have_received(:mark_failed!).with(boom)
        expect(webhook_record).not_to have_received(:mark_success!)
      end

      it 'still re-raises when bookkeeping ALSO fails after processing raises' do
        boom = StandardError.new('processing exploded')
        allow(operation).to receive(:call).and_raise(boom)
        allow(webhook_record).to receive(:mark_failed!)
          .and_raise(StandardError.new('redis down during mark_failed'))

        expect {
          publisher.enqueue_billing_event(mock_event, payload)
        }.to raise_error(StandardError, 'processing exploded')

        expect(logger_double).to have_received(:error).with(
          'Sync-fallback bookkeeping failed after processing error',
          hash_including(event_id: 'evt_123'),
        )
      end

      # THIS is the core anti-redelivery guarantee. ProcessWebhookEvent has
      # already applied side effects; a Redis blip in the mark_success!
      # bookkeeping call MUST NOT surface as a 500, or Stripe will redeliver
      # the same event and re-apply the side effects.
      it 'does NOT re-raise when bookkeeping fails AFTER successful processing' do
        allow(operation).to receive(:call).and_return(:applied)
        allow(webhook_record).to receive(:mark_success!)
          .and_raise(StandardError.new('redis down during mark_success'))

        expect {
          publisher.enqueue_billing_event(mock_event, payload)
        }.not_to raise_error

        expect(logger_double).to have_received(:error).with(
          'Failed to mark sync-fallback event success',
          hash_including(event_id: 'evt_123'),
        )
      end

      it 'tolerates a missing webhook record on success (find_by_identifier returns nil)' do
        allow(operation).to receive(:call).and_return(:noop)
        allow(Billing::StripeWebhookEvent).to receive(:find_by_identifier)
          .with('evt_123').and_return(nil)

        expect(publisher.enqueue_billing_event(mock_event, payload)).to be true
      end
    end

    context 'when RabbitMQ is available' do
      let(:mock_pool) { instance_double(ConnectionPool) }
      let(:mock_channel) { instance_double(Bunny::Channel) }
      let(:mock_exchange) { instance_double(Bunny::Exchange) }

      before do
        $rmq_channel_pool = mock_pool
        allow(mock_pool).to receive(:with).and_yield(mock_channel)
        allow(mock_channel).to receive(:default_exchange).and_return(mock_exchange)
        allow(mock_exchange).to receive(:publish)
      end

      after do
        $rmq_channel_pool = nil
      end

      it 'publishes to billing.event.process queue' do
        result = publisher.enqueue_billing_event(mock_event, payload)

        expect(result).to be true
        expect(mock_exchange).to have_received(:publish) do |message_json, options|
          message = JSON.parse(message_json, symbolize_names: true)
          expect(message[:event_id]).to eq('evt_123')
          expect(message[:event_type]).to eq('invoice.paid')
          expect(message[:payload]).to eq(payload)
          expect(options[:routing_key]).to eq('billing.event.process')
        end
      end

      it 'includes received_at timestamp in message' do
        Timecop.freeze(Time.utc(2025, 1, 15, 12, 0, 0)) do
          publisher.enqueue_billing_event(mock_event, payload)

          expect(mock_exchange).to have_received(:publish) do |message_json, _options|
            message = JSON.parse(message_json, symbolize_names: true)
            expect(message[:received_at]).to eq('2025-01-15T12:00:00Z')
          end
        end
      end
    end

    context 'when RabbitMQ connection fails mid-publish' do
      let(:mock_pool) { instance_double(ConnectionPool) }

      before do
        $rmq_channel_pool = mock_pool
        allow(mock_pool).to receive(:with).and_raise(Bunny::ConnectionClosedError.new(nil))
      end

      after do
        $rmq_channel_pool = nil
      end

      it 'raises error (billing events do not use fallback)' do
        # Unlike email, billing events raise on RabbitMQ failure when jobs are enabled
        # This ensures Stripe retries the webhook
        expect {
          publisher.enqueue_billing_event(mock_event, payload)
        }.to raise_error(Bunny::ConnectionClosedError)
      end
    end
  end

  # The mark a sender check message of an earlier request is told apart by
  # (Jobs::Workers::SenderCheckRequest).
  describe 'the check request mark of a sender check message' do
    subject(:publisher) { described_class.new }

    let(:exchange) { instance_double(Bunny::Exchange) }
    let(:published) { [] }

    before do
      channel = instance_double(Bunny::Channel, default_exchange: exchange)
      pool    = instance_double(ConnectionPool)
      allow(pool).to receive(:with).and_yield(channel)
      allow(exchange).to receive(:publish) { |json, options| published << [JSON.parse(json), options] }
      $rmq_channel_pool = pool
    end

    after { $rmq_channel_pool = nil }

    it 'is in the payload of both checks when given' do
      publisher.enqueue_dns_record_check('dom_123', check_request_id: 'request-1')
      publisher.enqueue_domain_validation('dom_123', check_request_id: 'request-1')

      expect(published.map { |payload, _| payload['check_request_id'] }).to eq(%w[request-1 request-1])
    end

    it 'is left out of the payload when not given' do
      publisher.enqueue_dns_record_check('dom_123')
      publisher.enqueue_domain_validation('dom_123')

      expect(published.map(&:first)).to all(satisfy { |payload| !payload.key?('check_request_id') })
    end

    # A worker of an older release rejects a schema version it does not know.
    it 'does not change the schema version' do
      publisher.enqueue_dns_record_check('dom_123', check_request_id: 'request-1')

      headers = published.first.last[:headers]
      expect(headers['x-schema-version']).to eq(1)
    end
  end

  # ==========================================================================
  # Domain Validation bypass_cache Tests
  # ==========================================================================
  # These tests verify that bypass_cache is correctly included in published
  # message payloads and passed through to the sync fallback path.
  # ==========================================================================

  describe '#enqueue_domain_validation bypass_cache' do
    subject(:publisher) { described_class.new }

    describe 'with RabbitMQ' do
      let(:mock_channel) { instance_double(Bunny::Channel) }
      let(:mock_exchange) { instance_double(Bunny::Exchange) }
      let(:mock_channel_pool) { instance_double(ConnectionPool) }

      before do
        allow(mock_channel_pool).to receive(:with).and_yield(mock_channel)
        allow(mock_channel).to receive(:default_exchange).and_return(mock_exchange)
        allow(mock_exchange).to receive(:publish)
        $rmq_channel_pool = mock_channel_pool
      end

      after do
        $rmq_channel_pool = nil
      end

      it 'includes bypass_cache: true in message payload when provided' do
        publisher.enqueue_domain_validation('dom_123', bypass_cache: true)

        expect(mock_exchange).to have_received(:publish) do |payload_json, _options|
          payload = JSON.parse(payload_json, symbolize_names: true)
          expect(payload[:bypass_cache]).to eq(true)
          expect(payload[:domain_id]).to eq('dom_123')
        end
      end

      it 'includes bypass_cache: false in message payload when explicitly false' do
        publisher.enqueue_domain_validation('dom_456', bypass_cache: false)

        expect(mock_exchange).to have_received(:publish) do |payload_json, _options|
          payload = JSON.parse(payload_json, symbolize_names: true)
          expect(payload[:bypass_cache]).to eq(false)
        end
      end

      it 'defaults bypass_cache to false when not provided' do
        publisher.enqueue_domain_validation('dom_789')

        expect(mock_exchange).to have_received(:publish) do |payload_json, _options|
          payload = JSON.parse(payload_json, symbolize_names: true)
          expect(payload[:bypass_cache]).to eq(false)
        end
      end
    end

    describe 'sync fallback with bypass_cache' do
      let(:mock_config) do
        instance_double(
          Onetime::CustomDomain::MailerConfig,
          domain_id: 'dom_sync',
          from_address: 'sender@example.com',
        )
      end
      let(:dns_result) { double('Result', error: nil, all_verified: true, dns_outcome: true) }

      before do
        $rmq_channel_pool = nil
        require 'onetime/operations/check_provider_verification'
        allow(Onetime::CustomDomain).to receive(:find_by_identifier)
          .and_return(instance_double(Onetime::CustomDomain, identifier: 'dom_sync'))
        allow(Onetime::CustomDomain::MailerConfig).to receive(:find_by_domain_id).and_return(mock_config)
        # The inline path runs the provider check and settles the final
        # status afterwards, as the worker does; that write is not under test.
        allow(Onetime::CustomDomain::MailerConfig).to receive(:record_job_result!).and_return([mock_config, 'verified'])
        allow(Onetime::Operations::CheckProviderVerification).to receive(:new)
          .and_return(double('CheckProviderVerification', call: nil, undetermined?: false))
      end

      it 'passes bypass_cache: true to ValidateSenderDomain operation' do
        mock_operation = instance_double(Onetime::Operations::ValidateSenderDomain, call: dns_result)
        allow(Onetime::Operations::ValidateSenderDomain).to receive(:new).and_return(mock_operation)

        publisher.enqueue_domain_validation('dom_sync', bypass_cache: true)

        expect(Onetime::Operations::ValidateSenderDomain).to have_received(:new).with(
          mailer_config: mock_config,
          persist: false,
          bypass_cache: true,
        )
      end

      it 'passes bypass_cache: false when not provided' do
        mock_operation = instance_double(Onetime::Operations::ValidateSenderDomain, call: dns_result)
        allow(Onetime::Operations::ValidateSenderDomain).to receive(:new).and_return(mock_operation)

        publisher.enqueue_domain_validation('dom_sync')

        expect(Onetime::Operations::ValidateSenderDomain).to have_received(:new).with(
          mailer_config: mock_config,
          persist: false,
          bypass_cache: false,
        )
      end
    end
  end

  # ==========================================================================
  # Session Revocation Sweep Tests (#3810)
  # ==========================================================================
  # These tests verify the async full-sweep publish path and the synchronous
  # fallback that runs the operation inline (with the untracked sweep AND the
  # credential watermark enabled) when jobs are disabled.
  # ==========================================================================

  describe '#enqueue_session_revocation_sweep' do
    subject(:publisher) { described_class.new }

    let(:custid) { 'cust_extid_123' }
    let(:session_id) { 'sid_current_456' }

    describe 'with RabbitMQ' do
      let(:mock_channel) { instance_double(Bunny::Channel) }
      let(:mock_exchange) { instance_double(Bunny::Exchange) }
      let(:mock_channel_pool) { instance_double(ConnectionPool) }

      before do
        allow(mock_channel_pool).to receive(:with).and_yield(mock_channel)
        allow(mock_channel).to receive(:default_exchange).and_return(mock_exchange)
        allow(mock_exchange).to receive(:publish)
        $rmq_channel_pool = mock_channel_pool
      end

      after do
        $rmq_channel_pool = nil
      end

      it 'publishes to the session.revoke.sweep queue with the payload keys' do
        result = publisher.enqueue_session_revocation_sweep(custid, except_session_id: session_id)

        expect(result).to be true
        expect(mock_exchange).to have_received(:publish) do |payload_json, options|
          payload = JSON.parse(payload_json, symbolize_names: true)
          expect(payload[:custid]).to eq(custid)
          expect(payload[:except_session_id]).to eq(session_id)
          expect(payload[:requested_at]).not_to be_nil
          expect(options[:routing_key]).to eq('session.revoke.sweep')
        end
      end

      it 'publishes persistent messages with a UUID message_id' do
        publisher.enqueue_session_revocation_sweep(custid)

        expect(mock_exchange).to have_received(:publish) do |_payload_json, options|
          expect(options[:persistent]).to be true
          expect(options[:message_id]).to match(/^[0-9a-f-]{36}$/)
        end
      end

      it 'includes a nil except_session_id when not provided (revoke ALL)' do
        publisher.enqueue_session_revocation_sweep(custid)

        expect(mock_exchange).to have_received(:publish) do |payload_json, _options|
          payload = JSON.parse(payload_json, symbolize_names: true)
          expect(payload[:except_session_id]).to be_nil
        end
      end

      # Security sweep: no email-style fallback machinery. If RabbitMQ dies
      # mid-publish the error propagates so the caller can surface it.
      it 'propagates publish errors to the caller (domain pattern, no fallback)' do
        allow(mock_channel_pool).to receive(:with).and_raise(Bunny::ConnectionClosedError.new(nil))

        expect {
          publisher.enqueue_session_revocation_sweep(custid)
        }.to raise_error(Bunny::ConnectionClosedError)
      end
    end

    describe 'sync fallback when jobs are disabled' do
      let(:mock_operation) do
        instance_double(Onetime::Operations::Sessions::RevokeAllForCustomerExceptCurrent)
      end

      # The inline branch reads the Result for outcome logging (worker parity),
      # so the stub must return a real Data instance, not nil.
      let(:op_result) do
        Onetime::Operations::Sessions::RevokeAllForCustomerExceptCurrent::Result.new(
          revoked: true, blobs_deleted: 3, untracked_deleted: 1, scan_capped: false,
        )
      end

      let(:capped_result) do
        Onetime::Operations::Sessions::RevokeAllForCustomerExceptCurrent::Result.new(
          revoked: true, blobs_deleted: 5, untracked_deleted: 2, scan_capped: true,
        )
      end

      let(:logger_double) { double('logger', info: nil, warn: nil, error: nil) }

      before do
        $rmq_channel_pool = nil
        # The publisher requires the op lazily; load it here so the constant
        # exists for the verified double.
        require 'onetime/operations/sessions/revoke_all_for_customer_except_current'
        allow(mock_operation).to receive(:call).and_return(op_result)
        allow(Onetime::Operations::Sessions::RevokeAllForCustomerExceptCurrent)
          .to receive(:new).and_return(mock_operation)
        allow(publisher).to receive(:logger).and_return(logger_double)
      end

      # `custid:` — NOT `customer:` — is correct here: this method is the
      # publish API and receives the same identifier string the queue payload
      # carries, so the inline fallback must resolve exactly as the worker it
      # stands in for would. Callers that hold the record hand it to the op
      # directly as `customer:` (CredentialChangeSessionRevocation does, for
      # its inline revoke); see the construction rule on
      # RevokeAllForCustomerExceptCurrent#initialize.
      it 'runs the op inline with the full sweep and watermark enabled' do
        result = publisher.enqueue_session_revocation_sweep(custid, except_session_id: session_id)

        expect(result).to be true
        expect(Onetime::Operations::Sessions::RevokeAllForCustomerExceptCurrent)
          .to have_received(:new).with(
            custid: custid,
            except_session_id: session_id,
            scan_untracked: true,
            honor_credential_watermark: true,
          )
        expect(Onetime::Operations::Sessions::RevokeAllForCustomerExceptCurrent)
          .not_to have_received(:new).with(hash_including(:customer))
        expect(mock_operation).to have_received(:call)
      end

      it 'passes a nil except_session_id through (revoke ALL)' do
        publisher.enqueue_session_revocation_sweep(custid)

        expect(Onetime::Operations::Sessions::RevokeAllForCustomerExceptCurrent)
          .to have_received(:new).with(
            custid: custid,
            except_session_id: nil,
            scan_untracked: true,
            honor_credential_watermark: true,
          )
      end

      # Worker parity: the inline fallback must surface the same outcomes the
      # async worker logs, or a jobs-disabled deployment loses visibility.
      it 'logs the outcome at info with the sweep counts' do
        publisher.enqueue_session_revocation_sweep(custid)

        expect(logger_double).to have_received(:info).with(
          'Session revocation sweep complete',
          hash_including(custid: custid, blobs_deleted: 3, untracked_deleted: 1),
        )
      end

      it 'logs at ERROR when the scan was capped (an untracked blob may remain)' do
        allow(mock_operation).to receive(:call).and_return(capped_result)

        publisher.enqueue_session_revocation_sweep(custid)

        expect(logger_double).to have_received(:error).with(
          /scan cap/,
          hash_including(custid: custid, blobs_deleted: 5, untracked_deleted: 2),
        )
        expect(logger_double).not_to have_received(:info)
          .with(/sweep complete/i, anything)
      end

      it 'logs the inline fallback at WARN when jobs are configured ON but the pool is nil (degraded)' do
        allow(OT).to receive(:conf).and_return(OT::Config.wrap('jobs' => { 'enabled' => true }))

        publisher.enqueue_session_revocation_sweep(custid)

        expect(logger_double).to have_received(:warn).with(
          /pool unavailable.*degraded/,
          hash_including(custid: custid),
        )
      end
    end
  end
end
