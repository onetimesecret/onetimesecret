# spec/unit/onetime/operations/validate_sender_domain_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'onetime/operations/validate_sender_domain'

RSpec.describe Onetime::Operations::ValidateSenderDomain do
  let(:mock_custom_domain) do
    double(
      'CustomDomain',
      display_domain: 'secrets.example.com',
    )
  end

  let(:mailer_config) do
    double(
      'MailerConfig',
      domain_id: 'cd:test123',
      provider: 'ses',
      effective_provider: 'ses',
      from_address: 'sender@example.com',
      custom_domain: mock_custom_domain,
      'verification_status=' => nil,
      'verified_at=' => nil,
      'dns_records=' => nil,
      'updated=' => nil,
      'errors=' => nil,
      save: true,
      verification_status: 'pending',
    )
  end

  let(:dns_records) do
    [
      { type: 'TXT', name: '_dkim.example.com', verified: true },
      { type: 'TXT', name: '_spf.example.com', verified: true },
    ]
  end

  let(:mock_strategy) do
    instance_double(
      Onetime::DomainValidation::SenderStrategies::BaseStrategy,
      verify_dns_records: dns_records,
    )
  end

  before do
    allow(Onetime::CustomDomain).to receive(:find_by_identifier).and_return(mock_custom_domain)
    # Stub the instance method from the included module
    allow_any_instance_of(described_class).to receive(:check_dns_rate_limit!).and_return({ allowed: true, remaining: 9 })
  end

  # ==========================================================================
  # bypass_cache parameter tests
  # ==========================================================================

  describe 'bypass_cache parameter' do
    it 'passes bypass_cache: true to strategy.verify_dns_records' do
      operation = described_class.new(
        mailer_config: mailer_config,
        strategy: mock_strategy,
        persist: false,
        bypass_cache: true,
      )

      operation.call

      expect(mock_strategy).to have_received(:verify_dns_records).with(mailer_config, bypass_cache: true)
    end

    it 'passes bypass_cache: false to strategy.verify_dns_records' do
      operation = described_class.new(
        mailer_config: mailer_config,
        strategy: mock_strategy,
        persist: false,
        bypass_cache: false,
      )

      operation.call

      expect(mock_strategy).to have_received(:verify_dns_records).with(mailer_config, bypass_cache: false)
    end

    it 'defaults to bypass_cache: false when not specified' do
      operation = described_class.new(
        mailer_config: mailer_config,
        strategy: mock_strategy,
        persist: false,
      )

      operation.call

      expect(mock_strategy).to have_received(:verify_dns_records).with(mailer_config, bypass_cache: false)
    end
  end

  # ==========================================================================
  # Result structure
  # ==========================================================================

  describe 'Result' do
    let(:result) do
      described_class::Result.new(
        domain: 'example.com',
        provider: 'ses',
        dns_records: dns_records,
        all_verified: true,
        verification_status: 'verified',
        verified_at: Time.now,
        persisted: false,
        error: nil,
        rate_limit: { remaining: 9, reset_in: 3600 },
      )
    end

    it 'is a Data subclass (immutable)' do
      expect(result).to be_frozen
    end

    it 'exposes all_verified attribute' do
      expect(result.all_verified).to be true
    end

    it 'aliases success? based on error being nil' do
      expect(result.success?).to be true
    end

    # The answer as MailerConfig's check outcomes store one: nil = unknown.
    describe '#dns_outcome' do
      def outcome(*records, **values)
        result.with(dns_records: records, all_verified: false, **values).dns_outcome
      end

      it 'is true when every record passed' do
        expect(result.dns_outcome).to be(true)
      end

      it 'is false when a record does not match, is missing or occurs twice' do
        expect(outcome({ verified: false })).to be(false)
        expect(outcome({ verified: false, error_type: 'not_found' })).to be(false)
        expect(outcome({ verified: false, error_type: 'ambiguous_record_set' })).to be(false)
      end

      it 'is false when there was no record to check' do
        expect(outcome).to be(false)
      end

      it 'is unknown when a record got no answer and none was wrong' do
        expect(outcome({ verified: true }, { verified: false, error_type: 'timeout' })).to be_nil
        expect(outcome({ verified: false, error_type: 'network_error' })).to be_nil
      end

      it 'is false when a record is wrong, whatever the others got' do
        expect(outcome({ verified: false, error_type: 'timeout' }, { verified: false })).to be(false)
      end

      it 'is unknown when the validation did not run' do
        expect(outcome(error: 'broke')).to be_nil
      end
    end
  end

  # What stopped a validation. error stays the message, for display and
  # to_h; a caller that has to tell a rate limit from another failure reads
  # exception.
  describe 'the exception behind an error result' do
    def failed_with(failure)
      operation = described_class.new(mailer_config: mailer_config, persist: false)
      allow(operation).to receive(:check_dns_rate_limit!).and_raise(failure)
      operation.call
    end

    it 'is the one that was rescued' do
      [Onetime::LimitExceeded.new('limited', retry_after: 60), IOError.new('connection lost')].each do |failure|
        result = failed_with(failure)

        expect(result.exception).to equal(failure)
        expect(result.error).to eq(failure.message)
        expect(result.to_h).not_to have_key(:exception)
      end
    end

    it 'is nil without one' do
      expect(described_class::Result.new(
        domain: 'example.com', provider: 'ses', dns_records: [], all_verified: false, verification_status: 'failed',
        verified_at: nil, persisted: false, error: nil, rate_limit: nil
      ).exception).to be_nil
    end
  end

  # persist: true writes the status from DNS alone, to the stored record.
  describe 'the status a persisted validation leaves' do
    let(:stored) do
      Onetime::CustomDomain::MailerConfig.new(
        domain_id: 'cd:test123', from_address: 'sender@example.com', verification_status: 'verified', verified_at: '100',
      )
    end

    before do
      allow(mailer_config).to receive(:record_check_attempt)
      allow(Onetime::CustomDomain::MailerConfig).to receive(:record_job_result!)
        .with('cd:test123', 'sender@example.com') { |*_args, &block| [stored, block.call(stored)] }
    end

    def validate(*records)
      strategy = instance_double(Onetime::DomainValidation::SenderStrategies::BaseStrategy, verify_dns_records: records)
      described_class.new(mailer_config: mailer_config, strategy: strategy, persist: true).call
    end

    it 'stays verified for a verified sender when DNS gave no answer' do
      result = validate({ verified: false, error_type: 'timeout' })

      expect([stored.verification_status, stored.verified_at]).to eq(%w[verified 100])
      expect(result.persisted).to be(false)
    end

    it 'is failed for a verified sender when a record does not match' do
      result = validate({ verified: false })

      expect(stored.verification_status).to eq('failed')
      expect(result.persisted).to be(true)
    end

    it 'is failed for a sender that was not verified when DNS gave no answer' do
      stored.verification_status = 'pending'

      validate({ verified: false, error_type: 'timeout' })
      expect(stored.verification_status).to eq('failed')
    end
  end

  # ==========================================================================
  # Rate limit tracking
  # ==========================================================================

  describe 'rate limit tracking' do
    let(:rate_limit_exception) do
      Onetime::LimitExceeded.new(
        'DNS verification rate limit exceeded',
        retry_after: 3600,
        attempts: 10,
        max_attempts: 10,
      )
    end

    before do
      allow_any_instance_of(described_class).to receive(:check_dns_rate_limit!).and_raise(rate_limit_exception)
    end

    context 'with persist: true' do
      before do
        allow(mailer_config).to receive(:record_check_attempt)
      end

      it 'records check attempt when rate limited' do
        operation = described_class.new(
          mailer_config: mailer_config,
          strategy: mock_strategy,
          persist: true,
        )

        operation.call

        expect(mailer_config).to have_received(:record_check_attempt).with(
          0,
          a_string_matching(/Rate limited.*retry after 3600s/),
        )
      end

      it 'records duration_ms as 0 for rate-limited attempts' do
        operation = described_class.new(
          mailer_config: mailer_config,
          strategy: mock_strategy,
          persist: true,
        )

        operation.call

        expect(mailer_config).to have_received(:record_check_attempt).with(0, anything)
      end
    end

    context 'with persist: false' do
      it 'does not record check attempt when rate limited' do
        allow(mailer_config).to receive(:record_check_attempt)

        operation = described_class.new(
          mailer_config: mailer_config,
          strategy: mock_strategy,
          persist: false,
        )

        operation.call

        expect(mailer_config).not_to have_received(:record_check_attempt)
      end
    end

    it 'returns rate_limited verification_status' do
      operation = described_class.new(
        mailer_config: mailer_config,
        strategy: mock_strategy,
        persist: false,
      )

      result = operation.call

      expect(result.verification_status).to eq('rate_limited')
    end

    it 'includes rate limit details in result' do
      operation = described_class.new(
        mailer_config: mailer_config,
        strategy: mock_strategy,
        persist: false,
      )

      result = operation.call

      expect(result.rate_limit).to include(
        remaining: 0,
        reset_in: 3600,
        current: 10,
        limit: 10,
      )
    end

    it 'does not call strategy.verify_dns_records when rate limited' do
      operation = described_class.new(
        mailer_config: mailer_config,
        strategy: mock_strategy,
        persist: false,
      )

      operation.call

      expect(mock_strategy).not_to have_received(:verify_dns_records)
    end
  end

  # ==========================================================================
  # Per-record structured logging
  # ==========================================================================

  describe 'per-record structured logging' do
    let(:mock_logger) { instance_double(SemanticLogger::Logger, info: nil, debug: nil, warn: nil, error: nil) }

    before do
      allow(Onetime).to receive(:get_logger).with('Operations').and_return(mock_logger)
    end

    context 'when all records pass verification' do
      let(:passing_records) do
        [
          { type: 'CNAME', host: 'lm1._domainkey.example.com', expected: 'lm1.dkim.lettermint.com', actual: ['lm1.dkim.lettermint.com'], verified: true, purpose: 'DKIM signature 1 of 2' },
          { type: 'CNAME', host: 'lm2._domainkey.example.com', expected: 'lm2.dkim.lettermint.com', actual: ['lm2.dkim.lettermint.com'], verified: true, purpose: 'DKIM signature 2 of 2' },
        ]
      end

      let(:passing_strategy) { instance_double(Onetime::DomainValidation::SenderStrategies::BaseStrategy, verify_dns_records: passing_records) }

      it 'logs each passing record at debug level' do
        operation = described_class.new(mailer_config: mailer_config, strategy: passing_strategy, persist: false)
        operation.call

        expect(mock_logger).to have_received(:debug).with('DNS record verification result', hash_including(verified: true, host: 'lm1._domainkey.example.com')).once
        expect(mock_logger).to have_received(:debug).with('DNS record verification result', hash_including(verified: true, host: 'lm2._domainkey.example.com')).once
      end

      it 'does not log any records at info level for verification results' do
        operation = described_class.new(mailer_config: mailer_config, strategy: passing_strategy, persist: false)
        operation.call

        expect(mock_logger).not_to have_received(:info).with('DNS record verification result', anything)
      end
    end

    context 'when some records fail verification' do
      let(:mixed_records) do
        [
          { type: 'CNAME', host: 'lm1._domainkey.example.com', expected: 'lm1.dkim.lettermint.com', actual: ['lm1.dkim.lettermint.com'], verified: true, purpose: 'DKIM signature 1 of 2' },
          { type: 'CNAME', host: 'lm2._domainkey.example.com', expected: 'lm2.dkim.lettermint.com', actual: [], verified: false, purpose: 'DKIM signature 2 of 2', error_type: 'not_found' },
        ]
      end

      let(:mixed_strategy) { instance_double(Onetime::DomainValidation::SenderStrategies::BaseStrategy, verify_dns_records: mixed_records) }

      it 'logs failing records at info level with expected/actual fields' do
        operation = described_class.new(mailer_config: mailer_config, strategy: mixed_strategy, persist: false)
        operation.call

        expect(mock_logger).to have_received(:info).with(
          'DNS record verification result',
          hash_including(verified: false, host: 'lm2._domainkey.example.com', actual: [], error_type: 'not_found'),
        )
      end

      it 'logs passing records at debug level even when siblings fail' do
        operation = described_class.new(mailer_config: mailer_config, strategy: mixed_strategy, persist: false)
        operation.call

        expect(mock_logger).to have_received(:debug).with('DNS record verification result', hash_including(verified: true, host: 'lm1._domainkey.example.com'))
      end
    end

    context 'summary log' do
      let(:mixed_records) do
        [
          { type: 'CNAME', host: 'a.example.com', expected: 'a', actual: ['a'], verified: true, purpose: 'DKIM 1' },
          { type: 'CNAME', host: 'b.example.com', expected: 'b', actual: [], verified: false, purpose: 'DKIM 2' },
          { type: 'CNAME', host: 'c.example.com', expected: 'c', actual: ['c'], verified: true, purpose: 'SPF' },
        ]
      end

      let(:mixed_strategy) { instance_double(Onetime::DomainValidation::SenderStrategies::BaseStrategy, verify_dns_records: mixed_records) }

      it 'includes records_verified count in the summary log' do
        operation = described_class.new(mailer_config: mailer_config, strategy: mixed_strategy, persist: false)
        operation.call

        expect(mock_logger).to have_received(:info).with(
          'Sender domain validation complete',
          hash_including(records_checked: 3, records_verified: 2),
        )
      end

      it 'reports all records verified when all pass' do
        all_pass = [{ type: 'CNAME', host: 'x.example.com', expected: 'x', actual: ['x'], verified: true, purpose: 'DKIM' }]
        strategy = instance_double(Onetime::DomainValidation::SenderStrategies::BaseStrategy, verify_dns_records: all_pass)
        operation = described_class.new(mailer_config: mailer_config, strategy: strategy, persist: false)
        operation.call

        expect(mock_logger).to have_received(:info).with(
          'Sender domain validation complete',
          hash_including(records_checked: 1, records_verified: 1),
        )
      end
    end
  end
end
