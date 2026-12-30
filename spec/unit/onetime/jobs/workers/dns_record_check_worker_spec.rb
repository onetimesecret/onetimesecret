# spec/unit/onetime/jobs/workers/dns_record_check_worker_spec.rb
#
# frozen_string_literal: true

# Unit tests for DnsRecordCheckWorker's dns_verified computation (issue #4047).
#
# Regression: dns_verified used to be `records.all? { value_matches }`, so an
# EMPTY record set (domain not provisioned, or every record optional) read as
# verified — [].all? is vacuously true. It is now `records.any? && all_matched`:
# absence of evidence is not verification.
#
# Seams: the worker is instantiated for real (Sneakers::Queue does not connect
# until subscribe), but everything stateful is stubbed — trace context yields
# straight through, the idempotency claim is granted, MailerConfig lookup and
# the sender strategy return doubles, and the logger is a null object. Writes
# go through MailerConfig.record_job_result!, stubbed to yield a double for
# the stored record. ack! / reject! are Sneakers methods that just return
# symbols; asserting on the return value pins the outcome.

require 'spec_helper'
require 'onetime/jobs/workers/dns_record_check_worker'

RSpec.describe Onetime::Jobs::Workers::DnsRecordCheckWorker do
  let(:worker) { described_class.new }

  let(:delivery_info) do
    double('DeliveryInfo', delivery_tag: 1, routing_key: described_class::QUEUE_NAME, redelivered?: false)
  end
  let(:amqp_metadata) { double('MessageProperties', message_id: 'msg-4047', headers: nil) }
  let(:msg) { { domain_id: 'domain-abc', requested_at: '2026-08-08T00:00:00Z' }.to_json }

  let(:dns_check_results_key) { double('dns_check_results', :value= => nil) }
  let(:mailer_config) do
    double('MailerConfig', domain_id: 'domain-abc', from_address: 'sender@example.com', effective_provider: 'lettermint')
  end
  let(:stored) do
    double(
      'stored MailerConfig',
      :dns_check_status= => nil,
      :dns_verified= => nil,
      :dns_check_completed_at= => nil,
      :last_error= => nil,
      :updated= => nil,
      derive_verification_status: nil,
      assign_sender_domain_proof: nil,
      provider_check_status: 'pending',
      dns_check_results: dns_check_results_key,
    )
  end
  # Writes land on `stored`; nil = the record is gone or its address changed
  let(:stored_on_write) { stored }
  let(:strategy) { double('SenderStrategy', check_dns_records: { records: dns_records, checked_at: Time.now }) }

  before do
    allow(worker).to receive(:logger).and_return(double('logger').as_null_object)
    allow(worker).to receive(:with_trace_context).and_yield
    allow(worker).to receive(:claim_processing_lease).and_return(true)
    allow(worker).to receive(:complete_processing_claim).and_return(true)
    allow(Onetime::CustomDomain).to receive(:find_by_identifier)
      .with('domain-abc').and_return(instance_double(Onetime::CustomDomain, identifier: 'domain-abc'))
    allow(Onetime::CustomDomain::MailerConfig).to receive(:find_by_domain_id)
      .with('domain-abc').and_return(mailer_config)
    allow(Onetime::Mail::SenderStrategies).to receive(:for_provider)
      .with('lettermint').and_return(strategy)
    allow(Onetime::CustomDomain::MailerConfig).to receive(:record_job_result!)
      .with('domain-abc', 'sender@example.com', any_args) do |*_args, &block|
        [stored_on_write, block.call(stored_on_write)] if stored_on_write
      end
  end

  def work
    worker.work_with_params(msg, delivery_info, amqp_metadata)
  end

  describe 'dns_verified computation' do
    context 'with an empty record set (the #4047 vacuous-truth regression)' do
      let(:dns_records) { [] }

      it 'sets dns_verified false — absence of evidence is not verification' do
        expect(work).to eq(:ack)
        expect(stored).to have_received(:dns_verified=).with(false)
      end

      it 'still persists the (empty) fact-finding results and completion' do
        work
        expect(dns_check_results_key).to have_received(:value=).with([])
        expect(stored).to have_received(:dns_check_status=)
          .with(Onetime::Jobs::Workers::JobLifecycle::COMPLETED)
      end
    end

    context 'when every record matched' do
      let(:dns_records) do
        [
          { 'type' => 'CNAME', 'name' => 'a.example.com', 'value_matches' => true },
          { 'type' => 'TXT', 'name' => 'b.example.com', 'value_matches' => true },
        ]
      end

      it 'sets dns_verified true' do
        expect(work).to eq(:ack)
        expect(stored).to have_received(:dns_verified=).with(true)
      end
    end

    context 'when records use symbol keys' do
      let(:dns_records) { [{ type: 'TXT', name: 'a.example.com', value_matches: true }] }

      it 'still recognizes the match' do
        work
        expect(stored).to have_received(:dns_verified=).with(true)
      end
    end

    context 'when one record does not match' do
      let(:dns_records) do
        [
          { 'type' => 'CNAME', 'name' => 'a.example.com', 'value_matches' => true },
          { 'type' => 'TXT', 'name' => 'b.example.com', 'value_matches' => false, 'error' => 'ambiguous_record_set' },
        ]
      end

      it 'sets dns_verified false' do
        expect(work).to eq(:ack)
        expect(stored).to have_received(:dns_verified=).with(false)
      end
    end

    context 'when the strategy result has no records key' do
      let(:strategy) { double('SenderStrategy', check_dns_records: { checked_at: Time.now }) }
      let(:dns_records) { nil }

      it 'treats nil records as empty and sets dns_verified false' do
        work
        expect(stored).to have_received(:dns_verified=).with(false)
      end
    end
  end

  # A record nobody answered for is not a mismatch: the outcome is unknown.
  describe 'a lookup that got no answer' do
    let(:matching) { { 'type' => 'CNAME', 'name' => 'a.example.com', 'value_matches' => true, 'error' => nil } }
    let(:unanswered) { { 'type' => 'TXT', 'name' => 'b.example.com', 'value_matches' => false, 'error' => 'timeout' } }
    let(:mismatch) { { 'type' => 'TXT', 'name' => 'c.example.com', 'value_matches' => false, 'error' => nil } }

    context 'when the other records matched' do
      let(:dns_records) { [matching, unanswered] }

      it 'completes the check with an unknown outcome' do
        expect(work).to eq(:ack)
        expect(stored).to have_received(:dns_verified=).with(nil)
        expect(stored).to have_received(:dns_check_status=).with(Onetime::Jobs::Workers::JobLifecycle::COMPLETED)
      end
    end

    context 'when another record has another value' do
      let(:dns_records) { [unanswered, mismatch] }

      it 'sets dns_verified false' do
        work
        expect(stored).to have_received(:dns_verified=).with(false)
      end
    end
  end

  # The stored record is a real (unsaved) MailerConfig here, so the status
  # is the one the model derives.
  describe 'the status the config reads after the check' do
    let(:lifecycle) { Onetime::Jobs::Workers::JobLifecycle }
    let(:status_before) { 'verified' }
    let(:provider_check) { { provider_check_status: lifecycle::COMPLETED, provider_verified: 'true' } }
    let(:stored) do
      Onetime::CustomDomain::MailerConfig.new(
        domain_id: 'domain-abc',
        from_address: 'sender@example.com',
        verification_status: status_before,
        dns_check_status: lifecycle::QUEUED,
        **provider_check,
      )
    end

    before { allow(stored).to receive(:dns_check_results).and_return(dns_check_results_key) }

    context 'when a nameserver did not answer' do
      let(:dns_records) { [{ 'value_matches' => false, 'error' => 'timeout' }] }

      it 'stays verified for a verified sender' do
        work
        expect(stored.verification_status).to eq('verified')
        expect(stored).to be_last_check_inconclusive
      end

      context 'when the sender was never verified' do
        let(:status_before) { 'pending' }

        it 'is failed' do
          work
          expect(stored.verification_status).to eq('failed')
        end
      end
    end

    context 'when a record is missing' do
      let(:dns_records) { [{ 'value_matches' => false, 'error' => nil }] }

      it 'is failed for a verified sender' do
        work
        expect(stored.verification_status).to eq('failed')
      end

      context 'while the provider check still runs' do
        let(:provider_check) { { provider_check_status: lifecycle::PROCESSING, provider_verified: nil } }

        it 'is no longer verified' do
          work
          expect(stored.verification_status).to eq('pending')
        end
      end
    end

    # DNS has answered; only the write of the outcome failed.
    context 'when the write of the outcome fails' do
      before do
        writes = 0
        allow(Onetime::CustomDomain::MailerConfig).to receive(:record_job_result!) do |*_args, **_options, &block|
          writes += 1 # the first marks the check as processing
          raise Familia::OptimisticLockError, 'changed during 3 attempts' if writes == 2

          [stored, block.call(stored)]
        end
      end

      context 'when a record is missing' do
        let(:dns_records) { [{ 'value_matches' => false, 'error' => nil }] }

        it 'is failed for a verified sender' do
          expect(work).to eq(:reject)
          expect([stored.dns_check_status, stored.verification_status]).to eq([lifecycle::FAILED, 'failed'])
          expect(stored.parse_boolean_field(stored.dns_verified)).to be(false)
        end

        context 'for a message of an earlier check request' do
          let(:msg) { { domain_id: 'domain-abc', check_request_id: 'request-1' }.to_json }

          before { stored.dns_check_request_id = 'request-2' }

          it 'is failed for a verified sender' do
            expect(work).to eq(:reject)
            expect(stored.verification_status).to eq('failed')
          end
        end
      end

      context 'when every record matched' do
        let(:dns_records) { [{ 'value_matches' => true, 'error' => nil }] }

        it 'stays verified for a verified sender, with an unknown outcome' do
          expect(work).to eq(:reject)
          expect([stored.dns_check_status, stored.verification_status]).to eq([lifecycle::FAILED, 'verified'])
          expect(stored.dns_verified).to be_nil
        end
      end
    end

    # The provider check has finished: no later write settles the status.
    context 'when the check crashes' do
      let(:dns_records) { [] }

      before { allow(strategy).to receive(:check_dns_records).and_raise(ArgumentError, 'check broke') }

      it 'stays verified for a verified sender' do
        expect(work).to eq(:reject)
        expect([stored.dns_check_status, stored.verification_status]).to eq([lifecycle::FAILED, 'verified'])
        expect(stored).to be_last_check_inconclusive
      end

      context 'for a message of an earlier check request' do
        let(:msg) { { domain_id: 'domain-abc', check_request_id: 'request-1' }.to_json }

        before { stored.dns_check_request_id = 'request-2' }

        it 'leaves the check of a verified sender to the newer request' do
          expect(work).to eq(:reject)
          expect([stored.dns_check_status, stored.verification_status, stored.last_error.to_s])
            .to eq([lifecycle::QUEUED, 'verified', ''])
        end
      end

      context 'when the sender was never verified' do
        let(:status_before) { 'pending' }

        it 'is failed, not left pending' do
          expect(work).to eq(:reject)
          expect([stored.dns_check_status, stored.verification_status]).to eq([lifecycle::FAILED, 'failed'])
        end
      end
    end
  end

  describe 'a record deleted, or moved to another address, while the job runs' do
    let(:dns_records) { [{ 'type' => 'TXT', 'name' => 'a.example.com', 'value_matches' => true }] }
    let(:stored_on_write) { nil }

    it 'acks without checking DNS or writing results' do
      expect(work).to eq(:ack)
      expect(strategy).not_to have_received(:check_dns_records)
      expect(dns_check_results_key).not_to have_received(:value=)
      expect(worker).to have_received(:complete_processing_claim).with('msg-4047')
    end
  end

  # A redelivered message of an earlier request runs, and its result is
  # recorded. Until then it leaves the newer request's check of a verified
  # config as it is, and treats any other as its own.
  describe 'a message of an earlier check request' do
    let(:dns_records) { [{ 'value_matches' => false }] }
    let(:msg) { { domain_id: 'domain-abc', check_request_id: 'request-1' }.to_json }
    let(:lifecycle) { Onetime::Jobs::Workers::JobLifecycle }

    it 'records its result without marking the check of a verified config as processing' do
      allow(stored).to receive_messages(dns_check_request_id: 'request-2', verified?: true)

      expect(work).to eq(:ack)
      expect(stored).not_to have_received(:dns_check_status=).with(lifecycle::PROCESSING)
      expect(stored).to have_received(:dns_check_status=).with(lifecycle::COMPLETED)
      expect(stored).to have_received(:dns_verified=).with(false)
    end

    it 'marks the check as processing when the config is not verified' do
      allow(stored).to receive_messages(dns_check_request_id: 'request-2', verified?: false)

      expect(work).to eq(:ack)
      expect(stored).to have_received(:dns_check_status=).with(lifecycle::PROCESSING)
    end

    it 'marks the check of a verified config as processing when the request is the stored one' do
      allow(stored).to receive_messages(dns_check_request_id: 'request-1', verified?: true)

      expect(work).to eq(:ack)
      expect(stored).to have_received(:dns_check_status=).with(lifecycle::PROCESSING)
    end

    it 'marks the check of a verified config as processing when the config has no mark' do
      allow(stored).to receive_messages(dns_check_request_id: '', verified?: true)

      expect(work).to eq(:ack)
      expect(stored).to have_received(:dns_check_status=).with(lifecycle::PROCESSING)
    end
  end

  describe 'an unsettled delivery' do
    let(:dns_records) { [{ 'value_matches' => true }] }
    let(:delivery_info) do
      double('DeliveryInfo', delivery_tag: 2, routing_key: described_class::QUEUE_NAME, redelivered?: true)
    end

    it 'passes the broker redelivery flag to the lease and completes after checking DNS' do
      expect(work).to eq(:ack)
      expect(worker).to have_received(:claim_processing_lease).with('msg-4047', redelivered: true)
      expect(strategy).to have_received(:check_dns_records)
      expect(worker).to have_received(:complete_processing_claim).with('msg-4047')
    end
  end

  describe 'a deleted mailer config' do
    let(:dns_records) { [] }

    it 'completes the lease before acknowledging the missing config' do
      allow(Onetime::CustomDomain::MailerConfig).to receive(:find_by_domain_id).and_return(nil)

      expect(work).to eq(:ack)
      expect(strategy).not_to have_received(:check_dns_records)
      expect(worker).to have_received(:complete_processing_claim).with('msg-4047')
    end
  end

  # The refusal is raised by the lease claim, before the worker loads the
  # config: without a write of its own the check an earlier delivery marked
  # as processing would stay that way.
  describe 'a redelivery refused at the lease takeover limit' do
    let(:dns_records) { [] }
    let(:lifecycle) { Onetime::Jobs::Workers::JobLifecycle }
    let(:stored_check_status) { lifecycle::PROCESSING }

    before do
      allow(worker).to receive(:claim_processing_lease).and_raise(
        Onetime::Jobs::Workers::BaseWorker::LeaseTakeoverLimitReached, 'Processing lease already taken over 3 times'
      )
      allow(stored).to receive(:dns_check_status).and_return(stored_check_status)
      # The guarded write: the block runs only while the condition is true
      # for the stored record.
      allow(Onetime::CustomDomain::MailerConfig).to receive(:update_for_domain_if)
        .with('domain-abc', anything) do |_domain_id, condition, &block|
          [stored, block.call(stored)] if condition.call(stored)
        end
    end

    it 'closes the DNS check as failed and rejects the message' do
      expect(work).to eq(:reject)
      expect(stored).to have_received(:dns_check_status=).with(lifecycle::FAILED)
      expect(stored).to have_received(:dns_check_completed_at=)
      expect(stored).to have_received(:last_error=).with(/did not finish/)
      expect(stored).to have_received(:derive_verification_status)
      expect(strategy).not_to have_received(:check_dns_records)
    end

    # The refused message produced no outcome: the field keeps what another
    # check stored, and two "true" outcomes beside two terminal statuses
    # derive 'verified'. The outcome is cleared before the status is derived.
    it 'clears the outcome another check stored, before deriving the status' do
      order = []
      allow(stored).to receive(:dns_verified=) { |value| order << [:dns_verified, value] }
      allow(stored).to receive(:derive_verification_status) { order << :derive }

      work

      expect(order).to eq([[:dns_verified, nil], :derive])
    end

    context 'when the check is still queued' do
      let(:stored_check_status) { lifecycle::QUEUED }

      it 'closes it as failed too' do
        expect(work).to eq(:reject)
        expect(stored).to have_received(:dns_check_status=).with(lifecycle::FAILED)
      end
    end

    context 'when a later check already completed' do
      let(:stored_check_status) { lifecycle::COMPLETED }

      it 'rejects the message and leaves that result alone' do
        expect(work).to eq(:reject)
        expect(stored).not_to have_received(:dns_check_status=)
        expect(stored).not_to have_received(:last_error=)
      end
    end

    context 'when the message is of an earlier check request' do
      let(:msg) { { domain_id: 'domain-abc', check_request_id: 'request-1' }.to_json }

      it 'leaves the check of a verified config to the newer request' do
        allow(stored).to receive_messages(dns_check_request_id: 'request-2', verified?: true)

        expect(work).to eq(:reject)
        expect(stored).not_to have_received(:dns_check_status=)
        expect(stored).not_to have_received(:last_error=)
      end

      it 'closes the active check of any other config' do
        allow(stored).to receive_messages(dns_check_request_id: 'request-2', verified?: false)

        expect(work).to eq(:reject)
        expect(stored).to have_received(:dns_check_status=).with(lifecycle::FAILED)
        expect(stored).to have_received(:dns_verified=).with(nil)
        expect(stored).to have_received(:derive_verification_status)
      end
    end

    it 'still rejects the message when the write fails' do
      allow(Onetime::CustomDomain::MailerConfig).to receive(:update_for_domain_if)
        .and_raise(Familia::OptimisticLockError, 'still changing')

      expect(work).to eq(:reject)
    end
  end
end
