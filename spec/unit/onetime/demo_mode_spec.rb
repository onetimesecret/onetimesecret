# spec/unit/onetime/demo_mode_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'onetime/mail'
require 'onetime/mail/sender_strategies'
require 'onetime/operations/email/send_test'
require 'onetime/jobs/scheduled/demo_purge_job'

RSpec.describe Onetime::DemoMode do
  let(:settings) { { 'DEMO_MODE' => 'true' } }
  let(:mode) { described_class.from_env(settings) }
  let(:job) { Onetime::Jobs::Scheduled::DemoPurgeJob }
  let(:scheduler) { instance_spy(Rufus::Scheduler) }

  before do
    allow(Onetime).to receive(:demo_mode) { mode }
    allow(job).to receive(:every)
  end

  it 'does nothing by default, even with a period configured', :aggregate_failures do
    settings.replace('DEMO_PURGE_INTERVAL' => '60')
    expect(mode).not_to be_enabled
    expect(mode.purge_interval).to be_nil
    expect(mode.permits_mail_to?('anywhere@example.org')).to be(true)
    job.schedule(scheduler)
    expect(job).not_to have_received(:every)
    expect(job.perform).to eq(skipped: true)
  end

  it 'schedules non-overlapping sweeps every 20 minutes by default', :aggregate_failures do
    job.schedule(scheduler)
    expect(job).to have_received(:every).with(scheduler, '1200s', overlap: false)
  end

  it 'accepts a period in seconds', :aggregate_failures do
    settings['DEMO_PURGE_INTERVAL'] = '91'
    job.schedule(scheduler)
    expect(job).to have_received(:every).with(scheduler, '91s', overlap: false)
  end

  # R4-01: the one limit that storage and the forms both read.
  it 'caps a lifetime at the purge period, and only while enabled', :aggregate_failures do
    expect(mode.cap_lifetime(604_800)).to eq(1200)
    expect(mode.cap_lifetime(60)).to eq(60)
    expect(described_class.from_env({}).cap_lifetime(604_800)).to eq(604_800)
  end

  # G12-V1-1: the same limit as a form is told it. A form cannot express less
  # than SecretSharingPolicy::MIN_TTL, and a ceiling under it makes the form
  # refuse to submit. Storage still uses the shorter interval.
  it 'publishes the cap to forms, never under the shortest lifetime they accept', :aggregate_failures do
    expect(mode.cap_published_lifetime(Float::INFINITY)).to eq(1200)
    expect(mode.cap_published_lifetime(604_800)).to eq(1200)
    expect(mode.cap_published_lifetime(300)).to eq(300)
    expect(described_class.from_env({}).cap_published_lifetime(Float::INFINITY)).to eq(Float::INFINITY)

    short = described_class.from_env(settings.merge('DEMO_PURGE_INTERVAL' => '30'))
    expect(short.cap_published_lifetime(604_800)).to eq(60)
    expect(short.cap_lifetime(604_800)).to eq(30)
  end

  # G12-V1-1: demo mode turns billing off, so every organization's limit is
  # unlimited, published as -1. The signed-in form reads this limit as its
  # ceiling, and kept a lifetime saved in the browser that no share gets.
  describe 'the secret lifetime limit an organization publishes' do
    let(:org) { Onetime::Organization.new(display_name: 'Demo Workspace') }

    before { allow(Onetime::BillingConfig.instance).to receive(:enabled?).and_return(false) }

    it 'is the purge interval', :aggregate_failures do
      expect(org.safe_dump[:limits]).to include(secret_lifetime: 1200, teams: -1, custom_domains: -1)
      expect(org.limit_for(:secret_lifetime)).to eq(Float::INFINITY)
    end

    it 'is unchanged outside demo mode' do
      settings.replace('DEMO_PURGE_INTERVAL' => '1200')
      expect(org.safe_dump[:limits]).to include(secret_lifetime: -1)
    end
  end

  it 'rejects ambiguous switches, invalid periods and non-domain entries at boot', :aggregate_failures do
    expect { described_class.from_env('DEMO_MODE' => 'maybe') }.to raise_error(Onetime::ConfigError)
    ['', '0', '-1', '10m', '3.5', '999999999999'].each do |value|
      expect { described_class.from_env(settings.merge('DEMO_PURGE_INTERVAL' => value)) }
        .to raise_error(Onetime::ConfigError, /DEMO_PURGE_INTERVAL/)
    end
    ['*.example.org', 'a@example.org', 'example.org,', '.org', 'bad domain'].each do |value|
      expect { described_class.from_env(settings.merge('MAIL_ALLOWED_DOMAINS' => value)) }
        .to raise_error(Onetime::ConfigError, /MAIL_ALLOWED_DOMAINS/)
    end
  end

  it 'disables billing and defaults to the disabled mail transport', :aggregate_failures do
    allow(ENV).to receive(:fetch).and_call_original
    allow(ENV).to receive(:fetch).with('BILLING_ENABLED', nil).and_return('true')
    expect(Onetime.billing_config.enabled?).to be(false)
    expect(Onetime::Mail::Mailer.backend_provider).to eq('disabled')
    expect(mode.permits_mail_to?('user@example.org')).to be(false)
  end

  # R4-04: turning mail off is a delivery decision. It named 'disabled' as
  # the provider to set custom sender domains up with as well, and no sender
  # strategy exists for that name.
  context 'with a mail provider configured and no allow list' do
    before { stub_emailer_config({ 'mode' => 'ses' }) }

    it 'sends no mail but keeps the provider that sender domains are set up with', :aggregate_failures do
      mailer = Onetime::Mail::Mailer
      expect(mailer.determine_provider).to eq('disabled')
      expect(mailer.backend_provider).to eq('disabled')
      expect(mailer.determine_sender_provider).to eq('ses')
    end

    it 'resolves a sender strategy for a domain record that names no provider', :aggregate_failures do
      provider = Onetime::CustomDomain::MailerConfig.new(domain_id: 'demo-sender').effective_provider
      expect(provider).to eq('ses')
      expect(Onetime::Mail::SenderStrategies.for_provider(provider))
        .to be_a(Onetime::Mail::SenderStrategies::SESSenderStrategy)
    end

    it 'still prefers an explicit sender provider' do
      stub_emailer_config({ 'mode' => 'ses', 'sender_provider' => 'Lettermint ' })
      expect(Onetime::Mail::Mailer.determine_sender_provider).to eq('lettermint')
    end
  end

  # G12-Q1: with no list the transport is off and the backend returns nil. A
  # test send read that as sent and recorded a successful send.
  it 'tells a test send that delivery is turned off', :aggregate_failures do
    allow(Onetime::Mail::Mailer).to receive(:delivery_backend).and_return(Onetime::Mail::Delivery::Disabled.new)
    allow(Onetime::ColonelAuditEvent).to receive(:record)
    send_test = Onetime::Operations::Email::SendTest.new(to: 'user@example.org', actor: 'ur_operator')

    expect { send_test.call }.to raise_error(Onetime::Mail::DeliveryError, /turned off/)
    expect(Onetime::ColonelAuditEvent).to have_received(:record)
      .with(hash_including(verb: 'email.test_send', target: 'user@example.org', result: :failure)).once
  end

  context 'with an explicit list' do
    let(:settings) { super().merge('MAIL_ALLOWED_DOMAINS' => 'EXAMPLE.com, example.dev') }
    let(:backend) { Onetime::Mail::Delivery::SMTP.new(host: 'localhost') }

    def email
      { to: 'user+test@Example.com', from: 'sender@example.com', subject: 'Demo', text_body: 'Test' }
    end

    def raw(recipient)
      { to: recipient, from: 'sender@example.com', subject: 'Demo', body: 'Test' }
    end

    # R4-02: a recipient the policy refuses is a message deliberately not
    # sent, like a suppressed one. The backend names the refusal
    # (RecipientBlocked) and the mailer, which every queued and request-path
    # send goes through, returns nil for it (nothing dispatched), so the
    # queue worker acks the message instead of rejecting it to the DLQ.
    it 'allows the exact domains and checks the final SMTP envelope', :aggregate_failures do
      expect(mode.permits_mail_to?(['a@example.com', 'b@EXAMPLE.DEV'])).to be(true)
      allow(Onetime::Mail::Mailer).to receive(:delivery_backend).and_return(backend)
      allow(backend).to receive(:deliver_with_settings)
      expect(Onetime::Mail::Mailer.deliver_raw(raw(email[:to]))).not_to be_nil
      message = Mail.new(to: email[:to], bcc: 'other@example.org')
      allow(backend).to receive(:build_mail_message).and_return(message)
      expect(Onetime::Mail::Mailer.deliver_raw(raw(email[:to]))).to be_nil
      expect(backend).to have_received(:deliver_with_settings).once
    end

    it 'checks all raw recipients before choosing the first mailbox', :aggregate_failures do
      allow(Onetime::Mail::Mailer).to receive(:delivery_backend).and_return(backend)
      allow(backend).to receive(:deliver_with_settings)
      expect(Onetime::Mail::Mailer.deliver_raw(raw(['a@example.com', 'b@example.org']))).to be_nil
      expect(backend).not_to have_received(:deliver_with_settings)
    end

    it 'skips malformed, mixed, subdomain and unrelated recipients before provider dispatch', :aggregate_failures do
      [Onetime::Mail::Delivery::SendGrid.new(api_key: 'test'), backend].each do |transport|
        allow(Onetime::Mail::Mailer).to receive(:delivery_backend).and_return(transport)
        allow(transport).to receive(:perform_delivery)
        [nil, '', 'a@sub.example.com', 'a@notexample.com', 'a@example.com.invalid',
         'b@example.org, a@example.com', ['a@example.com', 'b@example.org'],
         "a@example.com\r\nBcc: b@example.org"].each do |to|
          expect(Onetime::Mail::Mailer.deliver_raw(raw(to))).to be_nil
          expect { transport.deliver(email.merge(to: to)) }.to raise_error(Onetime::Mail::RecipientBlocked)
        end
        expect(transport).not_to have_received(:perform_delivery)
      end
    end

    it 'skips a templated message the same way' do
      allow(Onetime::Mail::Mailer).to receive(:delivery_backend).and_return(backend)
      allow(backend).to receive(:deliver_with_settings)
      template = instance_double(Onetime::Mail::Templates::Base, to_email: email.merge(to: 'a@example.org'))
      allow(Onetime::Mail::Mailer).to receive(:reply_to_address).and_return(nil)
      expect(Onetime::Mail::Mailer.deliver_template(template)).to be_nil
      expect(backend).not_to have_received(:deliver_with_settings)
    end

    it 'logs a refused recipient on one line and does not count it as sent', :aggregate_failures do
      allow(Onetime::Mail::Mailer).to receive(:delivery_backend).and_return(backend)
      allow(OT).to receive(:info)
      allow(backend).to receive(:deliver_with_settings)
      allow(Onetime::Customer).to receive(:emails_sent)

      Onetime::Mail::Mailer.deliver_raw(raw("a@example.org\r\nBcc: b@example.org"))

      expect(OT).to have_received(:info)
        .with(a_string_matching(/\A\[mail\] Blocked by demo mail policy via SMTP to [^\r\n]*\z/)).once
      expect(Onetime::Customer).not_to have_received(:emails_sent)
      expect(backend).not_to have_received(:deliver_with_settings)
    end

    # The mailer is the only caller that turns a refusal into "not sent".
    # Anything that reaches a backend's own send some other way still fails.
    it 'keeps the envelope refusal an error outside the mailer', :aggregate_failures do
      allow(backend).to receive(:deliver_with_settings)
      allow(backend).to receive(:build_mail_message).and_return(Mail.new(to: email[:to], bcc: 'other@example.org'))

      expect { backend.perform_delivery(email) }
        .to raise_error(Onetime::Mail::DeliveryError, /demo mail policy/)
      expect { backend.deliver(email) }.to raise_error(Onetime::Mail::RecipientBlocked)
      expect(backend).not_to have_received(:deliver_with_settings)
    end

    # A test send calls the backend itself and reports its result to a
    # person. It says why nothing was sent, and records no successful send.
    it 'tells a test send that the recipient was refused', :aggregate_failures do
      allow(Onetime::Mail::Mailer).to receive(:delivery_backend).and_return(backend)
      allow(backend).to receive(:deliver_with_settings)
      allow(Onetime::ColonelAuditEvent).to receive(:record)
      send_test = Onetime::Operations::Email::SendTest.new(to: 'user@example.org', actor: 'ur_operator')

      expect { send_test.call }.to raise_error(Onetime::Mail::DeliveryError, /demo mail policy/)
      expect(Onetime::ColonelAuditEvent).not_to have_received(:record).with(hash_including(result: :success))
      expect(backend).not_to have_received(:deliver_with_settings)
    end
  end
end
