# apps/api/domains/spec/logic/sender_config/send_test_email_spec.rb
#
# frozen_string_literal: true

# Unit tests for SenderConfig::SendTestEmail audit coverage.
#
# The send_test_email flow calls ColonelAuditEvent.record_security to persist
# test email events to the security audit trail. A test send is a customer's
# self-service action, so it must never write the operator trail
# (ColonelAuditEvent.record). These specs verify:
#   - On success: verb 'domain_sender.test_email_sent', result :success
#   - On failure: result :failure, error_code in detail
#   - The recipient is stored obscured, never the raw address
#   - The per-customer limit (SenderTestEmailRateLimiter) is charged last in
#     raise_concerns, and a locked customer sends nothing
#
# RUN (lane runner only — a raw rspec/rake invocation inherits the dev
# shell's env and can reach dev data; see AGENTS.md "Running tests"):
#   tests/lanes/run api --only apps/api/domains/spec/logic/sender_config/send_test_email_spec.rb

require_relative File.join(Onetime::HOME, 'spec', 'spec_helper')
require_relative '../../../../../../apps/api/domains/application'
require 'onetime/models/colonel_audit_event'

RSpec.describe DomainsAPI::Logic::SenderConfig::SendTestEmail do
  let(:customer) do
    instance_double(
      Onetime::Customer,
      custid: 'cust123',
      objid: 'cust123',
      extid: 'ext-cust123',
      email: 'user@example.com',
      anonymous?: false,
      account_verified?: true, mailbox_verified?: true,
    )
  end

  let(:custom_domain) do
    instance_double(
      Onetime::CustomDomain,
      identifier: 'domain123',
      extid: 'ext-domain123',
      display_domain: 'example.com',
      org_id: 'org123',
    )
  end

  let(:organization) do
    instance_double(
      Onetime::Organization,
      objid: 'org123',
      extid: 'ext-org123',
      display_name: 'Test Org',
    )
  end

  let(:mailer_config) do
    instance_double(
      Onetime::CustomDomain::MailerConfig,
      from_address: 'noreply@example.com',
      from_name: 'Test Sender',
      reply_to: 'reply@example.com',
      effective_provider: 'smtp2go',
      api_key: 'test-api-key',
      sender_domain_proven?: true,
    )
  end

  let(:session) { { 'authenticated' => true, 'csrf' => 'test-csrf-token' } }
  let(:strategy_result) do
    double('StrategyResult', session: session, user: customer, authenticated?: true, metadata: {})
  end

  let(:params) { { 'extid' => 'ext-domain123' } }
  let(:logic) { described_class.new(strategy_result, params) }

  # Stub for the delivery backend
  let(:mock_backend) { double('DeliveryBackend') }

  before do
    allow(OT).to receive(:info)
    allow(OT).to receive(:ld)
    allow(OT).to receive(:li)
    allow(OT).to receive(:le)

    # Bypass authorization and set up ivars directly
    allow(logic).to receive(:authorize_sender_config!) do
      logic.instance_variable_set(:@custom_domain, custom_domain)
      logic.instance_variable_set(:@organization, organization)
    end

    allow(Onetime::CustomDomain::MailerConfig).to receive(:find_by_domain_id)
      .with('domain123')
      .and_return(mailer_config)

    # An owner, not a colonel: the audit write goes to the security trail.
    allow(logic).to receive(:has_system_role?).with('colonel').and_return(false)

    # Stub the audit event recording
    allow(Onetime::ColonelAuditEvent).to receive(:record)
    allow(Onetime::ColonelAuditEvent).to receive(:record_security)
  end

  let(:obscured_recipient) { OT::Utils.obscure_email('user@example.com') }

  describe '#process (audit trail)' do
    context 'when test email succeeds' do
      before do
        allow(logic).to receive(:build_test_backend).and_return(mock_backend)
        allow(mock_backend).to receive(:deliver_or_raise).and_return(true)
      end

      it 'calls ColonelAuditEvent.record_security with result: :success, never the operator trail' do
        logic.raise_concerns
        logic.process

        expect(Onetime::ColonelAuditEvent).not_to have_received(:record)
        expect(Onetime::ColonelAuditEvent).to have_received(:record_security).once.with(
          actor: customer,
          verb: 'domain_sender.test_email_sent',
          target: 'domain123',
          result: :success,
          detail: hash_including(
            recipient: obscured_recipient,
            from_address: 'noreply@example.com',
            provider: 'smtp2go',
          ),
        )
      end

      it 'does not include error_code in detail on success' do
        logic.raise_concerns
        logic.process

        expect(Onetime::ColonelAuditEvent).to have_received(:record_security).once.with(
          hash_excluding(detail: hash_including(:error_code)),
        )
      end

      # A colonel passes the entitlement check on any domain, and that send
      # is operator activity.
      it 'records a colonel send on the operator trail' do
        allow(logic).to receive(:has_system_role?).with('colonel').and_return(true)

        logic.raise_concerns
        logic.process

        expect(Onetime::ColonelAuditEvent).not_to have_received(:record_security)
        expect(Onetime::ColonelAuditEvent).to have_received(:record).once.with(
          hash_including(verb: 'domain_sender.test_email_sent', result: :success),
        )
      end

      it 'never stores the raw recipient address' do
        logic.raise_concerns
        logic.process

        expect(obscured_recipient).not_to eq('user@example.com')
        expect(Onetime::ColonelAuditEvent).to have_received(:record_security).once.with(
          hash_including(detail: hash_including(recipient: obscured_recipient)),
        )
      end
    end

    context 'when test email fails with delivery error' do
      let(:delivery_error) do
        error = Onetime::Mail::DeliveryError.new('Connection refused')
        allow(error).to receive(:transient?).and_return(false)
        allow(error).to receive(:original_error).and_return(nil)
        error
      end

      before do
        allow(logic).to receive(:build_test_backend).and_return(mock_backend)
        allow(mock_backend).to receive(:deliver_or_raise).and_raise(delivery_error)
      end

      it 'calls ColonelAuditEvent.record_security with result: :failure' do
        logic.raise_concerns
        logic.process

        expect(Onetime::ColonelAuditEvent).not_to have_received(:record)
        expect(Onetime::ColonelAuditEvent).to have_received(:record_security).once.with(
          actor: customer,
          verb: 'domain_sender.test_email_sent',
          target: 'domain123',
          result: :failure,
          detail: hash_including(
            recipient: obscured_recipient,
            from_address: 'noreply@example.com',
            provider: 'smtp2go',
            error_code: 'delivery_failed',
          ),
        )
      end
    end

    context 'when test email fails with transient error' do
      let(:transient_error) do
        error = Onetime::Mail::DeliveryError.new('Temporary failure')
        allow(error).to receive(:transient?).and_return(true)
        allow(error).to receive(:original_error).and_return(nil)
        error
      end

      before do
        allow(logic).to receive(:build_test_backend).and_return(mock_backend)
        allow(mock_backend).to receive(:deliver_or_raise).and_raise(transient_error)
      end

      it 'records transient_error as error_code' do
        logic.raise_concerns
        logic.process

        expect(Onetime::ColonelAuditEvent).to have_received(:record_security).once.with(
          hash_including(
            result: :failure,
            detail: hash_including(error_code: 'transient_error'),
          ),
        )
      end
    end

    context 'when test email fails with unexpected error' do
      before do
        allow(logic).to receive(:build_test_backend).and_return(mock_backend)
        allow(mock_backend).to receive(:deliver_or_raise).and_raise(StandardError, 'Something broke')
      end

      it 'records unexpected_error as error_code' do
        logic.raise_concerns
        logic.process

        expect(Onetime::ColonelAuditEvent).to have_received(:record_security).once.with(
          hash_including(
            result: :failure,
            detail: hash_including(error_code: 'unexpected_error'),
          ),
        )
      end
    end

    # G12-Q1: the backend did nothing with the message and returned nil. The
    # response said it was sent.
    context 'when the backend sends nothing' do
      it 'reports a turned-off transport as not sent, with the reason', :aggregate_failures do
        allow(logic).to receive(:build_test_backend).and_return(Onetime::Mail::Delivery::Disabled.new)

        logic.raise_concerns
        response = logic.process

        expect(response).to include(success: false, message: 'Failed to send test email')
        expect(response[:details]).to include(error_code: 'not_dispatched', description: /turned off/)
        expect(Onetime::ColonelAuditEvent).to have_received(:record_security).once.with(
          hash_including(result: :failure, detail: hash_including(error_code: 'not_dispatched')),
        )
      end

      # G24-Q1: the backend wrote the message to the log. The customer would
      # wait for mail that no provider was given.
      it 'reports a log-only transport as not mailed', :aggregate_failures do
        allow(logic).to receive(:build_test_backend).and_return(Onetime::Mail::Delivery::Logger.new)

        logic.raise_concerns
        response = logic.process

        expect(response).to include(success: false, message: 'Test email was not mailed')
        expect(response[:details]).to include(error_code: 'log_only', description: /written to the server log/)
        expect(Onetime::ColonelAuditEvent).to have_received(:record_security).once.with(
          hash_including(result: :failure, detail: hash_including(error_code: 'log_only')),
        )
      end

      it 'reports a suppressed recipient as not sent, with the reason', :aggregate_failures do
        backend = Onetime::Mail::Delivery::Smtp2go.new(api_key: 'test-api-key')
        allow(backend).to receive(:perform_delivery)
        allow(Onetime::EmailSuppression).to receive_messages(skip_send?: true, suppressed?: true)
        allow(logic).to receive(:build_test_backend).and_return(backend)

        logic.raise_concerns
        response = logic.process

        expect(response).to include(success: false)
        expect(response[:details]).to include(error_code: 'not_dispatched', description: /suppression list/)
        expect(backend).not_to have_received(:perform_delivery)
      end
    end

    context 'when domain not provisioned on provider' do
      let(:domain_not_found_error) do
        error = Onetime::Mail::DeliveryError.new('Domain not found')
        allow(error).to receive(:transient?).and_return(false)
        original = double('OriginalError', status_code: 422, message: 'Domain not found')
        allow(Lettermint::HttpRequestError).to receive(:===).and_return(false) if defined?(Lettermint::HttpRequestError)
        allow(error).to receive(:original_error).and_return(original)
        error
      end

      before do
        # Simulate Lettermint 422 error (domain not provisioned)
        stub_const('Lettermint::HttpRequestError', Class.new(StandardError))
        allow(logic).to receive(:build_test_backend).and_return(mock_backend)
        allow(mock_backend).to receive(:deliver_or_raise).and_raise(domain_not_found_error)
        allow(domain_not_found_error.original_error).to receive(:is_a?)
          .with(Lettermint::HttpRequestError).and_return(true)
      end

      it 'records domain_not_provisioned as error_code' do
        logic.raise_concerns
        logic.process

        expect(Onetime::ColonelAuditEvent).to have_received(:record_security).once.with(
          hash_including(
            result: :failure,
            detail: hash_including(error_code: 'domain_not_provisioned'),
          ),
        )
      end
    end
  end

  # The provider sends for a domain that a different organization has set up
  # with it, so nothing after this check would refuse the address.
  it 'refuses a sender domain that the organization has not proven', :aggregate_failures do
    allow(mailer_config).to receive(:sender_domain_proven?).and_return(false)
    allow(logic).to receive(:enforce_sender_test_email_rate_limit!)

    expect { logic.raise_concerns }.to raise_error(Onetime::FormError, /TXT record that proves your sender domain/)
    expect(logic).not_to have_received(:enforce_sender_test_email_rate_limit!)
  end

  describe 'per-customer rate limit (SenderTestEmailRateLimiter)' do
    it 'charges the acting customer by public id, last, after the sender config is found' do
      order = []
      allow(logic).to receive(:authorize_sender_config!) do
        order << :authorize
        logic.instance_variable_set(:@custom_domain, custom_domain)
        logic.instance_variable_set(:@organization, organization)
      end
      allow(Onetime::CustomDomain::MailerConfig).to receive(:find_by_domain_id).with('domain123') do
        order << :find_config
        mailer_config
      end
      allow(logic).to receive(:enforce_sender_test_email_rate_limit!) { |extid| order << [:charge, extid] }

      logic.raise_concerns

      expect(order).to eq([:authorize, :find_config, [:charge, 'ext-cust123']])
    end

    it 'does not charge a request that has no sender configuration' do
      allow(Onetime::CustomDomain::MailerConfig).to receive(:find_by_domain_id).with('domain123').and_return(nil)
      allow(logic).to receive(:enforce_sender_test_email_rate_limit!)

      expect { logic.raise_concerns }.to raise_error(Onetime::FormError)
      expect(logic).not_to have_received(:enforce_sender_test_email_rate_limit!)
    end

    it 'does not charge a request whose sender has no from_address' do
      allow(mailer_config).to receive(:from_address).and_return('')
      allow(logic).to receive(:enforce_sender_test_email_rate_limit!)

      expect { logic.raise_concerns }.to raise_error(Onetime::FormError)
      expect(logic).not_to have_received(:enforce_sender_test_email_rate_limit!)
    end

    it 'does not charge an anonymous request' do
      allow(customer).to receive(:anonymous?).and_return(true)
      allow(logic).to receive(:enforce_sender_test_email_rate_limit!)

      expect { logic.raise_concerns }.to raise_error(Onetime::FormError)
      expect(logic).not_to have_received(:enforce_sender_test_email_rate_limit!)
    end

    # The real limiter, against the lane's Valkey: the test config ships it
    # disabled, so it is enabled here in-process with a cap of one, which
    # makes the second send the locked one.
    it 'enforces through the real module when enabled: the send over the cap is refused' do
      saved_conf = YAML.load(YAML.dump(OT.conf))
      new_conf   = YAML.load(YAML.dump(OT.conf))
      ((new_conf['features'] ||= {})['organizations'] ||= {})['sender_test_email_rate_limit'] =
        { 'enabled' => true, 'max_per_customer' => 1, 'window' => 60, 'lockout' => 60 }
      OT.send(:conf=, new_conf)
      redis = Onetime::Customer.dbclient
      redis.del('sender_test_email:attempts:ext-cust123', 'sender_test_email:locked:ext-cust123')
      allow(logic).to receive(:build_test_backend).and_return(mock_backend)
      allow(mock_backend).to receive(:deliver_or_raise).and_return(true)

      begin
        logic.raise_concerns
        logic.process

        second = described_class.new(strategy_result, params)
        allow(second).to receive(:authorize_sender_config!) do
          second.instance_variable_set(:@custom_domain, custom_domain)
          second.instance_variable_set(:@organization, organization)
        end
        expect { second.raise_concerns }.to raise_error(Onetime::LimitExceeded) do |error|
          expect(error.max_attempts).to eq(1)
          expect(error.retry_after).to be_positive
        end
        expect(mock_backend).to have_received(:deliver_or_raise).once
      ensure
        redis.del('sender_test_email:attempts:ext-cust123', 'sender_test_email:locked:ext-cust123')
        OT.send(:conf=, saved_conf)
      end
    end
  end
end
