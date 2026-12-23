# apps/api/colonel/spec/logic/colonel/send_test_email_spec.rb
#
# frozen_string_literal: true

require_relative File.join(Onetime::HOME, 'spec', 'spec_helper')
require 'colonel/logic'
require 'onetime/mail'
require 'onetime/jobs/publisher'

# Adapter-layer coverage. The send itself is covered in
# spec/unit/onetime/mail/delivery_suppression_spec.rb and
# spec/unit/onetime/demo_mode_spec.rb. The email tools page shows a success
# notice for any 2xx, so a message that was not sent has to be a form error.
RSpec.describe ColonelAPI::Logic::Colonel::SendTestEmail do
  let(:colonel) do
    instance_double(Onetime::Customer,
      objid: 'cust_colonel', extid: 'ur_colonel', email: 'colonel@example.com',
      role: 'colonel', account_verified?: true, mailbox_verified?: true, anonymous?: false)
  end
  let(:strategy_result) do
    double('StrategyResult', session: {}, user: colonel, auth_method: 'sessionauth', metadata: {})
  end
  let(:logic) { described_class.new(strategy_result, { 'to' => 'ops@example.com' }) }

  before do
    allow(Onetime::ColonelAuditEvent).to receive(:record)
    allow(Onetime::Mail::Mailer).to receive(:delivery_backend).and_return(backend)
  end

  context 'when delivery is turned off' do
    let(:backend) { Onetime::Mail::Delivery::Disabled.new }

    it 'refuses with the reason instead of reporting a send', :aggregate_failures do
      expect { logic.process }.to raise_error(Onetime::FormError, /Email delivery is turned off/)
      expect(Onetime::ColonelAuditEvent).to have_received(:record)
        .with(hash_including(actor: 'ur_colonel', target: 'ops@example.com', result: :failure)).once
    end
  end

  context 'when the backend accepts the message' do
    let(:backend) { instance_double(Onetime::Mail::Delivery::SMTP, deliver_or_raise: :response) }

    it 'reports the send' do
      expect(logic.process[:record]).to eq(to: 'ops@example.com', status: 'sent', sent: true)
    end
  end

  # No provider receives the message, so nobody can wait for it to arrive.
  context 'when the transport only writes to the log' do
    let(:backend) { Onetime::Mail::Delivery::Logger.new }

    it 'reports it as logged, not as sent' do
      expect(logic.process[:record]).to eq(to: 'ops@example.com', status: 'logged', sent: false)
    end
  end

  # The worker can still skip or fail the message, so it is not sent yet.
  context 'when the message goes to the worker queue' do
    let(:backend) { instance_double(Onetime::Mail::Delivery::SMTP) }
    let(:logic) { described_class.new(strategy_result, { 'to' => 'ops@example.com', 'enqueue' => true }) }

    it 'reports it as queued, not as sent' do
      allow(Onetime::Jobs::Publisher).to receive(:enqueue_email_raw).and_return(true)

      expect(logic.process[:record]).to eq(to: 'ops@example.com', status: 'enqueued', sent: false)
    end
  end
end
