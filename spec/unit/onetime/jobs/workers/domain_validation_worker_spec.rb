# spec/unit/onetime/jobs/workers/domain_validation_worker_spec.rb
#
# frozen_string_literal: true

# Unit tests for DomainValidationWorker's provider_verified persistence.
#
# Regression: sender strategies used to return verified: false on ANY error
# (rotated/revoked API key, 401/5xx, transport failure), which the worker
# persisted as provider_verified = false — silently demoting a previously
# VERIFIED custom sender domain to failed on the next scheduled check.
#
# The contract is now tri-state: strategies return verified: nil when the
# answer could not be determined, and the worker must leave the stored
# provider_verified untouched in that case (not assigned),
# mirroring what its outer rescue path already did. DNS fallback applies
# ONLY when the check never ran at all (no credentials / smtp provider) —
# distinguished by provider_result being nil, not by the verified value.
#
# Seams: same pattern as dns_record_check_worker_spec — the worker is
# instantiated for real, trace context yields straight through, the
# idempotency claim is granted, MailerConfig lookup / operation / strategy
# return doubles, and the logger is a null object. Writes go through
# MailerConfig.record_job_result!, stubbed to yield a double for the stored
# record.

require 'spec_helper'
require 'onetime/jobs/workers/domain_validation_worker'
require 'onetime/mail/sender_strategies'

