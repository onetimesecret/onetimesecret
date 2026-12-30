# spec/cli/email_send_commands_spec.rb
#
# frozen_string_literal: true

# Tests for the two commands that send a message and print the outcome:
#   bin/ots email test --to <address>
#   bin/ots email send <template> --to <address> --data <json> --execute
#
# G12-Q1: a backend that does nothing with a message returns nil (delivery
# turned off, or a suppressed recipient). Both commands printed SENT for it.
# G24-Q1: so they did for a transport that only writes to the log.

require_relative 'cli_spec_helper'
require 'onetime/mail'
require 'onetime/jobs/publisher'

RSpec.describe 'Email send commands', type: :cli do
  let(:backend) { Onetime::Mail::Delivery::Disabled.new }

  before do
    allow(Onetime::Mail::Mailer).to receive(:delivery_backend).and_return(backend)
    allow(Onetime::ColonelAuditEvent).to receive(:record)
    allow(Onetime::EmailSuppression).to receive_messages(skip_send?: false, suppressed?: false)
  end

  shared_examples 'a command that reports the outcome' do
    it 'fails with the reason when delivery is turned off', :aggregate_failures do
      output = run_command

      expect(output[:stdout]).not_to include('SENT')
      expect(output[:stderr]).to include('FAILED', 'Email delivery is turned off')
      expect(last_exit_code).to eq(1)
    end

    context 'with a suppressed recipient' do
      let(:backend) { Onetime::Mail::Delivery::SMTP.new(host: 'localhost') }

      it 'fails with the reason', :aggregate_failures do
        allow(backend).to receive(:perform_delivery)
        allow(Onetime::EmailSuppression).to receive_messages(skip_send?: true, suppressed?: true)

        output = run_command

        expect(output[:stdout]).not_to include('SENT')
        expect(output[:stderr]).to include('FAILED', 'on the suppression list')
        expect(last_exit_code).to eq(1)
        expect(backend).not_to have_received(:perform_delivery)
      end
    end

    context 'with a transport that only writes to the log' do
      let(:backend) { Onetime::Mail::Delivery::Logger.new }

      it 'prints LOGGED and says that the message was not mailed', :aggregate_failures do
        output = run_command

        expect(output[:stdout]).not_to include('SENT')
        expect(output[:stdout]).to match(/LOGGED.*\n.*written to the log, not mailed/)
        expect(last_exit_code).to eq(0)
      end
    end

    context 'with a transport that sends' do
      let(:backend) { Onetime::Mail::Delivery::SMTP.new(host: 'localhost') }

      it 'prints SENT', :aggregate_failures do
        allow(backend).to receive(:perform_delivery).and_return(:response)
        allow(Onetime::Customer).to receive(:emails_sent).and_return(double(increment: 1))

        expect(run_command[:stdout]).to include('SENT')
        expect(last_exit_code).to eq(0)
      end
    end
  end

  describe 'email test' do
    def run_command
      run_cli_command_quietly('email', 'test', '--to', 'ops@example.com')
    end

    it 'rejects an invalid mailbox before publishing a test message' do
      allow(Onetime::Jobs::Publisher).to receive(:enqueue_email_raw).and_return('message-id')
      output = run_cli_command_quietly('email', 'test', '--to', 'a,b@example.com', '--enqueue')

      expect(Onetime::Jobs::Publisher).not_to have_received(:enqueue_email_raw)
      expect(output[:stdout]).not_to include('ENQUEUED')
      expect(output[:stderr]).to include('single mailbox')
      expect(last_exit_code).to eq(1)
    end

    ['ops@example.com', '"Doe, Jane" <jane@example.com>'].each do |recipient|
      it "still enqueues a test message to #{recipient}" do
        expect(Onetime::Jobs::Publisher).to receive(:enqueue_email_raw)
          .with(hash_including(to: recipient), fallback: :raise).and_return('message-id')
        output = run_cli_command_quietly('email', 'test', '--to', recipient, '--enqueue')

        expect(output[:stdout]).to include('ENQUEUED')
        expect(last_exit_code).to eq(0)
      end
    end

    it_behaves_like 'a command that reports the outcome'
  end

  describe 'email send --execute' do
    def run_command
      data = '{"verification_path":"https://example.com/verify/abc"}'
      run_cli_command_quietly('email', 'send', 'welcome', '--to', 'ops@example.com', '--data', data, '--execute')
    end

    it_behaves_like 'a command that reports the outcome'
  end
end
