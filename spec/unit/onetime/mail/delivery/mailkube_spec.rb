# spec/unit/onetime/mail/delivery/mailkube_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'climate_control'
require 'mailkube'
require 'onetime/mail'
require 'onetime/mail/delivery/mailkube'

RSpec.describe Onetime::Mail::Delivery::Mailkube do
  let(:endpoint) { 'https://api.mailkube.com/mta/v1/emails' }
  let(:api_key) { 'mk_test-key-example' }
  let(:config) { { 'api_key' => api_key } }
  let(:backend) { described_class.new(config) }
  let(:email) do
    {
      to: 'recipient@example.com',
      from: 'sender@example.com',
      subject: 'Test email',
      text_body: 'Hello',
    }
  end
  let(:accepted_body) do
    { 'id' => 'em_123', 'message_id' => '<em_123@mailkube.com>', 'status' => 'queued' }.to_json
  end

  def stub_accepted
    stub_request(:post, endpoint)
      .to_return(status: 200, body: accepted_body, headers: { 'Content-Type' => 'application/json' })
  end

  def stub_api_error(status, name, request_id: 'req_abc')
    stub_request(:post, endpoint).to_return(
      status: status,
      body: { 'name' => name, 'message' => name }.to_json,
      headers: { 'Content-Type' => 'application/json', 'X-Request-Id' => request_id },
    )
  end

  def sent_body
    body = nil
    expect(a_request(:post, endpoint).with { |req| body = JSON.parse(req.body) }).to have_been_made.once
    body
  end

  def deliver_error(mail = email)
    backend.deliver(mail)
  rescue Onetime::Mail::DeliveryError => ex
    ex
  end

  it 'preserves the original rendered body within a retry and clears it afterward' do
    requests = []
    stub_request(:post, endpoint).to_return do |request|
      requests << [request.headers['Idempotency-Key'], JSON.parse(request.body).fetch('text')]
      raise Net::ReadTimeout if requests.one?

      { status: 200, body: accepted_body }
    end

    described_class.with_idempotent_delivery do
      expect(deliver_error).to be_transient
      backend.deliver(email.merge(text_body: 'Rendered again'))
    end
    backend.deliver(email.merge(text_body: 'Another message'))

    expect(requests.first).to match([a_kind_of(String), 'Hello'])
    expect(requests[1]).to eq(requests.first)
    expect(requests.last).to eq([nil, 'Another message'])
  end

  describe 'idempotency keys' do
    let(:keys) { [] }

    before do
      stub_request(:post, endpoint).to_return do |request|
        keys << request.headers['Idempotency-Key']
        { status: 200, body: accepted_body }
      end
    end

    def deliver_scoped(message_id, mail = email)
      described_class.with_idempotent_delivery(message_id) { backend.deliver(mail) }
    end

    it 'is a prefixed SHA-256 digest that carries neither the message id nor the body' do
      deliver_scoped('msg-secret-id')

      expect(keys.first).to match(/\Aots-mail-v1-\h{64}\z/)
      expect(keys.first).not_to include('msg-secret-id')
      expect(keys.first).not_to include('Hello')
    end

    it 'repeats for the same message id and the same body' do
      deliver_scoped('msg-1')
      deliver_scoped('msg-1', email.dup)

      expect(keys.size).to eq(2)
      expect(keys.uniq.size).to eq(1)
    end

    it 'changes when the same message id renders a different body' do
      deliver_scoped('msg-1')
      deliver_scoped('msg-1', email.merge(text_body: 'Hello, rendered at 12:01'))

      expect(keys.uniq.size).to eq(2)
    end

    it 'changes for a different message id with the same body' do
      deliver_scoped('msg-1')
      deliver_scoped('msg-2')

      expect(keys.uniq.size).to eq(2)
    end

    it 'covers every field sent, not only the body' do
      deliver_scoped('msg-1')
      deliver_scoped('msg-1', email.merge(subject: 'Other subject'))
      deliver_scoped('msg-1', email.merge(to: 'other@example.com'))
      deliver_scoped('msg-1', email.merge(reply_to: 'reply@example.com'))

      expect(keys.uniq.size).to eq(4)
    end

    it 'is random per block when there is no message id' do
      deliver_scoped(nil)
      deliver_scoped('')

      expect(keys.uniq.size).to eq(2)
      expect(keys).to all(match(/\Aots-mail-v1-\h{64}\z/))
    end

    it 'treats a replayed answer as delivered' do
      stub_request(:post, endpoint).to_return(
        status: 200,
        body: accepted_body,
        headers: { 'Content-Type' => 'application/json', 'Idempotent-Replayed' => 'true' },
      )

      result = deliver_scoped('msg-1')

      expect(result.id).to eq('em_123')
      expect(result.idempotent_replayed).to be true
    end
  end

  describe '#deliver success' do
    before do
      stub_accepted
      allow(backend).to receive(:log_delivery)
    end

    it 'posts the message with the key and the app User-Agent, and returns the SDK email' do
      result = backend.deliver(email)

      expect(result).to be_a(::Mailkube::Email)
      expect(result.id).to eq('em_123')
      expect(result.message_id).to eq('em_123@mailkube.com')
      expect(backend).to have_received(:log_delivery)
      expect(
        a_request(:post, endpoint).with(
          headers: {
            'Authorization' => "Bearer #{api_key}",
            'User-Agent' => %r{\Amailkube-ruby/\S+ OnetimeWorker/\S+ \(Ruby/\S+\)\z},
          },
        ),
      ).to have_been_made.once
      expect(sent_body).to eq(
        'from' => 'sender@example.com',
        'to' => 'recipient@example.com',
        'subject' => 'Test email',
        'text' => 'Hello',
      )
    end

    it 'returns a nil message_id when the API sends none' do
      stub_request(:post, endpoint).to_return(status: 200, body: { 'id' => 'em_123' }.to_json)

      expect(backend.deliver(email).message_id).to be_nil
    end

    it 'ignores the SDK endpoint override' do
      ClimateControl.modify(MAILKUBE_BASE_URL: 'https://elsewhere.example.com/mta/v1/') do
        described_class.new(config).deliver(email)
      end

      expect(a_request(:post, endpoint)).to have_been_made.once
    end

    it 'sends html when present' do
      backend.deliver(email.merge(html_body: '<p>Hello</p>'))
      expect(sent_body['html']).to eq('<p>Hello</p>')
    end

    it 'omits html when blank' do
      backend.deliver(email.merge(html_body: ''))
      expect(sent_body).not_to have_key('html')
    end

    it 'omits text when blank' do
      backend.deliver(email.merge(text_body: '', html_body: '<p>Hello</p>'))
      expect(sent_body).not_to have_key('text')
    end

    it 'sends reply_to when present' do
      backend.deliver(email.merge(reply_to: 'reply@example.com'))
      expect(sent_body['reply_to']).to eq('reply@example.com')
    end

    it 'omits reply_to when nil' do
      backend.deliver(email.merge(reply_to: nil))
      expect(sent_body).not_to have_key('reply_to')
    end

    it 'omits reply_to when empty' do
      backend.deliver(email.merge(reply_to: ''))
      expect(sent_body).not_to have_key('reply_to')
    end

    it 'sends the first entry of an Array to' do
      backend.deliver(email.merge(to: ['first@example.com', 'second@example.com']))
      expect(sent_body['to']).to eq('first@example.com')
    end
  end

  describe '#deliver error classification' do
    before { allow(backend).to receive(:log_error) }

    it 'raises a transient DeliveryError for 429' do
      stub_api_error(429, 'rate_limit_exceeded')
      err = deliver_error

      expect(err).to be_a(Onetime::Mail::DeliveryError)
      expect(err.transient?).to be true
      expect(err.original_error).to be_a(::Mailkube::RateLimitError)
    end

    [500, 502, 503].each do |status|
      it "raises a transient DeliveryError for #{status}" do
        stub_api_error(status, 'application_error')
        err = deliver_error

        expect(err.transient?).to be true
        expect(err.original_error).to be_a(::Mailkube::ServerError)
      end
    end

    {
      400 => 'invalid_request_body',
      403 => 'invalid_api_key',
      404 => 'template_not_found',
      409 => 'invalid_idempotent_request',
      422 => 'from_domain_not_allowed',
    }.each do |status, name|
      it "raises a fatal DeliveryError for #{status} #{name}" do
        stub_api_error(status, name)
        err = deliver_error

        expect(err.transient?).to be false
        expect(err.original_error).to be_a(::Mailkube::APIError)
        expect(err.original_error.status_code).to eq(status)
        expect(err.original_error.error_name).to eq(name)
      end
    end

    it 'raises a transient DeliveryError on a timeout' do
      stub_request(:post, endpoint).to_timeout
      err = deliver_error

      expect(err.transient?).to be true
      expect(err.original_error).to be_a(::Mailkube::ConnectionError)
    end

    it 'raises a transient DeliveryError on a refused connection' do
      stub_request(:post, endpoint).to_raise(Errno::ECONNREFUSED)
      err = deliver_error

      expect(err.transient?).to be true
      expect(err.original_error).to be_a(::Mailkube::ConnectionError)
    end

    it 'raises a non-transient DeliveryError for a 200 without an id' do
      stub_request(:post, endpoint).to_return(status: 200, body: '{"status":"queued"}')
      err = deliver_error

      expect(err.transient?).to be false
      expect(err.original_error).to be_an_instance_of(::Mailkube::Error)
    end

    it 'passes a DeliveryError raised inside through unwrapped' do
      inner = Onetime::Mail::DeliveryError.new('inner', transient: true)
      allow(backend).to receive(:perform_delivery).and_raise(inner)

      expect(deliver_error).to be(inner)
    end
  end

  describe '#log_error' do
    before { allow(OT).to receive(:le) }

    it 'logs the status, error name and request id of an API error' do
      stub_api_error(403, 'invalid_api_key', request_id: 'req_42')
      deliver_error

      expect(OT).to have_received(:le)
        .with('[mail] Mailkube API error: status=403 name=invalid_api_key request_id=req_42')
      expect(OT).to have_received(:le).with(/\A\[mail\] Delivery failed via Mailkube/)
    end

    it 'logs only the base line for a transport error' do
      stub_request(:post, endpoint).to_raise(Errno::ECONNREFUSED)
      deliver_error

      expect(OT).to have_received(:le).once
      expect(OT).to have_received(:le).with(/\A\[mail\] Delivery failed via Mailkube/)
    end
  end

  describe 'configuration validation' do
    it 'raises ConfigurationError without an api_key' do
      expect { described_class.new({}) }
        .to raise_error(Onetime::Mail::ConfigurationError, /API key must be configured/) { |err|
          expect(err.provider).to eq('mailkube')
        }
    end

    it 'raises ConfigurationError with an empty api_key' do
      expect { described_class.new('api_key' => '') }
        .to raise_error(Onetime::Mail::ConfigurationError) { |err| expect(err.provider).to eq('mailkube') }
    end

    it 'reads its config only, never MAILKUBE_API_KEY' do
      ClimateControl.modify(MAILKUBE_API_KEY: 'mk_from-env') do
        expect { described_class.new({}) }.to raise_error(Onetime::Mail::ConfigurationError)
      end
    end

    it 'raises ConfigurationError for a key that cannot be sent as a header, without the key' do
      bad_key = "mk_secret\nInjected: header"

      expect { described_class.new('api_key' => bad_key) }
        .to raise_error(Onetime::Mail::ConfigurationError) { |err|
          expect(err.provider).to eq('mailkube')
          expect(err.message).not_to include('mk_secret')
        }
    end
  end

  describe 'User-Agent' do
    def sent_user_agent
      ua = nil
      expect(a_request(:post, endpoint).with { |req| ua = req.headers['User-Agent'] }).to have_been_made.once
      ua
    end

    before { stub_accepted }

    it 'replaces the default with a configured user_agent_suffix' do
      described_class.new(config.merge('user_agent_suffix' => 'acme-ots/2.0')).deliver(email)
      expect(sent_user_agent).to eq("mailkube-ruby/#{::Mailkube::VERSION} acme-ots/2.0")
    end

    it 'sends the SDK token alone when Onetime::VERSION is not loaded' do
      hide_const('Onetime::VERSION')
      described_class.new(config).deliver(email)
      expect(sent_user_agent).to eq("mailkube-ruby/#{::Mailkube::VERSION}")
    end

    it 'sends the SDK token alone when the suffix is not ASCII' do
      described_class.new(config.merge('user_agent_suffix' => 'onetime/1.0 ✓')).deliver(email)
      expect(sent_user_agent).to eq("mailkube-ruby/#{::Mailkube::VERSION}")
    end
  end

  describe '#provider_name' do
    it 'returns Mailkube' do
      expect(backend.provider_name).to eq('Mailkube')
    end
  end
end