RSpec.describe Onetime::Jobs::Workers::DomainValidationWorker do
  let(:worker) { described_class.new }

  let(:delivery_info) do
    double('DeliveryInfo', delivery_tag: 1, routing_key: described_class::QUEUE_NAME, redelivered?: false)
  end
  let(:amqp_metadata) { double('MessageProperties', message_id: 'msg-provider-tristate', headers: nil) }
  let(:msg) { { domain_id: 'domain-abc', requested_at: '2026-08-11T00:00:00Z' }.to_json }

  let(:provider_dns_data_key) { double('provider_dns_data', value: {}, :value= => nil) }
  let(:mailer_config) do
    double('MailerConfig', domain_id: 'domain-abc', from_address: 'sender@example.com', effective_provider: 'smtp2go')
  end
  let(:stored) do
    double(
      'stored MailerConfig',
      provider_dns_data: provider_dns_data_key,
      provider_verified: 'true', # previously verified (stored value)
      :provider_verified= => nil,
      :provider_check_status= => nil,
      :provider_check_completed_at= => nil,
      :last_error= => nil,
      :updated= => nil,
      derive_verification_status: nil,
      jobs_completed?: false,
      dns_check_status: 'processing',
    )
  end

  # DNS validation result from ValidateSenderDomain (the operation the worker
  # runs before the provider check). all_verified drives the degraded-mode
  # fallback when no provider check ran.
  let(:dns_result) { validation_result }

  def validation_result(**values)
    Onetime::Operations::ValidateSenderDomain::Result.new(
      domain: 'example.com',
      provider: 'smtp2go',
      dns_records: [{ verified: true }],
      all_verified: true,
      verification_status: 'verified',
      verified_at: nil,
      persisted: false,
      error: nil,
      rate_limit: nil,
      **values,
    )
  end

  let(:strategy) { double('SenderStrategy') }
  let(:credentials) { { 'api_key' => 'api-key' } }

  before do
    allow(worker).to receive(:logger).and_return(double('logger').as_null_object)
    allow(worker).to receive(:with_trace_context).and_yield
    allow(worker).to receive(:claim_processing_lease).and_return(true)
    allow(worker).to receive(:complete_processing_claim).and_return(true)
    allow(Onetime::CustomDomain).to receive(:find_by_identifier)
      .with('domain-abc').and_return(instance_double(Onetime::CustomDomain, identifier: 'domain-abc'))
    allow(Onetime::CustomDomain::MailerConfig).to receive(:find_by_domain_id)
      .with('domain-abc').and_return(mailer_config)
    allow(Onetime::Operations::ValidateSenderDomain).to receive(:new)
      .and_return(double('Operation', call: dns_result))
    allow(Onetime::Mail::SenderStrategies).to receive(:for_provider)
      .with('smtp2go').and_return(strategy)
    allow(Onetime::Mail::Mailer).to receive(:provider_credentials)
      .with('smtp2go').and_return(credentials)
    allow(Onetime::CustomDomain::MailerConfig).to receive(:record_job_result!)
      .with('domain-abc', 'sender@example.com', any_args) { |*_args, &block| [stored, block.call(stored)] }
  end

  def work
    worker.work_with_params(msg, delivery_info, amqp_metadata)
  end

  describe 'provider_verified persistence (tri-state contract)' do
    context 'when the provider check is inconclusive (verified: nil, e.g. rotated key)' do
      before do
        allow(strategy).to receive(:check_provider_verification_status)
          .with(mailer_config, credentials: credentials)
          .and_return(verified: nil, status: 'error', message: 'Verification check failed: HTTP 401')
      end

      it 'never touches provider_verified — a rotated key must not demote a verified domain' do
        expect(work).to eq(:ack)
        expect(stored).not_to have_received(:provider_verified=)
      end

      it 'completes the provider check on the stored record' do
        work
        expect(stored).to have_received(:provider_check_status=)
          .with(Onetime::Jobs::Workers::JobLifecycle::COMPLETED)
      end

      it 'records an inconclusive last_error and still completes the job' do
        work
        expect(stored).to have_received(:last_error=)
          .with('Provider check inconclusive: Verification check failed: HTTP 401')
        expect(stored).to have_received(:provider_check_status=)
          .with(Onetime::Jobs::Workers::JobLifecycle::COMPLETED)
        expect(stored).to have_received(:provider_check_completed_at=)
      end

      # An inconclusive result has no provider detail: writing it would
      # replace the provider's last reported status and records with
      # 'error' and an empty list.
      it 'keeps the stored provider status and records' do
        work
        expect(provider_dns_data_key).not_to have_received(:value=)
      end
    end

    context 'when the provider answers authoritatively false (not_found)' do
      before do
        allow(strategy).to receive(:check_provider_verification_status)
          .with(mailer_config, credentials: credentials)
          .and_return(verified: false, status: 'not_found', message: 'Domain not found')
      end

      it 'persists provider_verified = false with the provider status in last_error' do
        expect(work).to eq(:ack)
        expect(stored).to have_received(:provider_verified=).with(false)
        expect(stored).to have_received(:last_error=).with('Provider status: not_found')
      end

      it 'stores the provider status it reported' do
        work
        expect(provider_dns_data_key).to have_received(:value=)
          .with('status' => 'not_found', 'dns_records' => [], 'raw_provider_response' => nil)
      end
    end

    context 'when the provider answers verified: true' do
      before do
        allow(strategy).to receive(:check_provider_verification_status)
          .with(mailer_config, credentials: credentials)
          .and_return(verified: true, status: 'verified', message: 'Domain verified')
      end

      it 'persists provider_verified = true and clears last_error' do
        expect(work).to eq(:ack)
        expect(stored).to have_received(:provider_verified=).with(true)
        expect(stored).to have_received(:last_error=).with(nil)
      end
    end

    context 'when the check never ran (no credentials configured)' do
      let(:credentials) { {} }

      before do
        allow(strategy).to receive(:check_provider_verification_status)
      end

      it 'falls back to the DNS result (degraded mode) rather than preserving' do
        expect(work).to eq(:ack)
        expect(strategy).not_to have_received(:check_provider_verification_status)
        expect(stored).to have_received(:provider_verified=).with(true) # dns_result.all_verified
        expect(stored).to have_received(:last_error=).with(nil)
      end
    end

    context 'when required keys are missing but the hash is non-empty (smtp2go baked-in defaults)' do
      # Regression: the old `creds && !creds.empty?` guard was blind to a
      # non-empty hash missing its api_key and let a doomed API call run.
      # Mailer.smtp2go_provider_config now signals a missing api_key with an
      # empty hash, but the key-level guard must stay robust to a builder
      # that bakes non-secret defaults into an otherwise keyless hash.
      let(:credentials) do
        { 'returnpath_subdomain' => 'bounce', 'tracking_subdomain' => 'track' }
      end

      before do
        allow(strategy).to receive(:check_provider_verification_status)
      end

      it 'skips the provider check entirely (no doomed API call)' do
        expect(work).to eq(:ack)
        expect(strategy).not_to have_received(:check_provider_verification_status)
      end

      it 'logs the exact missing key names' do
        work
        expect(worker.logger).to have_received(:info)
          .with(/Skipping provider check: missing smtp2go credentials/,
            hash_including(missing_keys: %w[api_key]))
      end

      it 'behaves as check-never-ran: DNS fallback, same as the empty-hash case' do
        work
        expect(stored).to have_received(:provider_verified=).with(true) # dns_result.all_verified
      end
    end
  end

  # With no provider check to run, the outcome is the DNS validation's: a
  # record nobody answered for is not a mismatch there either.
  describe 'a DNS validation that got no answer, with no provider check to run' do
    let(:credentials) { {} }
    let(:unanswered) { { verified: false, error_type: 'timeout' } }

    it 'leaves the provider outcome unknown' do
      allow(Onetime::Operations::ValidateSenderDomain).to receive(:new).and_return(
        double('Operation', call: validation_result(dns_records: [{ verified: true }, unanswered], all_verified: false)),
      )

      expect(work).to eq(:ack)
      expect(stored).to have_received(:provider_verified=).with(nil)
    end

    it 'is a definite no when another record does not match' do
      allow(Onetime::Operations::ValidateSenderDomain).to receive(:new).and_return(
        double('Operation', call: validation_result(dns_records: [unanswered, { verified: false }], all_verified: false)),
      )

      expect(work).to eq(:ack)
      expect(stored).to have_received(:provider_verified=).with(false)
    end
  end

  # The stored record is a real (unsaved) MailerConfig here, so the status
  # is the one the model derives.
  describe 'the status the config reads after the check' do
    let(:lifecycle) { Onetime::Jobs::Workers::JobLifecycle }
    let(:status_before) { 'verified' }
    let(:stored) do
      Onetime::CustomDomain::MailerConfig.new(
        domain_id: 'domain-abc',
        from_address: 'sender@example.com',
        verification_status: status_before,
        dns_check_status: lifecycle::COMPLETED,
        dns_verified: 'true',
        provider_check_status: lifecycle::QUEUED,
      )
    end

    before do
      # The proof of the sender domain has its own spec (sender_domain_proof_spec.rb).
      allow(stored).to receive(:sender_domain_proven?).and_return(true)
      allow(stored).to receive(:provider_dns_data).and_return(provider_dns_data_key)
      allow(strategy).to receive(:check_provider_verification_status).and_return(provider_answer)
    end

    context 'when the provider could not be asked' do
      let(:provider_answer) { { verified: nil, status: 'error', message: 'HTTP 503' } }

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

    # SES TEMPORARY_FAILURE: the provider was asked, and says that it cannot
    # determine the status.
    context 'when the provider cannot determine the status' do
      let(:provider_answer) { { verified: nil, undetermined: true, status: 'temporary_failure', message: 'not completed' } }

      it 'stays verified for a verified sender', :aggregate_failures do
        work
        expect(stored.verification_status).to eq('verified')
        expect(stored).to be_last_check_inconclusive
        expect(stored.last_error).to eq('Provider check inconclusive: not completed')
      end

      it 'keeps the stored provider status and records' do
        expect(provider_dns_data_key).not_to receive(:value=)
        work
      end

      it 'says that the check was inconclusive also beside a pass another check stored' do
        stored.provider_verified = 'true'
        work
        expect(stored.verification_status).to eq('verified')
        expect(stored).to be_last_check_inconclusive
      end

      it 'is failed for a verified sender when the DNS validation found a wrong record' do
        allow(Onetime::Operations::ValidateSenderDomain).to receive(:new).and_return(
          double('Operation', call: validation_result(dns_records: [{ verified: false }], all_verified: false, verification_status: 'failed')),
        )
        work
        expect(stored.verification_status).to eq('failed')
      end

      context 'when the sender was never verified' do
        let(:status_before) { 'pending' }

        it 'is failed' do
          work
          expect(stored.verification_status).to eq('failed')
        end

        # A message of an earlier request, or a second delivery, that runs
        # after the check passed and before the DNS record check has.
        it 'is failed beside a pass another check stored, when the DNS record check passes later' do
          stored.provider_verified = 'true'
          stored.dns_verified      = nil
          stored.dns_check_status  = lifecycle::QUEUED
          work

          stored.dns_verified     = true
          stored.dns_check_status = lifecycle::COMPLETED
          stored.derive_verification_status
          expect(stored.verification_status).to eq('failed')
        end
      end
    end

    context 'when the provider check breaks and the DNS validation found a wrong record' do
      let(:provider_answer) { nil }
      let(:dns_result) { validation_result(dns_records: [{ verified: false }], all_verified: false, verification_status: 'failed') }

      it 'is failed for a verified sender' do
        allow(strategy).to receive(:check_provider_verification_status).and_raise('check broke')
        work
        expect(stored.verification_status).to eq('failed')
      end
    end

    # The DNS validation looks up the same records as the DNS record check.
    # Its definite no is used when that check has no answer of its own.
    context 'when the DNS validation found a wrong record and the provider says verified' do
      let(:provider_answer) { { verified: true, status: 'verified', message: 'ok' } }
      let(:dns_result) { validation_result(dns_records: [{ verified: false }], all_verified: false, verification_status: 'failed') }

      it 'is failed for a verified sender when the DNS record check got no answer' do
        stored.dns_verified = nil
        work
        expect(stored.verification_status).to eq('failed')
      end

      it 'is failed for a verified sender when the DNS record check did not finish' do
        stored.dns_check_status = lifecycle::FAILED
        work
        expect(stored.verification_status).to eq('failed')
      end

      it 'is no longer verified while the DNS record check still runs' do
        stored.dns_check_status = lifecycle::PROCESSING
        stored.dns_verified     = nil
        work
        expect(stored.verification_status).to eq('pending')
      end

      it 'stays verified when the DNS record check passed' do
        work
        expect(stored.verification_status).to eq('verified')
      end

      context 'when the sender was never verified' do
        let(:status_before) { 'pending' }

        it 'is verified when the DNS record check passed' do
          work
          expect(stored.verification_status).to eq('verified')
        end
      end
    end

    context 'when the provider says the sender is not verified' do
      let(:provider_answer) { { verified: false, status: 'pending', message: 'pending' } }

      it 'is failed for a verified sender' do
        work
        expect(stored.verification_status).to eq('failed')
      end
    end

    # The provider has answered; only the write of its answer failed.
    context 'when the first write of the result fails' do
      let(:provider_answer) { { verified: false, status: 'not_found', message: 'not found' } }

      let(:failed_writes) { [2] }

      before do
        writes = 0
        allow(Onetime::CustomDomain::MailerConfig).to receive(:record_job_result!) do |*_args, **_options, &block|
          writes += 1 # the first marks the check as processing
          raise Familia::OptimisticLockError, 'changed during 3 attempts' if failed_writes.include?(writes)

          [stored, block.call(stored)]
        end
      end

      it 'is failed for a verified sender when the provider said no' do
        expect(work).to eq(:ack)
        expect([stored.provider_check_status, stored.verification_status]).to eq([lifecycle::COMPLETED, 'failed'])
        expect(stored.parse_boolean_field(stored.provider_verified)).to be(false)
      end

      context 'when the provider said yes' do
        let(:provider_answer) { { verified: true, status: 'verified', message: 'ok' } }

        it 'stays verified for a verified sender, with an unknown outcome' do
          expect(work).to eq(:ack)
          expect([stored.provider_check_status, stored.verification_status]).to eq([lifecycle::COMPLETED, 'verified'])
          expect(stored.provider_verified).to be_nil
        end
      end

      # A pass found in the field is another check's here too.
      context 'when the provider cannot determine the status, beside a pass another check stored' do
        let(:provider_answer) { { verified: nil, undetermined: true, status: 'temporary_failure', message: 'not completed' } }

        before { stored.provider_verified = 'true' }

        it 'stays verified for a verified sender, with an unknown outcome' do
          expect(work).to eq(:ack)
          expect([stored.provider_check_status, stored.verification_status]).to eq([lifecycle::COMPLETED, 'verified'])
          expect(stored.provider_verified).to be_nil
        end

        context 'when the sender was never verified' do
          let(:status_before) { 'pending' }

          it 'is failed' do
            work
            expect(stored.verification_status).to eq('failed')
          end
        end
      end

      # The worker closes the check when the operation could not.
      context 'when the second write fails too' do
        let(:failed_writes) { [2, 3] }

        it 'is failed for a verified sender when the provider said no' do
          expect(work).to eq(:reject)
          expect([stored.provider_check_status, stored.verification_status]).to eq([lifecycle::FAILED, 'failed'])
        end

        context 'for a message of an earlier check request' do
          let(:msg) { { domain_id: 'domain-abc', check_request_id: 'request-1' }.to_json }

          before { stored.provider_check_request_id = 'request-2' }

          it 'is failed for a verified sender when the provider said no' do
            expect(work).to eq(:reject)
            expect(stored.verification_status).to eq('failed')
          end
        end

        context 'when the provider said yes' do
          let(:provider_answer) { { verified: true, status: 'verified', message: 'ok' } }

          it 'stays verified for a verified sender' do
            expect(work).to eq(:reject)
            expect([stored.provider_check_status, stored.verification_status]).to eq([lifecycle::FAILED, 'verified'])
          end
        end
      end

      context 'when the provider client raised and the DNS validation found a wrong record' do
        let(:dns_result) { validation_result(dns_records: [{ verified: false }], all_verified: false, verification_status: 'failed') }

        before { allow(strategy).to receive(:check_provider_verification_status).and_raise('check broke') }

        it 'is failed for a verified sender' do
          expect(work).to eq(:reject)
          expect([stored.provider_check_status, stored.verification_status]).to eq([lifecycle::FAILED, 'failed'])
        end
      end
    end

    # The DNS check has finished: no later write settles the status.
    context 'when the check crashes' do
      let(:provider_answer) { nil }

      before do
        allow(Onetime::Operations::ValidateSenderDomain).to receive(:new).and_raise(ArgumentError, 'check broke')
      end

      it 'stays verified for a verified sender' do
        expect(work).to eq(:reject)
        expect([stored.provider_check_status, stored.verification_status]).to eq([lifecycle::FAILED, 'verified'])
        expect(stored).to be_last_check_inconclusive
      end

      context 'for a message of an earlier check request' do
        let(:msg) { { domain_id: 'domain-abc', check_request_id: 'request-1' }.to_json }

        before { stored.provider_check_request_id = 'request-2' }

        it 'leaves the check of a verified sender to the newer request' do
          expect(work).to eq(:reject)
          expect([stored.provider_check_status, stored.verification_status, stored.last_error.to_s])
            .to eq([lifecycle::QUEUED, 'verified', ''])
        end
      end

      context 'when the sender was never verified' do
        let(:status_before) { 'pending' }

        it 'is failed, not left pending' do
          expect(work).to eq(:reject)
          expect([stored.provider_check_status, stored.verification_status]).to eq([lifecycle::FAILED, 'failed'])
        end
      end
    end
  end

  describe 'a record deleted, or moved to another address, while the job runs' do
    before do
      allow(Onetime::CustomDomain::MailerConfig).to receive(:record_job_result!).and_return(nil)
      allow(strategy).to receive(:check_provider_verification_status)
    end

    it 'acks without validating or writing' do
      expect(work).to eq(:ack)
      expect(Onetime::Operations::ValidateSenderDomain).not_to have_received(:new)
      expect(provider_dns_data_key).not_to have_received(:value=)
      expect(worker).to have_received(:complete_processing_claim).with('msg-provider-tristate')
    end
  end

  # A redelivered message of an earlier request runs, and its result is
  # recorded. Until then it leaves the newer request's check of a verified
  # config as it is, and treats any other as its own.
  describe 'a message of an earlier check request' do
    let(:credentials) { {} }
    let(:msg) { { domain_id: 'domain-abc', check_request_id: 'request-1' }.to_json }
    let(:lifecycle) { Onetime::Jobs::Workers::JobLifecycle }
    let(:dns_result) { validation_result(dns_records: [{ verified: false }], all_verified: false, verification_status: 'failed') }

    it 'records its result without marking the check of a verified config as processing' do
      allow(stored).to receive_messages(provider_check_request_id: 'request-2', verified?: true)

      expect(work).to eq(:ack)
      expect(stored).not_to have_received(:provider_check_status=).with(lifecycle::PROCESSING)
      expect(stored).to have_received(:provider_check_status=).with(lifecycle::COMPLETED)
      expect(stored).to have_received(:provider_verified=).with(false)
    end

    it 'marks the check as processing when the config is not verified' do
      allow(stored).to receive_messages(provider_check_request_id: 'request-2', verified?: false)

      expect(work).to eq(:ack)
      expect(stored).to have_received(:provider_check_status=).with(lifecycle::PROCESSING)
    end

    it 'marks the check of a verified config as processing when the request is the stored one' do
      allow(stored).to receive_messages(provider_check_request_id: 'request-1', verified?: true)

      expect(work).to eq(:ack)
      expect(stored).to have_received(:provider_check_status=).with(lifecycle::PROCESSING)
    end

    it 'marks the check of a verified config as processing when the config has no mark' do
      allow(stored).to receive_messages(provider_check_request_id: '', verified?: true)

      expect(work).to eq(:ack)
      expect(stored).to have_received(:provider_check_status=).with(lifecycle::PROCESSING)
    end
  end

  describe 'an unsettled delivery' do
    let(:credentials) { {} }
    let(:delivery_info) do
      double('DeliveryInfo', delivery_tag: 2, routing_key: described_class::QUEUE_NAME, redelivered?: true)
    end

    it 'passes the broker redelivery flag to the lease and completes after validation' do
      expect(work).to eq(:ack)
      expect(worker).to have_received(:claim_processing_lease).with('msg-provider-tristate', redelivered: true)
      expect(Onetime::Operations::ValidateSenderDomain).to have_received(:new)
      expect(worker).to have_received(:complete_processing_claim).with('msg-provider-tristate')
    end
  end

  describe 'a deleted mailer config' do
    it 'completes the lease before acknowledging the missing config' do
      allow(Onetime::CustomDomain::MailerConfig).to receive(:find_by_domain_id).and_return(nil)

      expect(work).to eq(:ack)
      expect(Onetime::Operations::ValidateSenderDomain).not_to have_received(:new)
      expect(worker).to have_received(:complete_processing_claim).with('msg-provider-tristate')
    end
  end

  # The refusal is raised by the lease claim, before the worker loads the
  # config: without a write of its own the check an earlier delivery marked
  # as processing would stay that way.
  describe 'a redelivery refused at the lease takeover limit' do
    let(:lifecycle) { Onetime::Jobs::Workers::JobLifecycle }
    let(:stored_check_status) { lifecycle::PROCESSING }

    before do
      allow(worker).to receive(:claim_processing_lease).and_raise(
        Onetime::Jobs::Workers::BaseWorker::LeaseTakeoverLimitReached, 'Processing lease already taken over 3 times'
      )
      allow(stored).to receive(:provider_check_status).and_return(stored_check_status)
      # The guarded write: the block runs only while the condition is true
      # for the stored record.
      allow(Onetime::CustomDomain::MailerConfig).to receive(:update_for_domain_if)
        .with('domain-abc', anything) do |_domain_id, condition, &block|
          [stored, block.call(stored)] if condition.call(stored)
        end
    end

    it 'closes the provider check as failed and rejects the message' do
      expect(work).to eq(:reject)
      expect(stored).to have_received(:provider_check_status=).with(lifecycle::FAILED)
      expect(stored).to have_received(:provider_check_completed_at=)
      expect(stored).to have_received(:last_error=).with(/did not finish/)
      expect(stored).to have_received(:derive_verification_status)
      expect(Onetime::Operations::ValidateSenderDomain).not_to have_received(:new)
    end

    # The refused message produced no outcome: the field keeps what another
    # check stored, and two "true" outcomes beside two terminal statuses
    # derive 'verified'. The outcome is cleared before the status is derived.
    it 'clears the outcome another check stored, before deriving the status' do
      order = []
      allow(stored).to receive(:provider_verified=) { |value| order << [:provider_verified, value] }
      allow(stored).to receive(:derive_verification_status) { order << :derive }

      work

      expect(order).to eq([[:provider_verified, nil], :derive])
    end

    context 'when the check is still queued' do
      let(:stored_check_status) { lifecycle::QUEUED }

      it 'closes it as failed too' do
        expect(work).to eq(:reject)
        expect(stored).to have_received(:provider_check_status=).with(lifecycle::FAILED)
      end
    end

    context 'when a later check already completed' do
      let(:stored_check_status) { lifecycle::COMPLETED }

      it 'rejects the message and leaves that result alone' do
        expect(work).to eq(:reject)
        expect(stored).not_to have_received(:provider_check_status=)
        expect(stored).not_to have_received(:last_error=)
      end
    end

    context 'when the message is of an earlier check request' do
      let(:msg) { { domain_id: 'domain-abc', check_request_id: 'request-1' }.to_json }

      it 'leaves the check of a verified config to the newer request' do
        allow(stored).to receive_messages(provider_check_request_id: 'request-2', verified?: true)

        expect(work).to eq(:reject)
        expect(stored).not_to have_received(:provider_check_status=)
        expect(stored).not_to have_received(:last_error=)
      end

      it 'closes the active check of any other config' do
        allow(stored).to receive_messages(provider_check_request_id: 'request-2', verified?: false)

        expect(work).to eq(:reject)
        expect(stored).to have_received(:provider_check_status=).with(lifecycle::FAILED)
        expect(stored).to have_received(:provider_verified=).with(nil)
        expect(stored).to have_received(:derive_verification_status)
      end
    end

    it 'still rejects the message when the write fails' do
      allow(Onetime::CustomDomain::MailerConfig).to receive(:update_for_domain_if)
        .and_raise(Familia::OptimisticLockError, 'still changing')

      expect(work).to eq(:reject)
    end
  end

  # The operation runs for real here: it rescues what stops the validation and
  # returns a Result, and the worker must still see which error it was.
  describe 'a validation the operation could not run' do
    let(:lifecycle) { Onetime::Jobs::Workers::JobLifecycle }
    let(:status_before) { 'verified' }
    let(:stored) do
      Onetime::CustomDomain::MailerConfig.new(
        domain_id: 'domain-abc',
        from_address: 'sender@example.com',
        verification_status: status_before,
        dns_check_status: lifecycle::COMPLETED,
        dns_verified: 'true',
        provider_check_status: lifecycle::QUEUED,
      )
    end
    let(:attempts) { [] }

    before do
      allow(Onetime::Operations::ValidateSenderDomain).to receive(:new).and_call_original
      allow_any_instance_of(Onetime::Operations::ValidateSenderDomain).to receive(:check_dns_rate_limit!) do
        attempts << 1
        raise failure
      end
      allow(worker).to receive(:sleep)
      allow(Onetime::Utils::RetryHelper).to receive(:sleep)
    end

    context 'when the domain is rate limited' do
      let(:failure) do
        Onetime::LimitExceeded.new('DNS verification rate limit exceeded.', retry_after: 1800, attempts: 100, max_attempts: 100)
      end

      it 'acks after one attempt, with the check completed and no outcome', :aggregate_failures do
        stored.provider_verified = 'true' # what another check stored

        expect(work).to eq(:ack)
        expect(attempts.size).to eq(1)
        expect(stored.provider_check_status).to eq(lifecycle::COMPLETED)
        expect(stored.provider_check_completed_at.to_i).to be > 0
        expect(stored.parse_boolean_field(stored.provider_verified)).to be_nil
        expect(stored.last_error).to eq('Rate limited: retry after 1800s')
        expect(worker).to have_received(:complete_processing_claim).with('msg-provider-tristate')
      end

      it 'stays verified for a verified sender' do
        work
        expect(stored.verification_status).to eq('verified')
        expect(stored).to be_last_check_inconclusive
      end

      context 'for a message of an earlier check request' do
        let(:msg) { { domain_id: 'domain-abc', check_request_id: 'request-1' }.to_json }

        it 'leaves the check of a verified sender to the newer request' do
          stored.provider_check_request_id = 'request-2'

          expect(work).to eq(:ack)
          expect([stored.provider_check_status, stored.last_error.to_s]).to eq([lifecycle::QUEUED, ''])
        end
      end

      context 'when the sender was never verified' do
        let(:status_before) { 'pending' }

        it 'is failed, also with a pass another check stored' do
          stored.provider_verified = 'true'
          work
          expect(stored.verification_status).to eq('failed')
        end
      end
    end

    context 'when another error stopped it' do
      let(:failure) { IOError.new('connection lost') }

      it 'retries, then rejects with the error the operation met', :aggregate_failures do
        logged = nil
        allow(worker).to receive(:log_error) { |_message, error| logged = error }

        expect(work).to eq(:reject)
        expect(attempts.size).to eq(3)
        expect(logged).to equal(failure)
        expect([stored.provider_check_status, stored.last_error]).to eq([lifecycle::FAILED, 'connection lost'])
      end
    end
  end

  describe '.check_essentials!' do
    before do
      allow(Onetime::Mail::Mailer).to receive(:determine_provider).and_return('smtp2go')
    end

    it 'raises naming the missing required keys, even when the hash is non-empty' do
      allow(Onetime::Mail::Mailer).to receive(:provider_credentials).with('smtp2go')
        .and_return('returnpath_subdomain' => 'bounce', 'tracking_subdomain' => 'track')

      expect { described_class.check_essentials! }
        .to raise_error(Onetime::Problem, /Missing smtp2go provider credentials \(api_key\)/)
    end

    it 'passes when the required keys are present' do
      allow(Onetime::Mail::Mailer).to receive(:provider_credentials).with('smtp2go')
        .and_return('api_key' => 'api-key', 'returnpath_subdomain' => 'bounce')

      expect { described_class.check_essentials! }.not_to raise_error
    end

    it 'skips non-provisioning transports (smtp, logger)' do
      allow(Onetime::Mail::Mailer).to receive(:provider_credentials)

      %w[smtp logger].each do |transport|
        allow(Onetime::Mail::Mailer).to receive(:determine_provider).and_return(transport)
        expect { described_class.check_essentials! }.not_to raise_error
      end
      expect(Onetime::Mail::Mailer).not_to have_received(:provider_credentials)
    end
  end
end
