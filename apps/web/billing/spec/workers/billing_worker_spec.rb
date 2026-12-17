# apps/web/billing/spec/workers/billing_worker_spec.rb
#
# frozen_string_literal: true

# BillingWorker Test Suite
#
# Tests the billing worker that consumes messages from the
# billing.event.process queue and delegates to ProcessWebhookEvent operation.
#
# Test Categories:
#
#   1. Message processing (Unit)
#      - Verifies operation is called with reconstructed Stripe event
#      - Verifies ack! after successful processing
#
#   2. Idempotency handling (Integration)
#      - Tests that pre-existing Redis key prevents duplicate processing
#      - Tests that successful processing creates Redis idempotency key
#
#   3. Failure handling (Unit)
#      - Tests that errors trigger reject! to send to DLQ
#
#   4. Stripe event reconstruction (Unit)
#      - Tests that raw payload is correctly parsed into Stripe::Event
#
# Setup Requirements:
#   - Redis test instance at VALKEY_URL='valkey://127.0.0.1:2163/0'
#   - Mocked ProcessWebhookEvent operation
#
# Run with: bundle exec rspec apps/web/billing/spec/workers/billing_worker_spec.rb

require_relative '../support/billing_spec_helper'
require 'support/amqp_stubs'
require 'sneakers'
require 'onetime/jobs/queues/config'

# Load billing worker (billing is enabled via billing_spec_helper)
require_relative '../../workers/billing_worker'

