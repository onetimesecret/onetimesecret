# spec/integration/all/jobs/workers/notification_worker_spec.rb
#
# frozen_string_literal: true

# NotificationWorker Test Suite
#
# Tests the notification worker that consumes messages from the
# notifications.alert.push queue and delegates to DispatchNotification operation.
#
# Test Categories:
#
#   1. Message processing (Unit)
#      - Verifies operation is called with correct data
#      - Verifies ack! after successful processing
#
#   2. Idempotency handling (Integration)
#      - Tests that pre-existing Redis key prevents duplicate processing
#      - Tests that successful processing creates Redis idempotency key
#
#   3. Failure handling (Unit)
#      - Tests that errors trigger reject! to send to DLQ
#
# Note: Channel-specific delivery logic is tested in dispatch_notification_spec.rb
#
# Setup Requirements:
#   - Redis test instance at VALKEY_URL='valkey://127.0.0.1:2163/0'
#   - Mocked DispatchNotification operation
#
# Run with: pnpm run test:rspec spec/onetime/jobs/workers/notification_worker_spec.rb

require 'spec_helper'
require 'support/amqp_stubs'
require 'sneakers'
require 'onetime/jobs/workers/notification_worker'
require 'onetime/jobs/queues/config'
require 'onetime/operations/dlq/replay'

