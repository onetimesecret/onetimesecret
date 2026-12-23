# spec/integration/all/jobs/workers/email_worker_spec.rb
#
# frozen_string_literal: true

# EmailWorker Test Suite
#
# Tests the email delivery worker that consumes messages from the
# email.message.send queue and delivers emails via Onetime::Mail.
#
# Test Categories:
#
#   1. Templated email delivery (Unit)
#      - Verifies Mail.deliver is called with correct template and data
#      - Uses mocked Mail module to verify method arguments
#
#   2. Raw email delivery (Unit)
#      - Verifies Mail.deliver_raw is called with correct email hash
#      - Uses mocked Mail module to verify method arguments
#
#   3. Idempotency skip (Integration)
#      - Tests that pre-existing Redis key prevents duplicate delivery
#      - Uses real Redis instance with mocked Mail module
#
#   4. Idempotency mark (Integration)
#      - Tests that successful delivery creates Redis idempotency key and
#        marks it done
#      - Tests that a redelivery takes over a processing lease left by a
#        worker killed mid-delivery, and skips a done or flat claim
#      - Uses real Redis instance with mocked Mail module
#
#   5. Failure handling (Unit)
#      - Tests that Mail errors trigger reject! to send to DLQ
#      - Uses mocked Mail and Sneakers methods (ack!/reject!)
#
# Setup Requirements:
#   - Redis test instance at VALKEY_URL='valkey://127.0.0.1:2163/0'
#   - Mocked Onetime::Mail module (Mail.deliver, Mail.deliver_raw)
#   - Mocked Sneakers methods (ack!, reject!, delivery_info)
#   - Redis idempotency key cleanup between tests
#
# Run with: pnpm run test:rspec spec/onetime/jobs/workers/email_worker_spec.rb

require 'spec_helper'
require 'climate_control'
require 'support/amqp_stubs'
require 'sneakers'
require 'timeout'
require 'onetime/jobs/workers/email_worker'
require 'onetime/jobs/queues/config'