RSpec.describe Billing::Workers::BillingWorker, :billing do
  # Create test worker class with accessible delivery_info
  let(:test_worker_class) do
    Class.new(described_class) do
      attr_accessor :acked, :rejected

      def self.name
        'TestBillingWorker'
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
  let(:message_id) { "test-billing-#{SecureRandom.hex(8)}" }
  let(:event_id) { 'evt_test_checkout_completed' }

  # Mock Sneakers delivery_info (envelope info)
  let(:delivery_info) do
    DeliveryInfoStub.new(
      delivery_tag: 1,
      routing_key: 'billing.event.process',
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

  # Sample Stripe event payload (checkout.session.completed)
  let(:stripe_event_payload) do
    {
      id: event_id,
      object: 'event',
      type: 'checkout.session.completed',
      created: Time.now.to_i,
      livemode: false,
      data: {
        object: {
          id: 'cs_test_123',
          object: 'checkout.session',
          customer: 'cus_test_456',
          subscription: 'sub_test_789',
          mode: 'subscription',
          metadata: {
            custid: 'cust:test-user'
          }
        }
      }
    }.to_json
  end

  let(:operation_instance) { instance_double('ProcessWebhookEventDouble') }
  let!(:webhook_event_record) do
    event = Billing::StripeWebhookEvent.new(stripe_event_id: event_id)
    event.processing_status = 'pending'
    event.attempt_count = '1'
    event.save
    event
  end

  before do
    # Mock sleep to speed up retry tests
    allow(worker).to receive(:sleep)

    # Mock the operation class to return our controlled instance
    allow(Billing::Operations::ProcessWebhookEvent).to receive(:new).and_return(operation_instance)
    allow(operation_instance).to receive(:call).and_return(:success)
  end

  after do
    webhook_event_record.destroy! rescue nil
  end

  describe '#work_with_params' do
    let(:message) do
      JSON.generate(
        event_id: event_id,
        event_type: 'checkout.session.completed',
        payload: stripe_event_payload,
        received_at: Time.now.utc.iso8601
      )
    end

    context 'successful processing' do
      it 'calls ProcessWebhookEvent operation with reconstructed Stripe event' do
        worker.work_with_params(message, delivery_info, metadata)

        expect(Billing::Operations::ProcessWebhookEvent).to have_received(:new).with(
          event: an_instance_of(Stripe::Event),
          context: hash_including(
            source: :async_worker,
            source_message_id: message_id
          )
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

      it 'persists the semantic processing outcome' do
        allow(operation_instance).to receive(:call).and_return(:not_found)

        worker.work_with_params(message, delivery_info, metadata)

        event_record = Billing::StripeWebhookEvent.find_by_identifier(event_id)
        expect(event_record.processing_status).to eq('success')
        expect(event_record.processing_outcome).to eq('not_found')
      end

      it 'persists :queued without marking the event successful' do
        allow(operation_instance).to receive(:call).and_return(:queued)

        worker.work_with_params(message, delivery_info, metadata)

        event_record = Billing::StripeWebhookEvent.find_by_identifier(event_id)
        expect(event_record.processing_status).to eq('pending')
        expect(event_record.processing_outcome).to eq('queued')
      end

      it 'reconstructs Stripe event with correct type' do
        captured_event = nil
        allow(Billing::Operations::ProcessWebhookEvent).to receive(:new) do |args|
          captured_event = args[:event]
          operation_instance
        end

        worker.work_with_params(message, delivery_info, metadata)

        expect(captured_event).to be_a(Stripe::Event)
        expect(captured_event.type).to eq('checkout.session.completed')
        expect(captured_event.id).to eq(event_id)
      end
    end

    context 'idempotency handling' do
      it 'skips processing and acknowledges when message already processed' do
        # Pre-set Redis idempotency key
        Familia.dbclient.setex("job:processed:#{message_id}", 3600, '1')

        worker.work_with_params(message, delivery_info, metadata)

        # Should ack without calling operation
        expect(worker.acked?).to be true
        expect(Billing::Operations::ProcessWebhookEvent).not_to have_received(:new)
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
        allow(operation_instance).to receive(:call).and_raise(StandardError, 'Stripe API error')

        worker.work_with_params(message, delivery_info, metadata)

        event_record = Billing::StripeWebhookEvent.find_by_identifier(event_id)
        expect(worker.rejected?).to be true
        expect(event_record.processing_status).to eq('retrying')
        expect(event_record.processing_outcome).to be_nil
        # Initial + 3 retries = 4 calls
        expect(operation_instance).to have_received(:call).exactly(4).times
      end

      it 'retries on transient errors' do
        call_count = 0
        allow(operation_instance).to receive(:call) do
          call_count += 1
          raise StandardError, 'Transient error' if call_count < 2

          true
        end

        worker.work_with_params(message, delivery_info, metadata)

        expect(worker.acked?).to be true
        expect(call_count).to eq(2)
      end
    end

    context 'with invalid JSON' do
      let(:invalid_message) { 'not valid json{' }

      it 'calls reject! for invalid JSON' do
        worker.work_with_params(invalid_message, delivery_info, metadata)

        expect(worker.rejected?).to be true
        expect(Billing::Operations::ProcessWebhookEvent).not_to have_received(:new)
      end
    end

    context 'with a JSON body that is not an object' do
      it 'rejects [] without touching the event record' do
        allow(worker).to receive(:mark_event_failed)

        expect { worker.work_with_params('[]', delivery_info, metadata) }.not_to raise_error

        expect(worker.rejected?).to be true
        expect(worker.acked?).to be false
        expect(worker).not_to have_received(:mark_event_failed)
        expect(Billing::Operations::ProcessWebhookEvent).not_to have_received(:new)
      end
    end

    context 'with missing payload' do
      let(:message_without_payload) do
        JSON.generate(
          event_id: event_id,
          event_type: 'checkout.session.completed',
          received_at: Time.now.utc.iso8601
        )
      end

      it 'calls reject! when payload is missing' do
        worker.work_with_params(message_without_payload, delivery_info, metadata)

        expect(worker.rejected?).to be true
        expect(Billing::Operations::ProcessWebhookEvent).not_to have_received(:new)
      end
    end

    context 'with invalid Stripe payload' do
      let(:message_with_invalid_payload) do
        JSON.generate(
          event_id: event_id,
          event_type: 'checkout.session.completed',
          payload: 'not valid json{',
          received_at: Time.now.utc.iso8601
        )
      end

      it 'calls reject! when Stripe payload is invalid JSON' do
        worker.work_with_params(message_with_invalid_payload, delivery_info, metadata)

        expect(worker.rejected?).to be true
        expect(Billing::Operations::ProcessWebhookEvent).not_to have_received(:new)
      end
    end
  end

  describe 'queue configuration' do
    it 'uses correct queue name' do
      expect(described_class::QUEUE_NAME).to eq('billing.event.process')
    end

    it 'uses queue config from QueueConfig' do
      # Workers use QueueDeclarator.sneakers_options_for which wraps config under :queue_options
      expected_config = Onetime::Jobs::QueueConfig::QUEUES['billing.event.process']
      queue_options = described_class.queue_opts[:queue_options] || {}

      expect(queue_options[:durable]).to eq(expected_config[:durable])
      expect(queue_options[:auto_delete]).to eq(expected_config[:auto_delete])
    end
  end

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
          event_id: event_id,
          event_type: 'checkout.session.completed',
          payload: stripe_event_payload,
          received_at: Time.now.utc.iso8601
        )
      end

      it 'skips processing when message_id is nil (safety measure)' do
        worker.work_with_params(message, delivery_info, metadata_without_id)

        # Messages without message_id are acked but skipped
        expect(worker.acked?).to be true
        expect(operation_instance).not_to have_received(:call)
      end
    end
  end

  describe 'different event types' do
    %w[
      checkout.session.completed
      customer.subscription.updated
      customer.subscription.deleted
      product.updated
      price.updated
      invoice.paid
      invoice.payment_failed
    ].each do |event_type|
      it "processes #{event_type} events" do
        event_payload = {
          id: "evt_test_#{event_type.tr('.', '_')}",
          object: 'event',
          type: event_type,
          created: Time.now.to_i,
          livemode: false,
          data: { object: { id: 'obj_123' } }
        }.to_json

        event_message = JSON.generate(
          event_id: "evt_test_#{event_type.tr('.', '_')}",
          event_type: event_type,
          payload: event_payload,
          received_at: Time.now.utc.iso8601
        )

        worker.work_with_params(event_message, delivery_info, metadata)

        expect(worker.acked?).to be true
        expect(Billing::Operations::ProcessWebhookEvent).to have_received(:new).with(
          event: an_instance_of(Stripe::Event),
          context: anything
        )
      end
    end
  end

  describe 'redelivered messages' do
    let(:delivery_info_redelivered) do
      DeliveryInfoStub.new(
        delivery_tag: 2,
        routing_key: 'billing.event.process',
        redelivered?: true
      )
    end

    let(:message) do
      JSON.generate(
        event_id: event_id,
        event_type: 'checkout.session.completed',
        payload: stripe_event_payload,
        received_at: Time.now.utc.iso8601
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
    # redelivery goes to the DLQ without running the event, the count stays,
    # and the event record is marked failed.
    it 'rejects a redelivery past the takeover limit without processing it', :aggregate_failures do
      claim_key = "job:processed:#{message_id}"
      at_limit  = "#{Onetime::Jobs::Workers::BaseWorker::CLAIM_PROCESSING}:3"
      Familia.dbclient.set(claim_key, at_limit, ex: 600)

      worker.work_with_params(message, delivery_info_redelivered, metadata)

      event_record = Billing::StripeWebhookEvent.find_by_identifier(event_id)
      expect([worker.rejected?, worker.acked?]).to eq([true, false])
      expect(operation_instance).not_to have_received(:call)
      expect(Familia.dbclient.get(claim_key)).to eq(at_limit)
      expect([event_record.processing_status, event_record.error_message])
        .to match(['retrying', /already taken over 3 times/])
    end
  end
end