RSpec.describe Onetime::Jobs::Workers::NotificationWorker, type: :integration do
  # Create test worker class with accessible delivery_info
  let(:test_worker_class) do
    Class.new(Onetime::Jobs::Workers::NotificationWorker) do
      attr_accessor :acked, :rejected

      def self.name
        'TestNotificationWorker'
      end

      def initialize
        super
        @acked = false
        @rejected = false
      end

      def ack!
        @acked = true
      end

      def reject!
        @rejected = true
      end

      def acked?
        @acked
      end

      def rejected?
        @rejected
      end
    end
  end

  let(:worker) { test_worker_class.new }
  let(:message_id) { 'test-notification-123' }
  let(:retry_delays) { [] }
  let(:custid) { 'cust:test-user-456' }

  # Mock Sneakers delivery_info (envelope info)
  let(:delivery_info) do
    DeliveryInfoStub.new(
      delivery_tag: 1,
      routing_key: 'notifications.alert.push',
      redelivered?: false
    )
  end

  # Mock Sneakers metadata (message properties)
  let(:metadata) do
    MetadataStub.new(
      message_id: message_id,
      headers: { 'x-schema-version' => 1 }
    )
  end

  let(:operation_instance) { instance_double(Onetime::Operations::DispatchNotification) }

  before do
    # Collapse the retry backoff: the sleep is Onetime::Utils::RetryHelper's
    # (BaseWorker#with_retry delegates to it, and it sleeps on itself), so a
    # stub on the worker never fires. Record the requested delays instead.
    allow(Onetime::Utils::RetryHelper).to receive(:sleep) { |delay| retry_delays << delay }

    # Mock operation by default
    allow(Onetime::Operations::DispatchNotification).to receive(:new).and_return(operation_instance)
    allow(operation_instance).to receive(:call).and_return({ via_bell: :success })
  end

  describe '#work_with_params' do
    let(:message) do
      JSON.generate(
        type: 'secret.viewed',
        addressee: {
          custid: custid,
          email: 'user@example.com'
        },
        template: 'secret_viewed',
        locale: 'en',
        channels: ['via_bell'],
        data: {
          secret_key: 'abc123'
        }
      )
    end

    context 'successful processing' do
      it 'calls DispatchNotification operation with parsed data' do
        worker.work_with_params(message, delivery_info, metadata)

        expect(Onetime::Operations::DispatchNotification).to have_received(:new).with(
          data: hash_including(
            type: 'secret.viewed',
            template: 'secret_viewed',
            addressee: hash_including(custid: custid)
          ),
          context: hash_including(source_message_id: message_id)
        )
        expect(operation_instance).to have_received(:call)
      end

      it 'acknowledges the message after successful processing' do
        worker.work_with_params(message, delivery_info, metadata)

        expect(worker.acked?).to be true
      end

      it 'marks message as processed after successful delivery' do
        worker.work_with_params(message, delivery_info, metadata)

        expect(Familia.dbclient.exists?("job:processed:#{message_id}")).to be_truthy
      end
    end

    context 'idempotency handling' do
      it 'skips processing and acknowledges when message already processed' do
        # Pre-set Redis idempotency key
        Familia.dbclient.setex("job:processed:#{message_id}", 3600, '1')

        worker.work_with_params(message, delivery_info, metadata)

        # Should ack without calling operation
        expect(worker.acked?).to be true
        expect(Onetime::Operations::DispatchNotification).not_to have_received(:new)
      end

      it 'creates Redis idempotency key with TTL after successful processing' do
        worker.work_with_params(message, delivery_info, metadata)

        expect(Familia.dbclient.exists?("job:processed:#{message_id}")).to be_truthy
        ttl = Familia.dbclient.ttl("job:processed:#{message_id}")
        expect(ttl).to be > 0
        expect(ttl).to be <= Onetime::Jobs::QueueConfig::IDEMPOTENCY_TTL
      end
    end

    context 'failure handling' do
      it 'calls reject! when operation raises unexpected error after retries' do
        allow(operation_instance).to receive(:call).and_raise(StandardError, 'Unexpected error')

        worker.work_with_params(message, delivery_info, metadata)

        expect(worker.rejected?).to be true
        # Initial + 2 retries = 3 calls
        expect(operation_instance).to have_received(:call).exactly(3).times
        # Backoff requested (base_delay 1.0, doubling, up to 30% jitter), not slept
        expect(retry_delays.size).to eq(2)
        expect(retry_delays.zip([1.0, 2.0])).to all(satisfy { |delay, base| delay.between?(base, base * 1.3) })
      end

      context 'when the rejected message is replayed from the dead letter queue' do
        # Serves as the replay channel and as its probe channel. The replay
        # checks the original queue exists with a passive declare before it
        # republishes (it does: notifications.alert.push is in QueueConfig),
        # and publishes mandatory with an on_return handler.
        let(:dlq_channel) do
          double(
            'channel',
            default_exchange: double('exchange', publish: nil, on_return: nil),
            ack: nil,
            tx_select: nil,
            tx_commit: nil,
            queue_declare: true,
            open?: false,
          )
        end
        let(:dlq_properties) do
          double(
            'properties',
            message_id: message_id,
            content_type: 'application/json',
            headers: { 'x-death' => [{ 'queue' => 'notifications.alert.push', 'reason' => 'rejected' }] },
          )
        end

        before do
          dlq = double('dlq', message_count: 1)
          allow(dlq).to receive(:pop).and_return([double('delivery', delivery_tag: 1), dlq_properties, message])
          allow(dlq_channel).to receive(:queue).and_return(dlq)
          allow(Onetime::ColonelAuditEvent).to receive(:record)
        end

        it 'processes the replayed message instead of skipping it as a duplicate' do
          allow(operation_instance).to receive(:call).and_raise(StandardError, 'Unexpected error')
          worker.work_with_params(message, delivery_info, metadata)
          expect(worker.rejected?).to be true

          Onetime::Operations::Dlq::Replay.new(
            connection: double('connection', create_channel: dlq_channel),
            queue: 'dlq.notifications.alert',
            actor: 'cli',
          ).call

          allow(operation_instance).to receive(:call).and_return({ via_bell: :success })
          replayed_worker = test_worker_class.new
          replayed_worker.work_with_params(message, delivery_info, metadata)

          expect(replayed_worker.acked?).to be true
          # Three failed attempts on the first delivery, one on the replay
          expect(operation_instance).to have_received(:call).exactly(4).times
        end
      end

      it 'retries on transient errors' do
        call_count = 0
        allow(operation_instance).to receive(:call) do
          call_count += 1
          raise StandardError, 'Transient error' if call_count < 2
          { via_bell: :success }
        end

        worker.work_with_params(message, delivery_info, metadata)

        expect(worker.acked?).to be true
        expect(call_count).to eq(2)
        expect(retry_delays.size).to eq(1)
      end
    end

    context 'with invalid JSON' do
      let(:invalid_message) { 'not valid json{' }

      it 'calls reject! for invalid JSON' do
        worker.work_with_params(invalid_message, delivery_info, metadata)

        expect(worker.rejected?).to be true
        expect(Onetime::Operations::DispatchNotification).not_to have_received(:new)
      end
    end
  end

  describe 'queue configuration' do
    it 'uses correct queue name' do
      expect(described_class::QUEUE_NAME).to eq('notifications.alert.push')
    end

    it 'uses queue config from QueueConfig' do
      # Workers use QueueDeclarator.sneakers_options_for which wraps config under :queue_options
      expected_config = Onetime::Jobs::QueueConfig::QUEUES['notifications.alert.push']
      queue_options = described_class.queue_opts[:queue_options] || {}

      expect(queue_options[:durable]).to eq(expected_config[:durable])
      expect(queue_options[:auto_delete]).to eq(expected_config[:auto_delete])
    end
  end

  # === Additional Edge Case Coverage ===

  describe 'message_id edge cases' do
    context 'when message_id is nil' do
      let(:metadata_without_id) do
        MetadataStub.new(
          message_id: nil,
          headers: { 'x-schema-version' => 1 }
        )
      end

      let(:message) do
        JSON.generate(
          type: 'secret.viewed',
          addressee: { custid: custid },
          template: 'secret_viewed',
          channels: ['via_bell'],
          data: {}
        )
      end

      it 'skips processing when message_id is nil (safety measure)' do
        worker.work_with_params(message, delivery_info, metadata_without_id)

        # Messages without message_id are acked but skipped
        # This is intentional - idempotency requires a message_id
        expect(worker.acked?).to be true
        expect(operation_instance).not_to have_received(:call)
      end
    end
  end

  describe 'schema version validation' do
    let(:message) do
      JSON.generate(
        type: 'secret.viewed',
        addressee: { custid: custid },
        template: 'secret_viewed',
        channels: ['via_bell'],
        data: {}
      )
    end

    context 'with unknown schema version' do
      let(:metadata_v99) do
        MetadataStub.new(
          message_id: message_id,
          headers: { 'x-schema-version' => 99 }
        )
      end

      it 'rejects message with unknown schema version' do
        worker.work_with_params(message, delivery_info, metadata_v99)

        expect(worker.rejected?).to be true
        expect(operation_instance).not_to have_received(:call)
      end
    end

    context 'with missing schema version header' do
      let(:metadata_no_version) do
        MetadataStub.new(
          message_id: message_id,
          headers: {}
        )
      end

      it 'defaults to schema version 1 and processes normally' do
        worker.work_with_params(message, delivery_info, metadata_no_version)

        expect(worker.acked?).to be true
        expect(operation_instance).to have_received(:call)
      end
    end

    context 'when metadata headers is nil' do
      let(:metadata_nil_headers) do
        MetadataStub.new(
          message_id: message_id,
          headers: nil
        )
      end

      it 'handles nil headers gracefully and defaults to version 1' do
        worker.work_with_params(message, delivery_info, metadata_nil_headers)

        expect(worker.acked?).to be true
        expect(operation_instance).to have_received(:call)
      end
    end
  end

  describe 'redelivered messages' do
    let(:delivery_info_redelivered) do
      DeliveryInfoStub.new(
        delivery_tag: 2,
        routing_key: 'notifications.alert.push',
        redelivered?: true
      )
    end

    let(:message) do
      JSON.generate(
        type: 'secret.viewed',
        addressee: { custid: custid },
        template: 'secret_viewed',
        channels: ['via_bell'],
        data: {}
      )
    end

    it 'processes redelivered message normally (idempotency handles duplicates)' do
      worker.work_with_params(message, delivery_info_redelivered, metadata)

      expect(worker.acked?).to be true
      expect(operation_instance).to have_received(:call)
    end

    it 'skips redelivered message if already processed' do
      # Pre-set idempotency key
      Familia.dbclient.setex("job:processed:#{message_id}", 3600, '1')

      worker.work_with_params(message, delivery_info_redelivered, metadata)

      expect(worker.acked?).to be true
      expect(operation_instance).not_to have_received(:call)
    end

    # A worker killed mid-job leaves its processing lease behind and never
    # settles the message; the broker's redelivery must do the work.
    it 'processes a redelivered message whose earlier delivery left its lease', :aggregate_failures do
      claim_key = "job:processed:#{message_id}"
      Familia.dbclient.set(claim_key, Onetime::Jobs::Workers::BaseWorker::CLAIM_PROCESSING, ex: 600)

      worker.work_with_params(message, delivery_info_redelivered, metadata)

      expect(operation_instance).to have_received(:call)
      expect(worker.acked?).to be true
      expect(Familia.dbclient.get(claim_key)).to eq(Onetime::Jobs::Workers::BaseWorker::CLAIM_DONE)
    end

    # The lease was taken over MAX_LEASE_TAKEOVERS times already: this
    # redelivery goes to the DLQ without sending, and the count stays.
    it 'rejects a redelivery past the takeover limit without sending it', :aggregate_failures do
      claim_key = "job:processed:#{message_id}"
      at_limit  = "#{Onetime::Jobs::Workers::BaseWorker::CLAIM_PROCESSING}:3"
      Familia.dbclient.set(claim_key, at_limit, ex: 600)

      worker.work_with_params(message, delivery_info_redelivered, metadata)

      expect([worker.rejected?, worker.acked?]).to eq([true, false])
      expect(operation_instance).not_to have_received(:call)
      expect(Familia.dbclient.get(claim_key)).to eq(at_limit)
    end
  end

  describe 'operation result handling' do
    let(:message) do
      JSON.generate(
        type: 'secret.viewed',
        addressee: { custid: custid, email: 'user@example.com', webhook_url: 'https://example.com/hook' },
        template: 'secret_viewed',
        channels: %w[via_bell via_email via_webhook],
        data: {}
      )
    end

    context 'when operation returns partial errors' do
      before do
        allow(operation_instance).to receive(:call).and_return({
          via_bell: :success,
          via_email: :error,
          via_webhook: :skipped
        })
      end

      it 'acknowledges message even with partial channel failures' do
        worker.work_with_params(message, delivery_info, metadata)

        expect(worker.acked?).to be true
        expect(worker.rejected?).to be false
      end
    end

    context 'when operation returns all errors' do
      before do
        allow(operation_instance).to receive(:call).and_return({
          via_bell: :error,
          via_email: :error,
          via_webhook: :error
        })
      end

      it 'still acknowledges message (errors are per-channel, not fatal)' do
        worker.work_with_params(message, delivery_info, metadata)

        expect(worker.acked?).to be true
        expect(worker.rejected?).to be false
      end
    end
  end

  describe 'different event types' do
    %w[secret.viewed secret.burned secret.created secret.expired].each do |event_type|
      it "processes #{event_type} events" do
        event_message = JSON.generate(
          type: event_type,
          addressee: { custid: custid },
          template: event_type.tr('.', '_'),
          channels: ['via_bell'],
          data: {}
        )

        worker.work_with_params(event_message, delivery_info, metadata)

        expect(worker.acked?).to be true
        expect(Onetime::Operations::DispatchNotification).to have_received(:new).with(
          data: hash_including(type: event_type),
          context: anything
        )
      end
    end
  end

  describe 'empty and minimal payloads' do
    context 'with empty JSON object' do
      let(:empty_message) { '{}' }

      it 'processes empty payload and delegates to operation' do
        worker.work_with_params(empty_message, delivery_info, metadata)

        expect(worker.acked?).to be true
        expect(operation_instance).to have_received(:call)
      end
    end

    context 'with minimal valid payload' do
      let(:minimal_message) do
        JSON.generate(type: 'test.event')
      end

      it 'processes minimal payload' do
        worker.work_with_params(minimal_message, delivery_info, metadata)

        expect(worker.acked?).to be true
        expect(operation_instance).to have_received(:call)
      end
    end
  end
end