RSpec.describe Onetime::Jobs::Workers::EmailWorker, type: :integration do
  # Create test worker class with accessible delivery_info
  let(:test_worker_class) do
    Class.new(Onetime::Jobs::Workers::EmailWorker) do
      attr_accessor :acked, :rejected

      def self.name
        'TestEmailWorker'
      end

      def initialize
        super
        @acked = false
        @rejected = false
      end

      # Kicks settles a message from the value work_with_params returns
      # (:ack / :reject), so keep the real return values.
      def ack!
        @acked = true
        super
      end

      def reject!
        @rejected = true
        super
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
  let(:message_id) { 'test-msg-123' }
  let(:retry_delays) { [] }

  # Mock Sneakers delivery_info (envelope info)
  let(:delivery_info) do
    DeliveryInfoStub.new(
      delivery_tag: 1,
      routing_key: 'email.message.send',
      redelivered?: false
    )
  end

  # Mock Sneakers metadata (message properties - passed separately by Kicks)
  let(:metadata) do
    MetadataStub.new(
      message_id: message_id,
      headers: { 'x-schema-version' => 1 }
    )
  end

  before do
    # Mock Onetime::Mail module
    allow(Onetime::Mail).to receive(:deliver)
    allow(Onetime::Mail).to receive(:deliver_raw)

    # Collapse the retry backoff. The sleep is RetryHelper's, not the
    # worker's: BaseWorker#with_retry delegates to
    # Onetime::Utils::RetryHelper.with_retry, which calls sleep on itself
    # (`extend self`), so a stub on the worker never fires and every example
    # that exhausts the retries pays the real 2s + 4s + 8s (+jitter). Record
    # the delays requested instead, so those examples can assert the schedule.
    allow(Onetime::Utils::RetryHelper).to receive(:sleep) { |delay| retry_delays << delay }
  end

  describe '#work_with_params' do
    context 'templated email delivery' do
      let(:message) do
        JSON.generate(
          template: 'secret_link',
          data: {
            secret_key: 'abc123',
            share_domain: nil,
            recipient: 'user@example.com',
            sender_email: 'sender@example.com'
          }
        )
      end

      it 'calls Mail.deliver with template symbol, data hash, locale, and nil sender_config' do
        worker.work_with_params(message, delivery_info, metadata)

        expect(Onetime::Mail).to have_received(:deliver).with(
          :secret_link,
          {
            secret_key: 'abc123',
            share_domain: nil,
            recipient: 'user@example.com',
            sender_email: 'sender@example.com'
          },
          locale: 'en',
          sender_config: nil
        )
      end

      it 'uses locale from payload when provided' do
        message_with_locale = JSON.generate(
          template: 'secret_link',
          data: {
            secret_key: 'abc123',
            share_domain: nil,
            recipient: 'user@example.com',
            sender_email: 'sender@example.com',
            locale: 'fr'
          }
        )

        worker.work_with_params(message_with_locale, delivery_info, metadata)

        expect(Onetime::Mail).to have_received(:deliver).with(
          :secret_link,
          {
            secret_key: 'abc123',
            share_domain: nil,
            recipient: 'user@example.com',
            sender_email: 'sender@example.com'
          },
          locale: 'fr',
          sender_config: nil
        )
      end

      it 'falls back to the default locale when the payload locale is an empty string' do
        message_with_empty_locale = JSON.generate(
          template: 'secret_link',
          data: {
            secret_key: 'abc123',
            share_domain: nil,
            recipient: 'user@example.com',
            sender_email: 'sender@example.com',
            locale: ''
          }
        )

        worker.work_with_params(message_with_empty_locale, delivery_info, metadata)

        expect(Onetime::Mail).to have_received(:deliver).with(
          :secret_link,
          {
            secret_key: 'abc123',
            share_domain: nil,
            recipient: 'user@example.com',
            sender_email: 'sender@example.com'
          },
          locale: 'en',
          sender_config: nil
        )
      end

      it 'falls back to the default locale when the payload locale is whitespace-only' do
        message_with_whitespace_locale = JSON.generate(
          template: 'secret_link',
          data: {
            secret_key: 'abc123',
            share_domain: nil,
            recipient: 'user@example.com',
            sender_email: 'sender@example.com',
            locale: '   '
          }
        )

        worker.work_with_params(message_with_whitespace_locale, delivery_info, metadata)

        expect(Onetime::Mail).to have_received(:deliver).with(
          :secret_link,
          {
            secret_key: 'abc123',
            share_domain: nil,
            recipient: 'user@example.com',
            sender_email: 'sender@example.com'
          },
          locale: 'en',
          sender_config: nil
        )
      end

      it 'strips surrounding whitespace from a valid payload locale' do
        message_with_padded_locale = JSON.generate(
          template: 'secret_link',
          data: {
            secret_key: 'abc123',
            share_domain: nil,
            recipient: 'user@example.com',
            sender_email: 'sender@example.com',
            locale: ' fr '
          }
        )

        worker.work_with_params(message_with_padded_locale, delivery_info, metadata)

        expect(Onetime::Mail).to have_received(:deliver).with(
          :secret_link,
          {
            secret_key: 'abc123',
            share_domain: nil,
            recipient: 'user@example.com',
            sender_email: 'sender@example.com'
          },
          locale: 'fr',
          sender_config: nil
        )
      end

      it 'acknowledges the message after successful delivery' do
        worker.work_with_params(message, delivery_info, metadata)

        expect(worker.acked?).to be true
      end

      it 'marks message as processed after successful delivery' do
        worker.work_with_params(message, delivery_info, metadata)

        expect(Familia.dbclient.exists?("job:processed:#{message_id}")).to be_truthy
      end
    end

    context 'raw email delivery' do
      let(:message) do
        JSON.generate(
          raw: true,
          email: {
            to: 'user@example.com',
            from: 'noreply@example.com',
            subject: 'Test Email',
            body: 'Email body content'
          }
        )
      end

      it 'calls Mail.deliver_raw with email hash and nil sender_config when raw: true' do
        worker.work_with_params(message, delivery_info, metadata)

        expect(Onetime::Mail).to have_received(:deliver_raw).with(
          {
            to: 'user@example.com',
            from: 'noreply@example.com',
            subject: 'Test Email',
            body: 'Email body content'
          },
          sender_config: nil
        )
      end

      it 'acknowledges the message after successful delivery' do
        worker.work_with_params(message, delivery_info, metadata)

        expect(worker.acked?).to be true
      end

      it 'marks message as processed after successful delivery' do
        worker.work_with_params(message, delivery_info, metadata)

        expect(Familia.dbclient.exists?("job:processed:#{message_id}")).to be_truthy
      end

      # Rodauth enqueues Mail::Message#to, which is a list of addresses.
      it 'delivers to a recipient given as a list of addresses' do
        listed = JSON.generate(raw: true, email: { to: ['user@example.com'], subject: 'Test Email' })

        worker.work_with_params(listed, delivery_info, metadata)

        expect(Onetime::Mail).to have_received(:deliver_raw).with(
          { to: ['user@example.com'], subject: 'Test Email' },
          sender_config: nil
        )
        expect(worker.acked?).to be true
      end
    end

    context 'idempotency handling' do
      let(:message) do
        JSON.generate(
          template: 'secret_link',
          data: { secret_key: 'abc123', recipient: 'test@example.com', sender_email: 'sender@example.com' }
        )
      end

      it 'skips delivery and acknowledges when message already processed' do
        # Pre-set Redis idempotency key
        Familia.dbclient.setex("job:processed:#{message_id}", 3600, '1')

        worker.work_with_params(message, delivery_info, metadata)

        # Should ack without calling Mail
        expect(worker.acked?).to be true
        expect(Onetime::Mail).not_to have_received(:deliver)
        expect(Onetime::Mail).not_to have_received(:deliver_raw)
      end

      # The claim is a short lease while delivery is in flight, so a worker
      # killed mid-delivery does not leave a one-hour claim that would make
      # the broker's redelivery an acked duplicate.
      it 'holds only the processing lease while delivery is in flight' do
        lease_ttl = nil
        allow(Onetime::Mail).to receive(:deliver) do |*|
          lease_ttl = Familia.dbclient.ttl("job:processed:#{message_id}")
          nil
        end

        worker.work_with_params(message, delivery_info, metadata)

        expect(lease_ttl).to be_between(1, Onetime::Jobs::QueueConfig::PROCESSING_LEASE_TTL)
        expect(Familia.dbclient.ttl("job:processed:#{message_id}"))
          .to be > Onetime::Jobs::QueueConfig::PROCESSING_LEASE_TTL
      end

      it 'releases the claim and re-raises when a shutdown signal interrupts delivery' do
        allow(Onetime::Mail).to receive(:deliver).and_raise(Interrupt)

        expect { worker.work_with_params(message, delivery_info, metadata) }.to raise_error(Interrupt)
        expect(Familia.dbclient.exists?("job:processed:#{message_id}")).to be_falsy
      end

      it 'creates Redis idempotency key after successful delivery' do
        worker.work_with_params(message, delivery_info, metadata)

        # Verify key was created with TTL
        expect(Familia.dbclient.exists?("job:processed:#{message_id}")).to be_truthy
        ttl = Familia.dbclient.ttl("job:processed:#{message_id}")
        expect(ttl).to be > 0
        expect(ttl).to be <= Onetime::Jobs::QueueConfig::IDEMPOTENCY_TTL
      end

      # The broker's redelivery of a message it handed out before and that was
      # never settled.
      def redelivered_info
        DeliveryInfoStub.new(delivery_tag: 2, routing_key: 'email.message.send', redelivered?: true)
      end

      # Ends the first delivery the way a hard kill (SIGKILL, OOM) does: throw
      # unwinds the stack without raising, so no rescue clause in the worker
      # runs. The claim is neither released nor completed and the message is
      # not settled.
      def kill_first_delivery
        kill_first_delivery_with(message, delivery_info, metadata)
      end

      # @param first [Array] the arguments of the first work_with_params call
      def kill_first_delivery_with(*first)
        allow(Onetime::Mail).to receive(:deliver) { throw :killed }
        catch(:killed) { worker.work_with_params(*first) }
        allow(Onetime::Mail).to receive(:deliver).and_return(nil)
      end

      # The broker redelivers the unsettled message at once, flagged as
      # redelivered. It must be sent, not acked as a duplicate.
      it 'delivers a redelivered message whose worker was killed mid-delivery', :aggregate_failures do
        kill_first_delivery
        redelivery = test_worker_class.new

        redelivery.work_with_params(message, redelivered_info, metadata)

        expect(Onetime::Mail).to have_received(:deliver).twice
        expect([worker.acked?, worker.rejected?, redelivery.acked?]).to eq([false, false, true])
      end

      def pop_unsettled(queue)
        Timeout.timeout(10, Timeout::Error, 'RabbitMQ did not deliver the message') do
          loop do
            delivery = queue.pop(manual_ack: true)
            return delivery if delivery.last

            sleep 0.01
          end
        end
      end

      # Publishes the message to a new queue, works the first delivery until
      # it is killed, and closes its channel without settling it. The queue is
      # exclusive to the connection, so closing the connection removes it even
      # when this raises before the example has the queue to delete.
      #
      # @return [String] the queue name
      def kill_first_broker_delivery(connection)
        channel = connection.create_channel
        queue   = channel.queue("test.email.redelivery.#{SecureRandom.hex(6)}", durable: false, exclusive: true)
        queue.publish(message, message_id: message_id, headers: metadata.headers)

        info, props, payload = pop_unsettled(queue)
        kill_first_delivery_with(payload, info, props)
        channel.close
        queue.name
      end

      # Same as above with a real broker instead of DeliveryInfoStub: the
      # channel that had the first delivery closes without settling it, and
      # RabbitMQ hands the message out again with the redelivered flag set.
      it 'sends the copy RabbitMQ redelivers after the channel closed without settling', :aggregate_failures do
        connection = Bunny.new(ENV.fetch('RABBITMQ_URL')).start
        queue      = connection.create_channel.queue(kill_first_broker_delivery(connection), durable: false, exclusive: true)

        info, props, payload = pop_unsettled(queue)

        expect(info.redelivered?).to be true
        expect(test_worker_class.new.work_with_params(payload, info, props)).to eq(:ack)
        expect(Onetime::Mail).to have_received(:deliver).twice
      ensure
        queue&.delete
        connection&.close
      end

      # Kills the first delivery and three redeliveries, then lets delivery
      # return normally again. Clears the delivery events first: message_id
      # is the same in every example of this context.
      def kill_four_deliveries
        Onetime::DeliveryEvent.events.clear
        kill_first_delivery
        allow(Onetime::Mail).to receive(:deliver) { throw :killed }
        3.times { catch(:killed) { test_worker_class.new.work_with_params(message, redelivered_info, metadata) } }
        allow(Onetime::Mail).to receive(:deliver).and_return(nil)
      end

      def events_for_message
        Onetime::DeliveryEvent.recent(50).select { |event| event['message_id'] == message_id }
      end

      # A message whose worker dies on every delivery (out of memory on that
      # payload, say) runs once and is taken over three times; the next
      # redelivery goes to the DLQ instead of looping without end. Delivery
      # would succeed this time, so only the limit stops it.
      it 'rejects the fourth redelivery of a message whose worker keeps dying, without sending it', :aggregate_failures do
        kill_four_deliveries
        last = test_worker_class.new

        expect(last.work_with_params(message, redelivered_info, metadata)).to eq(:reject)
        expect(Onetime::Mail).to have_received(:deliver).exactly(4).times
        expect(Familia.dbclient.get(claim_key)).to eq("#{Onetime::Jobs::Workers::BaseWorker::CLAIM_PROCESSING}:3")
        expect(events_for_message.map { |event| event.values_at('outcome', 'error_class') })
          .to eq([['failed', 'Onetime::Jobs::Workers::BaseWorker::LeaseTakeoverLimitReached']])
      end

      # In the DLQ the refused message looks like any rejected one. The
      # record is what DlqEmailConsumerJob reads to keep it there instead of
      # discarding it as mail the worker tried and gave up on.
      it 'records that the fourth redelivery was refused, for as long as the DLQ keeps it', :aggregate_failures do
        refusal_key = Onetime::Jobs::QueueConfig.lease_refusal_key(message_id)
        kill_four_deliveries
        expect(Familia.dbclient.exists?(refusal_key)).to be_falsey

        test_worker_class.new.work_with_params(message, redelivered_info, metadata)

        expect(Familia.dbclient.ttl(refusal_key)).to be > Onetime::Jobs::QueueConfig::DLQ_MESSAGE_TTL / 1000
      ensure
        Familia.dbclient.del(refusal_key)
      end

      def claim_key
        Onetime::Jobs::QueueConfig.processing_claim_key(message_id)
      end

      it 'marks the claim done for the full TTL after successful delivery', :aggregate_failures do
        worker.work_with_params(message, delivery_info, metadata)

        expect(Familia.dbclient.get(claim_key)).to eq(Onetime::Jobs::Workers::BaseWorker::CLAIM_DONE)
        expect(Familia.dbclient.ttl(claim_key)).to be > Onetime::Jobs::QueueConfig::PROCESSING_LEASE_TTL
      end

      it 'skips a redelivered message whose claim is done', :aggregate_failures do
        Familia.dbclient.set(claim_key, Onetime::Jobs::Workers::BaseWorker::CLAIM_DONE, ex: 3600)

        worker.work_with_params(message, redelivered_info, metadata)

        expect(worker.acked?).to be true
        expect(Onetime::Mail).not_to have_received(:deliver)
      end

      # Written by workers before the lease; left behind by a rolling deploy.
      # Treated as done, so the rollout never sends twice.
      it 'skips a redelivered message with a flat claim', :aggregate_failures do
        Familia.dbclient.setex(claim_key, 3600, '1')

        worker.work_with_params(message, redelivered_info, metadata)

        expect(worker.acked?).to be true
        expect(Onetime::Mail).not_to have_received(:deliver)
      end

      it 'skips a first delivery while another worker has the processing lease', :aggregate_failures do
        lease = Onetime::Jobs::QueueConfig::PROCESSING_LEASE_TTL
        Familia.dbclient.set(claim_key, Onetime::Jobs::Workers::BaseWorker::CLAIM_PROCESSING, ex: lease)

        worker.work_with_params(message, delivery_info, metadata)

        expect(worker.acked?).to be true
        expect(Onetime::Mail).not_to have_received(:deliver)
      end

      # The takeover is for a lease only: a redelivery during a Mailkube
      # cooldown is rescheduled, not sent.
      it 'reschedules a redelivered message during a Mailkube cooldown', :aggregate_failures do
        Familia.dbclient.set(claim_key, 'mailkube_cooldown', ex: 30)
        allow(worker).to receive(:republish_with_confirmation).and_return(true)

        expect(worker.work_with_params(message, redelivered_info, metadata)).to eq(:ack)
        expect(worker).to have_received(:republish_with_confirmation).with(message, anything, routing_key: anything)
        expect(Onetime::Mail).not_to have_received(:deliver)
      end

      # End to end on the signal path: the rescue releases the claim before
      # it re-raises, and the broker's redelivery sends the mail.
      it 'works the redelivery after a shutdown signal interrupted the first delivery', :aggregate_failures do
        allow(Onetime::Mail).to receive(:deliver).and_raise(Interrupt)

        expect { worker.work_with_params(message, delivery_info, metadata) }.to raise_error(Interrupt)
        expect([worker.acked?, worker.rejected?, Familia.dbclient.exists?(claim_key)]).to eq([false, false, false])

        allow(Onetime::Mail).to receive(:deliver).and_return(nil)
        worker.work_with_params(message, redelivered_info, metadata)

        expect(worker.acked?).to be true
        expect(Onetime::Mail).to have_received(:deliver).twice
        expect(Familia.dbclient.get(claim_key)).to eq(Onetime::Jobs::Workers::BaseWorker::CLAIM_DONE)
      end
    end

    context 'failure handling' do
      let(:message) do
        JSON.generate(
          template: 'secret_link',
          data: { secret_key: 'abc123', recipient: 'test@example.com', sender_email: 'sender@example.com' }
        )
      end

      it 'calls reject! after exhausting retries when Mail.deliver raises StandardError' do
        allow(Onetime::Mail).to receive(:deliver).and_raise(StandardError, 'Delivery failed')

        worker.work_with_params(message, delivery_info, metadata)

        # with_retry raises after max retries, outer rescue catches and calls reject!
        expect(worker.rejected?).to be true
        expect(Onetime::Mail).to have_received(:deliver).exactly(4).times # initial + 3 retries
        # Backoff requested (base_delay 2.0, doubling, up to 30% jitter), not slept
        expect(retry_delays.size).to eq(3)
        expect(retry_delays.zip([2.0, 4.0, 8.0])).to all(satisfy { |delay, base| delay.between?(base, base * 1.3) })
      end

      it 'calls reject! without retrying when Mail.deliver raises non-transient DeliveryError' do
        error = Onetime::Mail::DeliveryError.new('SMTP error', transient: false)
        allow(Onetime::Mail).to receive(:deliver).and_raise(error)

        worker.work_with_params(message, delivery_info, metadata)

        # Non-transient DeliveryError skips retries and goes straight to DLQ
        expect(worker.rejected?).to be true
        expect(Onetime::Mail).to have_received(:deliver).exactly(1).times
        expect(retry_delays).to be_empty
      end

      it 'releases the idempotency key when delivery fails after retries' do
        # The claim is taken before delivery. A failed message goes to the
        # DLQ, and its replay carries the same message id: a kept claim
        # would ack the replay as a duplicate without delivering it.
        allow(Onetime::Mail).to receive(:deliver).and_raise(StandardError, 'Delivery failed')

        worker.work_with_params(message, delivery_info, metadata)

        expect(worker.rejected?).to be true
        expect(Familia.dbclient.exists?("job:processed:#{message_id}")).to be_falsey
      end

      it 'releases the idempotency key on a non-transient delivery error' do
        allow(Onetime::Mail).to receive(:deliver)
          .and_raise(Onetime::Mail::DeliveryError.new('SMTP error', transient: false))

        worker.work_with_params(message, delivery_info, metadata)

        expect(Familia.dbclient.exists?("job:processed:#{message_id}")).to be_falsey
      end

      it 'delivers a replay of a failed message with the same message id' do
        calls = 0
        allow(Onetime::Mail).to receive(:deliver) do
          calls += 1
          raise Onetime::Mail::DeliveryError.new('SMTP error', transient: false) if calls == 1

          double('response')
        end

        expect(worker.work_with_params(message, delivery_info, metadata)).to eq(:reject)
        expect(worker.work_with_params(message, delivery_info, metadata)).to eq(:ack)
        expect(calls).to eq(2)
      end

      it 'keeps the idempotency key when an error follows a finished delivery' do
        allow(worker).to receive(:ack!).and_raise(StandardError, 'ack failed')

        worker.work_with_params(message, delivery_info, metadata)

        expect(Onetime::Mail).to have_received(:deliver).once
        expect(Familia.dbclient.exists?("job:processed:#{message_id}")).to be_truthy
      end

      it 'leaves a claim held by another delivery of the same id when the message is rejected unclaimed' do
        Familia.dbclient.setex("job:processed:#{message_id}", 3600, '1')

        worker.work_with_params(JSON.generate(data: { recipient: 'test@example.com' }), delivery_info, metadata)

        expect(worker.rejected?).to be true
        expect(Familia.dbclient.exists?("job:processed:#{message_id}")).to be_truthy
      end

      it 'rejects the message when the first log line raises' do
        allow(worker).to receive(:log_info).and_call_original
        allow(worker).to receive(:log_info).with('Message received', any_args).and_raise(StandardError, 'appender down')

        expect(worker.work_with_params(message, delivery_info, metadata)).to eq(:reject)
        expect(Onetime::Mail).not_to have_received(:deliver)
      end
    end

    # The mail backend cannot be built from the install's configuration. The
    # message is fine, so the worker keeps it on the queue (requeue after a
    # pause) instead of dead-lettering it as a malformed message
    # (EmailWorker#hold_misconfigured).
    context 'when the mail backend is misconfigured' do
      let(:message) do
        JSON.generate(
          template: 'secret_link',
          data: { secret_key: 'abc123', recipient: 'test@example.com', sender_email: 'sender@example.com' }
        )
      end
      let(:config_error) do
        Onetime::Mail::ConfigurationError.new('SMTP host must be configured', provider: 'smtp')
      end
      let(:config_log_line) { 'Mail configuration error (provider: smtp): SMTP host must be configured' }

      def recorded
        Onetime::DeliveryEvent.recent(20)
      end

      before do
        allow(worker).to receive(:pause_misconfigured)
        allow(worker).to receive(:log_error).and_call_original
        Onetime::DeliveryEvent.events.clear
      end

      after { Onetime::DeliveryEvent.events.clear }

      context 'when the mailer raises ConfigurationError' do
        before { allow(Onetime::Mail).to receive(:deliver).and_raise(config_error) }

        it 'requeues the message after a pause instead of rejecting it' do
          settled = worker.work_with_params(message, delivery_info, metadata)

          expect(settled).to eq(:requeue)
          expect(worker.rejected?).to be false
          expect(worker.acked?).to be false
          expect(worker).to have_received(:pause_misconfigured).once
        end

        it 'does not retry in-process' do
          worker.work_with_params(message, delivery_info, metadata)

          expect(Onetime::Mail).to have_received(:deliver).once
          expect(retry_delays).to be_empty
        end

        it 'logs a mail configuration error naming the provider, not a message format error' do
          worker.work_with_params(message, delivery_info, metadata)

          expect(worker).to have_received(:log_error).with(config_log_line, message_id: message_id)
          expect(worker).not_to have_received(:log_error).with(/Invalid message format/, any_args)
        end

        it 'releases the idempotency claim before the pause' do
          claim_during_pause = nil
          allow(worker).to receive(:pause_misconfigured) do
            claim_during_pause = Familia.dbclient.exists?("job:processed:#{message_id}")
          end

          worker.work_with_params(message, delivery_info, metadata)

          expect(claim_during_pause).to be_falsey
          expect(Familia.dbclient.exists?("job:processed:#{message_id}")).to be_falsey
        end

        it 'writes no delivery event, because the message is not settled' do
          worker.work_with_params(message, delivery_info, metadata)

          expect(recorded).to be_empty
        end
      end

      it 'delivers the held message once the configuration works' do
        calls = 0
        allow(Onetime::Mail).to receive(:deliver) do
          calls += 1
          raise config_error if calls == 1

          double('response')
        end

        expect(worker.work_with_params(message, delivery_info, metadata)).to eq(:requeue)
        expect(worker.work_with_params(message, delivery_info, metadata)).to eq(:ack)
        expect(calls).to eq(2)
      end

      it 'sends the message to the DLQ with a misconfigured event when the claim cannot be released' do
        allow(Onetime::Mail).to receive(:deliver).and_raise(config_error)
        allow(worker).to receive(:release_processing_claim).and_raise(RedisClient::CannotConnectError, 'down')

        settled = worker.work_with_params(message, delivery_info, metadata)

        expect(settled).to eq(:reject)
        expect(worker).not_to have_received(:pause_misconfigured)
        expect(worker).to have_received(:log_error).with(config_log_line, message_id: message_id)
        expect(recorded.size).to eq(1)
        expect(recorded.first).to include(
          'outcome' => 'failed',
          'reason' => 'misconfigured',
          'error_class' => 'Onetime::Mail::ConfigurationError',
          'attempt_count' => 1,
        )
      end

      it 'still rejects a message the mailer refuses as malformed' do
        allow(Onetime::Mail).to receive(:deliver).and_raise(ArgumentError, 'Unknown template: secret_viewed')

        settled = worker.work_with_params(message, delivery_info, metadata)

        expect(settled).to eq(:reject)
        expect(worker).not_to have_received(:pause_misconfigured)
        expect(worker).to have_received(:log_error).with('Invalid message format: Unknown template: secret_viewed')
        expect(recorded.first).to include('outcome' => 'failed', 'reason' => 'invalid_message')
      end

      # Through the real mailer: the SMTP backend's own check raises.
      context 'when the SMTP host is missing' do
        let(:message) do
          JSON.generate(
            raw: true,
            email: { to: 'test@example.com', from: 'sender@example.com', subject: 'Hello', body: 'Body' }
          )
        end

        before do
          allow(Onetime::Mail).to receive(:deliver_raw).and_call_original
          stub_emailer_config({ 'mode' => 'smtp', 'host' => '' })
          allow(ENV).to receive(:fetch).and_call_original
          allow(ENV).to receive(:fetch).with('SMTP_HOST', nil).and_return(nil)
          Onetime::Mail::Mailer.reset!
        end

        after { Onetime::Mail::Mailer.reset! }

        it 'requeues the message and logs a mail configuration error' do
          settled = worker.work_with_params(message, delivery_info, metadata)

          expect(settled).to eq(:requeue)
          expect(worker).to have_received(:log_error).with(config_log_line, message_id: message_id)
          expect(worker).not_to have_received(:log_error).with(/Invalid message format/, any_args)
        end
      end

      # Through the real mailer: SMTP credentials are set and the auth
      # setting names no supported mechanism (onetimesecret/onetimesecret#4890).
      context 'when SMTP_AUTH is unsupported' do
        let(:message) do
          JSON.generate(
            raw: true,
            email: { to: 'test@example.com', from: 'sender@example.com', subject: 'Hello', body: 'Body' },
          )
        end
        let(:config_log_line) do
          'Mail configuration error (provider: smtp): Unsupported SMTP auth method "ntlm" (SMTP_AUTH); ' \
            'expected one of: plain, login, cram_md5. Unset it to use plain.'
        end

        before do
          allow(Onetime::Mail).to receive(:deliver_raw).and_call_original
          emailer = {
            'mode' => 'smtp', 'host' => 'smtp.example.com', 'user' => 'smtp-user', 'pass' => 'smtp-pass', 'auth' => 'ntlm',
          }
          allow(OT).to receive(:conf).and_return(OT::Config.wrap({ 'emailer' => emailer }))
          Onetime::Mail::Mailer.reset!
        end

        after { Onetime::Mail::Mailer.reset! }

        it 'requeues the message instead of rejecting it, and logs a mail configuration error' do
          settled = worker.work_with_params(message, delivery_info, metadata)

          expect(settled).to eq(:requeue)
          expect(worker.rejected?).to be false
          expect(worker).to have_received(:pause_misconfigured).once
          expect(worker).to have_received(:log_error).with(config_log_line, message_id: message_id)
          expect(worker).not_to have_received(:log_error).with(/Invalid message format/, any_args)
          expect(recorded).to be_empty
        end
      end
    end

    context 'with missing template' do
      let(:message) do
        JSON.generate(
          data: { secret_key: 'abc123', recipient: 'test@example.com', sender_email: 'sender@example.com' }
        )
      end

      it 'calls reject! for invalid message format' do
        worker.work_with_params(message, delivery_info, metadata)

        expect(worker.rejected?).to be true
        expect(Onetime::Mail).not_to have_received(:deliver)
      end
    end

    context 'with missing email data in raw mode' do
      let(:message) do
        JSON.generate(
          raw: true,
          email: {}
        )
      end

      it 'calls reject! for invalid raw message' do
        worker.work_with_params(message, delivery_info, metadata)

        expect(worker.rejected?).to be true
        expect(Onetime::Mail).not_to have_received(:deliver_raw)
      end
    end

    # ========================================================================
    # Sender Config (domain_id threading) Tests
    # ========================================================================
    # These tests verify that domain_id is extracted from the message payload,
    # MailerConfig is loaded, and sender_config is passed through to Mail.deliver
    # and Mail.deliver_raw.
    # ========================================================================

    context 'with domain_id in templated email payload' do
      let(:mock_sender_config) do
        instance_double(
          Onetime::CustomDomain::MailerConfig,
          domain_id: 'dom_abc123',
          from_address: 'noreply@custom.example.com',
          from_name: 'Custom Sender',
          reply_to: 'support@custom.example.com',
          provider: 'ses',
          enabled?: true,
          verified?: true,
          api_key: 'test-api-key'
        )
      end

      let(:message) do
        JSON.generate(
          template: 'secret_link',
          domain_id: 'dom_abc123',
          data: {
            secret_key: 'abc123',
            share_domain: 'custom.example.com',
            recipient: 'user@example.com',
            sender_email: 'sender@example.com'
          }
        )
      end

      before do
        allow(Onetime::CustomDomain::MailerConfig)
          .to receive(:find_by_domain_id)
          .with('dom_abc123')
          .and_return(mock_sender_config)
      end

      it 'loads MailerConfig for the domain_id and passes it to Mail.deliver' do
        worker.work_with_params(message, delivery_info, metadata)

        expect(Onetime::CustomDomain::MailerConfig).to have_received(:find_by_domain_id).with('dom_abc123')
        expect(Onetime::Mail).to have_received(:deliver).with(
          :secret_link,
          {
            secret_key: 'abc123',
            share_domain: 'custom.example.com',
            recipient: 'user@example.com',
            sender_email: 'sender@example.com'
          },
          locale: 'en',
          sender_config: mock_sender_config
        )
      end

      it 'acknowledges the message after successful delivery' do
        worker.work_with_params(message, delivery_info, metadata)

        expect(worker.acked?).to be true
      end
    end

    context 'with domain_id in raw email payload' do
      let(:mock_sender_config) do
        instance_double(
          Onetime::CustomDomain::MailerConfig,
          domain_id: 'dom_raw456',
          from_address: 'noreply@rawdomain.example.com',
          from_name: 'Raw Domain Sender',
          reply_to: nil,
          provider: 'smtp',
          enabled?: true,
          verified?: true,
          api_key: 'raw-api-key'
        )
      end

      let(:message) do
        JSON.generate(
          raw: true,
          domain_id: 'dom_raw456',
          email: {
            to: 'user@example.com',
            from: 'noreply@example.com',
            subject: 'Raw Test',
            body: 'Raw body'
          }
        )
      end

      before do
        allow(Onetime::CustomDomain::MailerConfig)
          .to receive(:find_by_domain_id)
          .with('dom_raw456')
          .and_return(mock_sender_config)
      end

      it 'passes sender_config to Mail.deliver_raw' do
        worker.work_with_params(message, delivery_info, metadata)

        expect(Onetime::Mail).to have_received(:deliver_raw).with(
          {
            to: 'user@example.com',
            from: 'noreply@example.com',
            subject: 'Raw Test',
            body: 'Raw body'
          },
          sender_config: mock_sender_config
        )
      end
    end

    context 'with missing domain_id (backward compatibility)' do
      let(:message) do
        JSON.generate(
          template: 'secret_link',
          data: {
            secret_key: 'abc123',
            recipient: 'user@example.com',
            sender_email: 'sender@example.com'
          }
        )
      end

      it 'does not attempt to load MailerConfig' do
        allow(Onetime::CustomDomain::MailerConfig).to receive(:find_by_domain_id)

        worker.work_with_params(message, delivery_info, metadata)

        expect(Onetime::CustomDomain::MailerConfig).not_to have_received(:find_by_domain_id)
      end

      it 'passes nil sender_config to Mail.deliver' do
        worker.work_with_params(message, delivery_info, metadata)

        expect(Onetime::Mail).to have_received(:deliver).with(
          :secret_link,
          hash_including(secret_key: 'abc123'),
          locale: 'en',
          sender_config: nil
        )
      end
    end

    context 'with domain_id that has no MailerConfig' do
      let(:message) do
        JSON.generate(
          template: 'secret_link',
          domain_id: 'dom_nonexistent',
          data: {
            secret_key: 'abc123',
            recipient: 'user@example.com',
            sender_email: 'sender@example.com'
          }
        )
      end

      before do
        allow(Onetime::CustomDomain::MailerConfig)
          .to receive(:find_by_domain_id)
          .with('dom_nonexistent')
          .and_return(nil)
      end

      it 'falls back to nil sender_config when no config exists' do
        worker.work_with_params(message, delivery_info, metadata)

        expect(Onetime::Mail).to have_received(:deliver).with(
          :secret_link,
          hash_including(secret_key: 'abc123'),
          locale: 'en',
          sender_config: nil
        )
      end

      it 'still acknowledges the message' do
        worker.work_with_params(message, delivery_info, metadata)

        expect(worker.acked?).to be true
      end
    end

    context 'when MailerConfig lookup raises an error' do
      let(:message) do
        JSON.generate(
          template: 'secret_link',
          domain_id: 'dom_error',
          data: {
            secret_key: 'abc123',
            recipient: 'user@example.com',
            sender_email: 'sender@example.com'
          }
        )
      end

      before do
        allow(Onetime::CustomDomain::MailerConfig)
          .to receive(:find_by_domain_id)
          .with('dom_error')
          .and_raise(StandardError, 'Redis connection refused')
      end

      it 'gracefully falls back to nil sender_config' do
        worker.work_with_params(message, delivery_info, metadata)

        expect(Onetime::Mail).to have_received(:deliver).with(
          :secret_link,
          hash_including(secret_key: 'abc123'),
          locale: 'en',
          sender_config: nil
        )
      end

      it 'still delivers the email and acknowledges' do
        worker.work_with_params(message, delivery_info, metadata)

        expect(worker.acked?).to be true
      end
    end

    context 'delivery events (#4479)' do
      let(:message_id) { "evt-#{SecureRandom.hex(6)}" }
      let(:message) do
        JSON.generate(
          template: 'secret_viewed',
          correlation_id: 'notif-msg-1',
          event_type: 'secret.viewed',
          customer_extid: 'ur2a3b4c5d',
          data: { secret_key: 'abc123', to: 'user@example.com', locale: 'en' },
        )
      end

      def recorded
        Onetime::DeliveryEvent.recent(20)
      end

      before { Onetime::DeliveryEvent.events.clear }
      after  { Onetime::DeliveryEvent.events.clear }

      it 'records one terminal sent event carrying the correlation id from the payload' do
        allow(Onetime::Mail).to receive(:deliver).and_return(double('response', message_id: 'ses-0100'))

        worker.work_with_params(message, delivery_info, metadata)

        expect(worker.acked?).to be true
        expect(recorded.size).to eq(1)
        expect(recorded.first).to include(
          'channel' => 'email',
          'stage' => 'delivery',
          'outcome' => 'sent',
          'correlation_id' => 'notif-msg-1',
          'message_id' => message_id,
          'event_type' => 'secret.viewed',
          'template' => 'secret_viewed',
          'customer_id' => 'ur2a3b4c5d',
          'provider_message_id' => 'ses-0100',
          'attempt_count' => 1,
        )
        expect(recorded.first['provider']).to eq(Onetime::Mail::Mailer.backend_provider)
        expect(recorded.first.to_json).not_to include('user@example.com', 'abc123')
      end

      it 'records one failed event with the attempt count after retries are exhausted' do
        allow(Onetime::Mail).to receive(:deliver)
          .and_raise(Onetime::Mail::DeliveryError.new('SMTP delivery error: 451 try later for user@example.com', transient: true))

        worker.work_with_params(message, delivery_info, metadata)

        expect(worker.rejected?).to be true
        expect(recorded.size).to eq(1)
        expect(recorded.first).to include(
          'outcome' => 'failed',
          'reason' => 'retries_exhausted',
          'error_class' => 'Onetime::Mail::DeliveryError',
          'attempt_count' => 4,
          'correlation_id' => 'notif-msg-1',
        )
        expect(recorded.first).not_to have_key('error_message')
        expect(recorded.first.to_json).not_to include('user@example.com')
      end

      it 'records a permanent failure without retries' do
        allow(Onetime::Mail).to receive(:deliver)
          .and_raise(Onetime::Mail::DeliveryError.new('rejected', transient: false))

        worker.work_with_params(message, delivery_info, metadata)

        expect(recorded.first).to include('outcome' => 'failed', 'reason' => 'permanent', 'attempt_count' => 1)
      end

      it 'records skipped when the backend returns nil (suppressed recipient or delivery disabled)' do
        allow(Onetime::Mail).to receive(:deliver).and_return(nil)

        worker.work_with_params(message, delivery_info, metadata)

        expect(worker.acked?).to be true
        expect(recorded.first).to include('outcome' => 'skipped', 'reason' => 'not_dispatched')
      end

      it 'uses its own queue message id as the correlation id for a legacy payload' do
        legacy = JSON.generate(template: 'secret_link', data: { secret_key: 'abc123', recipient: 'user@example.com' })
        allow(Onetime::Mail).to receive(:deliver).and_return(double('response'))

        worker.work_with_params(legacy, delivery_info, metadata)

        expect(recorded.first).to include(
          'correlation_id' => message_id,
          'message_id' => message_id,
          'template' => 'secret_link',
        )
        expect(recorded.first).not_to have_key('event_type')
      end

      it 'records nothing for a duplicate message' do
        Familia.dbclient.setex("job:processed:#{message_id}", 3600, '1')

        worker.work_with_params(message, delivery_info, metadata)

        expect(worker.acked?).to be true
        expect(recorded).to be_empty
      end

      it 'records a failed invalid_message event for a malformed payload' do
        worker.work_with_params(JSON.generate(data: { to: 'user@example.com' }), delivery_info, metadata)

        expect(worker.rejected?).to be true
        expect(recorded.size).to eq(1)
        expect(recorded.first).to include(
          'outcome' => 'failed',
          'reason' => 'invalid_message',
          'error_class' => 'Onetime::Jobs::Workers::EmailWorker::InvalidMessage',
        )
        expect(recorded.first).not_to have_key('attempt_count')
        expect(Onetime::Mail).not_to have_received(:deliver)
        expect(retry_delays).to be_empty
      end

      context 'when parsing rejects the message before delivery' do
        before { allow(Onetime::DeliveryEvent).to receive(:record).and_call_original }

        shared_examples 'an observable parse rejection' do
          it 'records one failed event using only the envelope id and zero delivery attempts' do
            expect(worker).to receive(:reject!).once.and_call_original
            expect(worker).not_to receive(:claim_processing_lease)

            settled = worker.work_with_params(invalid_message, delivery_info, invalid_metadata)

            expect(settled).to eq(:reject)
            expect(worker.rejected?).to be true
            expect(worker.acked?).to be false
            expect(Onetime::Mail).not_to have_received(:deliver)
            expect(Onetime::Mail).not_to have_received(:deliver_raw)
            expect(Onetime::DeliveryEvent).to have_received(:record).once.with(hash_including(
              channel: 'email',
              stage: 'delivery',
              outcome: 'failed',
              reason: 'invalid_message',
              message_id: message_id,
              correlation_id: message_id,
              attempt_count: 0,
              event_type: nil,
              template: nil,
              customer_id: nil,
            ))
            expect(recorded.size).to eq(1)
            expect(recorded.first).to include(
              'outcome' => 'failed',
              'reason' => 'invalid_message',
              'message_id' => message_id,
              'correlation_id' => message_id,
            )
            # DeliveryEvent currently omits zero counts from the stored shape;
            # the recorder call above verifies that no delivery was attempted.
            expect(recorded.first.keys & %w[event_type template customer_id error_class error_message]).to be_empty
            expect(recorded.first.to_json).not_to include('untrusted', 'user@example.com', 'abc123')
            expect(retry_delays).to be_empty
          end

          it 'still rejects once when recording the parse failure raises' do
            allow(Onetime::DeliveryEvent).to receive(:record).and_raise(RedisClient::CannotConnectError, 'down')
            expect(worker).to receive(:reject!).once.and_call_original

            worker.work_with_params(invalid_message, delivery_info, invalid_metadata)

            expect(worker.rejected?).to be true
            expect(worker.acked?).to be false
            expect(Onetime::DeliveryEvent).to have_received(:record).once
          end
        end

        context 'with malformed JSON' do
          let(:invalid_message) { '{"template":"untrusted","body":"abc123 user@example.com"' }
          let(:invalid_metadata) { metadata }

          include_examples 'an observable parse rejection'
        end

        context 'with a JSON null body' do
          let(:invalid_message) { 'null' }
          let(:invalid_metadata) { metadata }

          include_examples 'an observable parse rejection'

          it 'logs why the message was rejected' do
            allow(worker).to receive(:log_error).and_call_original

            worker.work_with_params(invalid_message, delivery_info, invalid_metadata)

            expect(worker).to have_received(:log_error).with('Message payload is null', message_id: message_id)
          end
        end

        context 'with an unsupported schema' do
          let(:invalid_message) do
            JSON.generate(
              template: 'untrusted',
              correlation_id: 'untrusted-correlation',
              event_type: 'untrusted.event',
              customer_extid: 'uruntrusted',
              data: { secret_key: 'abc123', to: 'user@example.com' },
            )
          end
          let(:invalid_metadata) do
            MetadataStub.new(message_id: message_id, headers: { 'x-schema-version' => 999 })
          end

          include_examples 'an observable parse rejection'
        end
      end

      context 'with a backend that does not transmit' do
        let(:message) do
          JSON.generate(
            raw: true,
            correlation_id: 'notif-msg-1',
            email: { to: 'user@example.com', from: 'noreply@example.com', subject: 'Hello', body: 'Body' },
          )
        end

        def sent_count_today
          Onetime::DeliveryEvent.daily_counts(1).first[:counts].fetch('email:delivery:sent', 0)
        end

        before do
          # Run the real mail path; only the provider choice is controlled.
          allow(Onetime::Mail).to receive(:deliver_raw).and_call_original
          allow(Onetime::Mail::Mailer).to receive(:determine_provider).and_return(provider)
          allow(Onetime::Mail::Delivery::Logger).to receive(:output).and_return(StringIO.new)
          Onetime::Mail::Mailer.reset!
        end

        after { Onetime::Mail::Mailer.reset! }

        shared_examples 'a log-only delivery' do
          it 'acks and records one skipped log_only event, never sent' do
            sent_before = sent_count_today

            settled = worker.work_with_params(message, delivery_info, metadata)

            expect(settled).to eq(:ack)
            expect(Onetime::Mail::Mailer.delivery_backend).to be_a(Onetime::Mail::Delivery::Logger)
            expect(recorded.size).to eq(1)
            expect(recorded.first).to include(
              'outcome' => 'skipped',
              'reason' => 'log_only',
              'provider' => 'logger',
              'template' => 'raw',
              'correlation_id' => 'notif-msg-1',
              'attempt_count' => 1,
            )
            expect(recorded.first).not_to have_key('provider_message_id')
            expect(sent_count_today).to eq(sent_before)
          end
        end

        context 'with the logger backend' do
          let(:provider) { 'logger' }

          include_examples 'a log-only delivery'
        end

        context 'with an unknown provider that falls back to the logger' do
          let(:provider) { 'carrier-pigeon' }

          include_examples 'a log-only delivery'
        end

        context 'with delivery disabled' do
          let(:provider) { 'disabled' }

          it 'records one skipped not_dispatched event' do
            worker.work_with_params(message, delivery_info, metadata)

            expect(worker.acked?).to be true
            expect(recorded.size).to eq(1)
            expect(recorded.first).to include('outcome' => 'skipped', 'reason' => 'not_dispatched')
          end

          it 'names the disabled transport, which tells it apart from a suppressed recipient' do
            worker.work_with_params(message, delivery_info, metadata)

            expect(recorded.first).to include('provider' => 'disabled')
          end
        end
      end

      # R4-02: a recipient the demo mail policy refuses is a message
      # deliberately not sent. It used to raise DeliveryError, which the
      # worker recorded as failed/permanent and rejected to the DLQ.
      context 'with a recipient outside the demo mail list' do
        let(:backend) { Onetime::Mail::Delivery::SMTP.new(host: 'localhost') }
        let(:message) do
          JSON.generate(
            raw: true,
            correlation_id: 'notif-msg-1',
            email: { to: 'user@example.com', from: 'noreply@example.com', subject: 'Hello', body: 'Body' },
          )
        end

        before do
          # Run the real mail path; only the backend's own send is stubbed.
          allow(Onetime::Mail).to receive(:deliver_raw).and_call_original
          allow(Onetime).to receive(:demo_mode).and_return(
            Onetime::DemoMode.from_env('DEMO_MODE' => 'true', 'MAIL_ALLOWED_DOMAINS' => 'example.org'),
          )
          allow(Onetime::Mail::Mailer).to receive(:delivery_backend).and_return(backend)
          allow(backend).to receive(:deliver_with_settings)
        end

        it 'acks and records one skipped not_dispatched event, with nothing sent' do
          settled = worker.work_with_params(message, delivery_info, metadata)

          expect(settled).to eq(:ack)
          expect(worker.rejected?).to be_falsey
          expect(backend).not_to have_received(:deliver_with_settings)
          expect(recorded.size).to eq(1)
          expect(recorded.first).to include('outcome' => 'skipped', 'reason' => 'not_dispatched')
        end

        it 'sends to a recipient on the list' do
          allowed = JSON.generate(
            raw: true,
            email: { to: 'user@example.org', from: 'noreply@example.com', subject: 'Hello', body: 'Body' },
          )

          expect(worker.work_with_params(allowed, delivery_info, metadata)).to eq(:ack)
          expect(backend).to have_received(:deliver_with_settings).once
          expect(recorded.first).to include('outcome' => 'sent')
        end
      end

      context 'with the Mailkube backend' do
        let(:endpoint) { 'https://api.mailkube.com/mta/v1/emails' }
        let(:message) do
          JSON.generate(
            raw: true,
            correlation_id: 'notif-msg-1',
            email: { to: 'user@example.com', from: 'noreply@example.com', subject: 'Hello', body: 'Body' },
          )
        end

        def stub_accepted
          stub_request(:post, endpoint).to_return(
            status: 200,
            body: { 'id' => 'em_1', 'message_id' => '<em_1@mailkube.com>', 'status' => 'queued' }.to_json,
            headers: { 'Content-Type' => 'application/json' },
          )
        end

        def stub_api_error(status, name)
          stub_request(:post, endpoint).to_return(
            status: status,
            body: { 'name' => name, 'message' => name }.to_json,
            headers: { 'Content-Type' => 'application/json' },
          )
        end

        def sent_body
          body = nil
          expect(a_request(:post, endpoint).with { |req| body = JSON.parse(req.body) }).to have_been_made.once
          body
        end

        around do |example|
          ClimateControl.modify(MAILKUBE_API_KEY: 'mk_test-key') { example.run }
        end

        before do
          # Run the real mail path through Delivery::Mailkube; WebMock answers for the API.
          allow(Onetime::Mail).to receive(:deliver).and_call_original
          allow(Onetime::Mail).to receive(:deliver_raw).and_call_original
          stub_emailer_config(OT.conf.get('emailer').to_h.merge('mode' => 'mailkube'))
          Onetime::Mail::Mailer.reset!
        end

        after { Onetime::Mail::Mailer.reset! }

        it 'acks and records one sent event with the Mailkube message id' do
          stub_accepted

          settled = worker.work_with_params(message, delivery_info, metadata)

          expect(settled).to eq(:ack)
          expect(Onetime::Mail::Mailer.delivery_backend).to be_a(Onetime::Mail::Delivery::Mailkube)
          expect(recorded.size).to eq(1)
          expect(recorded.first).to include(
            'outcome' => 'sent',
            'provider' => 'mailkube',
            'provider_message_id' => 'em_1@mailkube.com',
            'attempt_count' => 1,
          )
          expect(sent_body).to include(
            'to' => 'user@example.com',
            'from' => 'noreply@example.com',
            'subject' => 'Hello',
            'text' => 'Body',
          )
        end

        context 'with a templated message' do
          let(:message) do
            JSON.generate(
              template: 'secret_link',
              data: { secret_key: 'abc123', share_domain: nil, recipient: 'user@example.com', sender_email: 'sender@example.com' },
            )
          end

          it 'sends the rendered text and HTML bodies' do
            stub_accepted

            worker.work_with_params(message, delivery_info, metadata)

            expect(worker.acked?).to be true
            body = sent_body
            expect(body['to']).to eq('user@example.com')
            expect(body['text']).to include('abc123')
            expect(body['html']).to include('abc123')
          end
        end

        it 'retries a 429 three times, then rejects with retries_exhausted' do
          stub_api_error(429, 'rate_limit_exceeded')

          worker.work_with_params(message, delivery_info, metadata)

          expect(worker.rejected?).to be true
          expect(a_request(:post, endpoint)).to have_been_made.times(4)
          expect(retry_delays.size).to eq(3)
          expect(recorded.first).to include('outcome' => 'failed', 'reason' => 'retries_exhausted', 'attempt_count' => 4)
        end

        it 'waits inline for a short provider cooldown before retrying a 429' do
          stub_request(:post, endpoint)
            .to_return(status: 429, body: '{"name":"rate_limit_exceeded"}', headers: { 'Retry-After' => '10' })
            .then.to_return(status: 200, body: '{"id":"em_1"}')

          expect(worker.work_with_params(message, delivery_info, metadata)).to eq(:ack)
          expect(retry_delays).to eq([10])
        end

        # Declares one test cooldown queue, with the options of the given
        # bucket, and routes every bucket to it.
        #
        # The worker picks the bucket for a redelivered message from the
        # seconds left on its cooldown key (reschedule_mailkube_delivery),
        # and TTL rounds to the nearest second: 3600 becomes 3599 half a
        # second after the key is written, and the worker then picks the
        # 600-second bucket. With only one bucket routed here, a slow run
        # published to a queue the example never declared, and the worker
        # requeued the message instead of acking it.
        def declare_cooldown_queue(channel, delivery_queue, ttl: nil, bucket: 3600)
          queues    = Onetime::Jobs::QueueConfig::MAILKUBE_COOLDOWN_QUEUES
          options   = Onetime::Jobs::QueueDeclarator.queue_options_for(queues.fetch(bucket))
          arguments = options.fetch(:arguments).merge('x-dead-letter-routing-key' => delivery_queue)
          arguments['x-message-ttl'] = ttl if ttl
          name = "#{delivery_queue}.cooldown"
          stub_const('Onetime::Jobs::QueueConfig::MAILKUBE_COOLDOWN_QUEUES', queues.transform_values { name })
          channel.queue(name, **options.merge(arguments: arguments))
        end

        def next_cooldown_delivery(queue)
          Timeout.timeout(10, Timeout::Error, 'RabbitMQ did not release the cooling message') do
            loop do
              delivery = queue.pop(manual_ack: false)
              return delivery if delivery.last

              sleep 0.01
            end
          end
        end

        it 'parks a long cooldown in RabbitMQ and delivers after it expires' do
          stub_request(:post, endpoint)
            .to_return(status: 429, body: '{"name":"rate_limit_exceeded"}', headers: { 'Retry-After' => '3600' })
          connection = Bunny.new(ENV.fetch('RABBITMQ_URL')).start
          channel    = connection.create_channel
          queue      = channel.queue("test.mailkube.expiry.#{SecureRandom.hex(6)}", durable: true)
          cooldown   = declare_cooldown_queue(channel, queue.name, ttl: 250)
          allow(worker).to receive(:opts).and_return(worker.opts.merge(amqp: ENV.fetch('RABBITMQ_URL'), vhost: nil))
          claim_key = Onetime::Jobs::QueueConfig.processing_claim_key(message_id)

          expect(worker.work_with_params(message, delivery_info, metadata)).to eq(:ack)
          expect(Familia.dbclient.ttl(claim_key)).to be_between(3590, 3600)
          redelivery_info, properties, payload = next_cooldown_delivery(queue)
          expect(payload).to eq(message)
          expect(properties.message_id).to eq(message_id)
          expect(properties.headers).to include(metadata.headers)
          expect(properties.headers.fetch('x-death').first).to include('reason' => 'expired', 'queue' => cooldown.name)

          expect(worker.work_with_params(payload, redelivery_info, properties)).to eq(:ack)
          expect(a_request(:post, endpoint)).to have_been_made.once
          expect(retry_delays).to be_empty
          expect(recorded).to be_empty

          Familia.dbclient.expire(claim_key, 0)
          stub_accepted
          redelivery_info, properties, payload = next_cooldown_delivery(queue)
          expect(properties.headers.fetch('x-death').first).to include('count' => 1)
          expect(worker.work_with_params(payload, redelivery_info, properties)).to eq(:ack)
          expect(recorded.first).to include('outcome' => 'sent')
        ensure
          cooldown&.delete
          queue&.delete
          connection&.close
        end

        it 'requeues the original if RabbitMQ cannot route the cooldown copy' do
          stub_request(:post, endpoint)
            .to_return(status: 429, body: '{"name":"rate_limit_exceeded"}', headers: { 'Retry-After' => '3600' })
          queues = Onetime::Jobs::QueueConfig::MAILKUBE_COOLDOWN_QUEUES
          stub_const('Onetime::Jobs::QueueConfig::MAILKUBE_COOLDOWN_QUEUES', queues.merge(3600 => "missing.#{SecureRandom.hex(6)}"))
          allow(worker).to receive(:opts).and_return(worker.opts.merge(amqp: ENV.fetch('RABBITMQ_URL'), vhost: nil))
          expect(worker).to receive(:sleep).with(15)

          expect(worker.work_with_params(message, delivery_info, metadata)).to eq(:requeue)
          claim_key = Onetime::Jobs::QueueConfig.processing_claim_key(message_id)
          expect(Familia.dbclient.get(claim_key)).to eq('mailkube_cooldown')
        end

        it 'uses the cooldown TTL when another worker takes over the claim' do
          dbclient  = Familia.dbclient
          claim_key = Onetime::Jobs::QueueConfig.processing_claim_key(message_id)
          dbclient.set(claim_key, 'mailkube_cooldown', ex: 10)

          # Swap in the new processing claim as soon as the worker reads
          # the cooldown state, including when it reads a transaction snapshot.
          take_over = -> { dbclient.set(claim_key, '1', ex: Onetime::Jobs::QueueConfig::IDEMPOTENCY_TTL) }
          allow(dbclient).to receive(:get).with(claim_key).and_wrap_original do |read, key|
            read.call(key).tap { take_over.call }
          end
          allow(dbclient).to receive(:multi).and_wrap_original do |read, &block|
            read.call(&block).tap { take_over.call }
          end

          route = Onetime::Jobs::QueueConfig::MAILKUBE_COOLDOWN_QUEUES.fetch(15)
          expect(worker).to receive(:republish_with_confirmation).with(message, anything, routing_key: route).and_return(true)
          expect(worker.work_with_params(message, delivery_info, metadata)).to eq(:ack)
        end

        [30, 3600].each do |retry_after|
          it "delivers fresh mail within five seconds with four #{retry_after}-second cooldowns" do
            thread_count = 4
            queue_name   = "test.mailkube.cooldown.#{SecureRandom.hex(6)}"
            broker_url   = ENV.fetch('RABBITMQ_URL')
            allow(Sneakers).to receive(:logger).and_return(Onetime.bunny_logger)

            cooling_ids     = Array.new(thread_count) { SecureRandom.uuid }
            fresh_id        = SecureRandom.uuid
            claim_keys      = (cooling_ids + [fresh_id]).map { |id| Onetime::Jobs::QueueConfig.processing_claim_key(id) }
            cooling_keys    = claim_keys.first(thread_count)
            fresh_recipient = 'fresh@example.com'
            delivered_at    = Queue.new
            cooling_started = Queue.new
            # An inline retry must wait for real time so this checks thread availability.
            allow(Onetime::Utils::RetryHelper).to receive(:sleep).and_call_original
            stub_request(:post, endpoint).to_return do |request|
              if JSON.parse(request.body).fetch('to') == fresh_recipient
                delivered_at << Process.clock_gettime(Process::CLOCK_MONOTONIC)
                { status: 200, body: '{"id":"em_fresh","message_id":"<em_fresh@mailkube.com>"}' }
              else
                cooling_started << true
                { status: 429, body: '{"name":"rate_limit_exceeded"}', headers: { 'Retry-After' => retry_after.to_s } }
              end
            end

            connection = Bunny.new(broker_url).start
            channel    = connection.create_channel
            cooldown   = declare_cooldown_queue(channel, queue_name, bucket: retry_after)
            options    = described_class.queue_opts.merge(
              amqp: broker_url,
              vhost: nil,
              exchange: '',
              threads: thread_count,
              prefetch: 10,
              handler: Sneakers::Handlers::Oneshot,
            )
            allow(described_class).to receive_messages(queue_name: queue_name, queue_opts: options)

            consumer = described_class.new
            allow(consumer).to receive(:metrics).and_return(Sneakers::Metrics::NullMetrics.new)
            consumer.run

            publish = ->(id, recipient) do
              payload = JSON.parse(message, symbolize_names: true)
              payload.fetch(:email).store(:to, recipient)
              channel.default_exchange.publish(payload.to_json, routing_key: queue_name, message_id: id, persistent: true)
            end

            cooling_ids.each { |id| publish.call(id, 'cooldown@example.com') }
            thread_count.times { cooling_started.pop(timeout: 10) || raise('A Mailkube cooldown did not start') }

            published_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            publish.call(fresh_id, fresh_recipient)
            accepted_at  = delivered_at.pop(timeout: 35) || raise('Fresh mail did not reach Mailkube within 35 seconds')
            latency      = accepted_at - published_at
            expect(latency).to be < 5, format('Fresh mail took %.2f seconds with four Mailkube cooldowns active', latency)
            expect(cooling_keys.all? { |key| Familia.dbclient.get(key) == 'mailkube_cooldown' }).to be true
            Timeout.timeout(10, Timeout::Error, 'RabbitMQ did not receive all four cooling messages') do
              sleep 0.01 until cooldown.message_count == thread_count
            end
          ensure
            consumer&.stop
            consumer&.queue&.channel&.connection&.close
            cooldown&.delete
            channel&.queue_delete(queue_name)
            connection&.close
            Familia.dbclient.del(*claim_keys) if claim_keys
          end
        end

        it 'keeps datastore failures in the delivery error path' do
          stub_request(:post, endpoint)
            .to_return(status: 429, body: '{"name":"rate_limit_exceeded"}', headers: { 'Retry-After' => '3600' })
          claim_key = Onetime::Jobs::QueueConfig.processing_claim_key(message_id)
          dbclient = Familia.dbclient
          allow(dbclient).to receive(:set).and_call_original
          allow(dbclient).to receive(:set).with(claim_key, 'mailkube_cooldown', ex: 3600)
            .and_raise(RedisClient::CannotConnectError)
          allow(dbclient).to receive(:get).with(claim_key).and_raise(RedisClient::CannotConnectError)

          expect(worker.work_with_params(message, delivery_info, metadata)).to eq(:reject)
          expect(recorded.first).to include('outcome' => 'failed', 'reason' => 'retries_exhausted')
          expect(retry_delays).to be_empty
        end

        it 'reuses the same idempotency key and body after a timeout' do
          requests = []
          stub_request(:post, endpoint).to_return do |request|
            requests << [request.headers['Idempotency-Key'], request.body]
            case requests.size
            when 1 then raise Net::ReadTimeout
            when 2 then { status: 409, body: '{"name":"concurrent_idempotent_requests"}' }
            else { status: 200, body: '{"id":"em_1"}' }
            end
          end

          expect(worker.work_with_params(message, delivery_info, metadata)).to eq(:ack)
          expect(requests.size).to eq(3)
          expect(requests.first.first).to match(/\Aots-mail-v1-\h{64}\z/)
          expect(requests.uniq).to eq([requests.first])
        end

        # A message rejected after its retries (every attempt timed out, so
        # Mailkube may have accepted one) is replayed from the DLQ under the
        # same message id. The replay renders the same body, so it sends the
        # same key and Mailkube answers with the first result instead of
        # sending a second email.
        it 'sends the same key when a replay of the message renders the same body' do
          keys = []
          stub_request(:post, endpoint).to_return do |request|
            keys << request.headers['Idempotency-Key']
            raise Net::ReadTimeout if keys.size <= 4

            { status: 200, body: '{"id":"em_1"}', headers: { 'Idempotent-Replayed' => 'true' } }
          end

          expect(worker.work_with_params(message, delivery_info, metadata)).to eq(:reject)
          expect(test_worker_class.new.work_with_params(message, delivery_info, metadata)).to eq(:ack)

          expect(keys.size).to eq(5)
          expect(keys.uniq.size).to eq(1)
        end

        # A template that renders the current time produces a new body on
        # the replay. Reusing the first key with it would get a 409 conflict
        # from Mailkube, a permanent refusal, and the email would be lost.
        it 'sends a new key when a replay of the message renders a different body' do
          keys = []
          stub_request(:post, endpoint).to_return do |request|
            keys << request.headers['Idempotency-Key']
            raise Net::ReadTimeout if keys.size <= 4

            { status: 200, body: '{"id":"em_2"}' }
          end
          rerendered                = JSON.parse(message, symbolize_names: true)
          rerendered[:email][:body] = 'Body, rendered a minute later'

          expect(worker.work_with_params(message, delivery_info, metadata)).to eq(:reject)
          expect(test_worker_class.new.work_with_params(rerendered.to_json, delivery_info, metadata)).to eq(:ack)

          expect(keys.first(4).uniq.size).to eq(1)
          expect(keys.last).not_to eq(keys.first)
        end

        it 'sends different keys for two messages with the same body' do
          keys = []
          stub_request(:post, endpoint).to_return do |request|
            keys << request.headers['Idempotency-Key']
            { status: 200, body: '{"id":"em_3"}' }
          end
          other_metadata = MetadataStub.new(message_id: 'test-msg-456', headers: { 'x-schema-version' => 1 })

          expect(worker.work_with_params(message, delivery_info, metadata)).to eq(:ack)
          expect(test_worker_class.new.work_with_params(message, delivery_info, other_metadata)).to eq(:ack)

          expect(keys.size).to eq(2)
          expect(keys.uniq.size).to eq(2)
        end

        shared_examples 'a permanent Mailkube refusal' do |status, name|
          it "rejects a #{status} #{name} without retrying" do
            stub_api_error(status, name)

            worker.work_with_params(message, delivery_info, metadata)

            expect(worker.rejected?).to be true
            expect(a_request(:post, endpoint)).to have_been_made.once
            expect(retry_delays).to be_empty
            expect(recorded.first).to include('outcome' => 'failed', 'reason' => 'permanent', 'attempt_count' => 1)
          end
        end

        include_examples 'a permanent Mailkube refusal', 422, 'from_domain_not_allowed'
        include_examples 'a permanent Mailkube refusal', 403, 'invalid_api_key'
      end

      context 'delivery status on the customer record' do
        let(:message) do
          JSON.generate(template: 'email_change_confirmation', data: { customer_objid: 'cust-objid-1' })
        end
        let(:customer) { double('customer') }

        before do
          allow(Onetime::Customer).to receive(:find_by_identifier).with('cust-objid-1').and_return(customer)
          allow(customer).to receive(:pending_email_delivery_status=)
        end

        it "is 'sent' when the backend accepted the message" do
          allow(Onetime::Mail).to receive(:deliver).and_return(double('response'))

          worker.work_with_params(message, delivery_info, metadata)

          expect(customer).to have_received(:pending_email_delivery_status=).with('sent')
        end

        it "is 'skipped' for a log-only delivery, and the message is still acked" do
          allow(Onetime::Mail).to receive(:deliver)
            .and_return(Onetime::Mail::Delivery::NotTransmitted.new(reason: 'log_only', response: {}))

          worker.work_with_params(message, delivery_info, metadata)

          expect(worker.acked?).to be true
          expect(customer).to have_received(:pending_email_delivery_status=).with('skipped')
        end

        it "is 'failed' when delivery fails" do
          allow(Onetime::Mail).to receive(:deliver)
            .and_raise(Onetime::Mail::DeliveryError.new('rejected', transient: false))

          worker.work_with_params(message, delivery_info, metadata)

          expect(customer).to have_received(:pending_email_delivery_status=).with('failed')
        end
      end

      context 'when the payload shape is invalid' do
        before { allow(Onetime::DeliveryEvent).to receive(:record).and_call_original }

        shared_examples 'a rejected invalid message' do
          it 'rejects without delivering and records exactly one failed invalid_message event' do
            expect(worker).not_to receive(:claim_processing_lease)

            settled = worker.work_with_params(invalid_message, delivery_info, metadata)

            expect(settled).to eq(:reject)
            expect(worker.rejected?).to be true
            expect(worker.acked?).to be false
            expect(Onetime::Mail).not_to have_received(:deliver)
            expect(Onetime::Mail).not_to have_received(:deliver_raw)
            expect(retry_delays).to be_empty
            expect(Onetime::DeliveryEvent).to have_received(:record).once
            expect(recorded.size).to eq(1)
            expect(recorded.first).to include(
              'channel' => 'email',
              'stage' => 'delivery',
              'outcome' => 'failed',
              'reason' => 'invalid_message',
              'message_id' => message_id,
            )
            expect(recorded.first).not_to have_key('attempt_count')
            expect(recorded.first.to_json).not_to include('user@example.com')
          end

          it 'still rejects once when recording raises' do
            allow(Onetime::DeliveryEvent).to receive(:record).and_raise(RedisClient::CannotConnectError, 'down')
            expect(worker).to receive(:reject!).once.and_call_original

            expect(worker.work_with_params(invalid_message, delivery_info, metadata)).to eq(:reject)
            expect(Onetime::DeliveryEvent).to have_received(:record).once
          end
        end

        context 'with a numeric template' do
          let(:invalid_message) { '{"template":123,"correlation_id":"probe-B","data":{}}' }

          include_examples 'a rejected invalid message'

          it 'keeps the correlation id and drops the mistyped template' do
            worker.work_with_params(invalid_message, delivery_info, metadata)

            expect(recorded.first).to include('correlation_id' => 'probe-B')
            expect(recorded.first).not_to have_key('template')
          end
        end

        context 'with a payload that is not an object' do
          let(:invalid_message) { '["secret_link", {"to": "user@example.com"}]' }

          include_examples 'a rejected invalid message'
        end

        context 'with data that is not an object' do
          let(:invalid_message) { JSON.generate(template: 'secret_link', data: 'user@example.com') }

          include_examples 'a rejected invalid message'
        end

        context 'with a raw message whose email is not an object' do
          let(:invalid_message) { JSON.generate(raw: true, email: 'user@example.com') }

          include_examples 'a rejected invalid message'
        end

        context 'with a raw message that has no recipient' do
          let(:invalid_message) { JSON.generate(raw: true, email: { subject: 'Hello' }) }

          include_examples 'a rejected invalid message'
        end

        # The mailer sends to a String, or to the first entry of an Array,
        # and turns anything else into its to_s: false would be sent to
        # "false" and 42 to "42".
        {
          'false' => false,
          'a number' => 42,
          'whitespace only' => ' ',
          'an empty list' => [],
          'a list whose first entry is not a string' => [nil, 'user@example.com'],
          'a list whose first entry is blank' => ['', 'user@example.com'],
          'an object' => { address: 'user@example.com' },
        }.each do |label, recipient|
          context "with a raw message whose recipient is #{label}" do
            let(:invalid_message) { JSON.generate(raw: true, email: { to: recipient, subject: 'Hello' }) }

            include_examples 'a rejected invalid message'
          end
        end

        context 'with a blank template' do
          let(:invalid_message) { JSON.generate(template: ' ', data: {}) }

          include_examples 'a rejected invalid message'
        end
      end

      context 'when the message has no message id' do
        let(:metadata) { MetadataStub.new(message_id: nil, headers: { 'x-schema-version' => 1 }) }

        it 'rejects it with one failed invalid_message event instead of acking it as a duplicate' do
          settled = worker.work_with_params(message, delivery_info, metadata)

          expect(settled).to eq(:reject)
          expect(Onetime::Mail).not_to have_received(:deliver)
          expect(recorded.size).to eq(1)
          expect(recorded.first).to include(
            'outcome' => 'failed', 'reason' => 'invalid_message', 'correlation_id' => 'notif-msg-1',
          )
          expect(recorded.first).not_to have_key('message_id')
        end
      end

      it 'records one failed event when the idempotency claim raises' do
        allow(worker).to receive(:claim_processing_lease).and_raise(RedisClient::CannotConnectError, 'down')

        settled = worker.work_with_params(message, delivery_info, metadata)

        expect(settled).to eq(:reject)
        expect(Onetime::Mail).not_to have_received(:deliver)
        expect(recorded.size).to eq(1)
        expect(recorded.first).to include(
          'outcome' => 'failed',
          'reason' => 'error',
          'error_class' => 'RedisClient::CannotConnectError',
          'correlation_id' => 'notif-msg-1',
        )
        expect(recorded.first).not_to have_key('attempt_count')
      end

      it 'does not retry a message the mailer rejects as invalid' do
        allow(Onetime::Mail).to receive(:deliver).and_raise(ArgumentError, 'Unknown template: secret_viewed')

        worker.work_with_params(message, delivery_info, metadata)

        expect(worker.rejected?).to be true
        expect(Onetime::Mail).to have_received(:deliver).once
        expect(retry_delays).to be_empty
        expect(recorded.size).to eq(1)
        expect(recorded.first).to include(
          'outcome' => 'failed', 'reason' => 'invalid_message', 'error_class' => 'ArgumentError', 'attempt_count' => 1,
        )
      end

      it 'records nothing for a ping message without a data object' do
        expect(Onetime::DeliveryEvent).not_to receive(:record)

        settled = worker.work_with_params(JSON.generate(template: 'ping_test'), delivery_info, metadata)

        expect(settled).to eq(:ack)
        expect(recorded).to be_empty
      end

      it 'records both terminal events for overlapping calls on the same worker instance' do
        first_started = Queue.new
        release_first = Queue.new
        worker_instance = worker
        first_message = JSON.generate(template: 'secret_viewed', data: { secret_key: 'first' })
        second_message = JSON.generate(template: 'secret_viewed', data: { secret_key: 'second' })
        first_metadata = MetadataStub.new(message_id: "#{message_id}-first", headers: { 'x-schema-version' => 1 })
        second_metadata = MetadataStub.new(message_id: "#{message_id}-second", headers: { 'x-schema-version' => 1 })
        envelope = delivery_info
        response = double('response', message_id: 'provider-first')
        allow(Onetime::Mail).to receive(:deliver) do |_template, data, **_options|
          if data[:secret_key] == 'first'
            first_started << true
            release_first.pop
            response
          else
            raise Onetime::Mail::DeliveryError.new('rejected', transient: false)
          end
        end

        first_thread = Thread.new { worker_instance.work_with_params(first_message, envelope, first_metadata) }
        Timeout.timeout(10) { first_started.pop }
        worker_instance.work_with_params(second_message, envelope, second_metadata)
        release_first << true
        Timeout.timeout(10) { first_thread.value }

        expect(recorded.size).to eq(2)
        events = recorded.to_h { |event| [event['message_id'], event] }
        expect(events.fetch(first_metadata.message_id)).to include(
          'outcome' => 'sent', 'correlation_id' => first_metadata.message_id, 'attempt_count' => 1,
        )
        expect(events.fetch(second_metadata.message_id)).to include(
          'outcome' => 'failed', 'reason' => 'permanent', 'correlation_id' => second_metadata.message_id,
          'attempt_count' => 1,
        )
      ensure
        first_thread&.kill
        first_thread&.join
      end

      it 'keeps the single sent event when acknowledgment raises after successful delivery' do
        allow(Onetime::Mail).to receive(:deliver).and_return(double('response'))
        allow(worker).to receive(:ack!).and_raise(StandardError, 'ack failed')
        expect(Onetime::DeliveryEvent).to receive(:record).once.and_call_original

        worker.work_with_params(message, delivery_info, metadata)

        expect(worker.rejected?).to be true
        expect(recorded.size).to eq(1)
        expect(recorded.first).to include('outcome' => 'sent', 'message_id' => message_id, 'attempt_count' => 1)
      end

      it 'does not record again when recording fails and acknowledgment then raises' do
        allow(Onetime::Mail).to receive(:deliver).and_return(double('response'))
        allow(worker).to receive(:ack!).and_raise(StandardError, 'ack failed')
        expect(Onetime::DeliveryEvent).to receive(:record).once
          .with(hash_including(outcome: 'sent', message_id: message_id))
          .and_raise(RedisClient::CannotConnectError, 'down')

        worker.work_with_params(message, delivery_info, metadata)

        expect(worker.rejected?).to be true
        expect(recorded).to be_empty
      end

      it 'records nothing for a ping message' do
        ping = JSON.generate(template: 'ping_test', data: { test: true, ping_id: 'ping-1' })
        expect(worker).not_to receive(:claim_processing_lease)
        expect(Onetime::DeliveryEvent).not_to receive(:record)

        worker.work_with_params(ping, delivery_info, metadata)

        expect(worker.acked?).to be true
        expect(Onetime::Mail).not_to have_received(:deliver)
        expect(recorded).to be_empty
      end

      it 'does not reset an in-flight guard when another call starts before acknowledgment fails' do
        first_at_ack = Queue.new
        release_first_ack = Queue.new
        second_started = Queue.new
        release_second = Queue.new
        worker_instance = worker
        first_message = JSON.generate(template: 'secret_viewed', data: { secret_key: 'first' })
        second_message = JSON.generate(template: 'secret_viewed', data: { secret_key: 'second' })
        first_metadata = MetadataStub.new(message_id: "#{message_id}-first", headers: { 'x-schema-version' => 1 })
        second_metadata = MetadataStub.new(message_id: "#{message_id}-second", headers: { 'x-schema-version' => 1 })
        envelope = delivery_info
        response = double('response')
        allow(Onetime::Mail).to receive(:deliver) do |_template, data, **_options|
          if data[:secret_key] == 'second'
            second_started << true
            release_second.pop
          end
          response
        end
        first_ack = true
        allow(worker_instance).to receive(:ack!) do
          if first_ack
            first_ack = false
            first_at_ack << true
            release_first_ack.pop
            raise StandardError, 'ack failed'
          end
        end

        first_thread = Thread.new { worker_instance.work_with_params(first_message, envelope, first_metadata) }
        Timeout.timeout(10) { first_at_ack.pop }
        second_thread = Thread.new { worker_instance.work_with_params(second_message, envelope, second_metadata) }
        Timeout.timeout(10) { second_started.pop }
        release_first_ack << true
        Timeout.timeout(10) { first_thread.value }
        release_second << true
        Timeout.timeout(10) { second_thread.value }

        expect(recorded.size).to eq(2)
        expect(recorded.map { |event| event['outcome'] }).to eq(%w[sent sent])
        expect(recorded.map { |event| event['message_id'] }).to contain_exactly(
          first_metadata.message_id, second_metadata.message_id,
        )
      ensure
        first_thread&.kill
        second_thread&.kill
        first_thread&.join
        second_thread&.join
      end

      it 'still acknowledges when event recording fails' do
        allow(Onetime::Mail).to receive(:deliver).and_return(double('response'))
        allow(Onetime::DeliveryEvent).to receive(:record).and_raise(RedisClient::CannotConnectError, 'down')

        worker.work_with_params(message, delivery_info, metadata)

        expect(worker.acked?).to be true
        expect(worker.rejected?).to be false
      end
    end
  end
end
