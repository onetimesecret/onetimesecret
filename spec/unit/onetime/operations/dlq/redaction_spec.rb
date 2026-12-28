# spec/unit/onetime/operations/dlq/redaction_spec.rb
#
# frozen_string_literal: true

# What the dead-letter views show of a payload, and that the list preview goes
# through the same rules before it is shortened.

require 'spec_helper'
require 'onetime/operations/dlq/store'
require 'onetime/operations/dlq/redaction'

RSpec.describe Onetime::Operations::Dlq::Redaction do
  let(:email_queue) { 'dlq.email.message' }
  let(:token)       { 'livetoken0123456789' }

  # The data each template gets from its caller, reduced to the fields that
  # matter here: who it is for, and the value its link is built from.
  link_fields = {
    'password_request' => %w[email_address secret],
    'welcome' => %w[email_address secret],
    'organization_invitation' => %w[invited_email invite_token],
    'email_change_confirmation' => %w[new_email confirmation_token],
    'sso_link_verification' => %w[email_address confirm_url],
    'secret_link' => %w[recipient secret_key],
    'incoming_secret' => %w[recipient secret_key],
    'magic_link' => %w[email_address magic_link_path],
  }

  def templated(template, data)
    { 'template' => template, 'data' => data, 'domain_id' => 'dom_1' }
  end

  describe '.payload' do
    link_fields.each do |template, (address_field, link_field)|
      it "replaces #{link_field} of #{template} and keeps #{address_field}" do
        message = templated(template, address_field => 'someone@example.com', link_field => token, 'locale' => 'en')

        expect(described_class.payload(email_queue, message)).to eq(
          templated(template, address_field => 'someone@example.com', link_field => '[redacted]', 'locale' => 'en'),
        )
      end
    end

    it 'hides a field that is not listed, and keeps a missing value visible as nil' do
      shown = described_class.payload(email_queue, templated('new_template', 'something_new' => token, 'other' => nil))

      expect(shown['data']).to eq('something_new' => '[redacted]', 'other' => nil)
    end

    it 'hides a listed field that holds more than a value or a list of values' do
      shown = described_class.payload(
        email_queue,
        templated('welcome', 'recipient' => ['a@example.com'], 'location' => { 'x' => token }, 'role' => [[token]]),
      )

      expect(shown['data']).to eq('recipient' => ['a@example.com'], 'location' => '[redacted]', 'role' => '[redacted]')
    end

    it 'hides data that is not a hash and fields outside the known envelope' do
      shown = described_class.payload(email_queue, 'template' => 'welcome', 'data' => token, 'extra' => token)

      expect(shown).to eq('template' => 'welcome', 'data' => '[redacted]', 'extra' => '[redacted]')
    end

    it 'keeps the envelope of a raw email and replaces every form of its body' do
      shown = described_class.payload(
        email_queue,
        'raw' => true, 'domain_id' => nil,
        'email' => { 'to' => ['a@example.com'], 'from' => 'b@example.com', 'subject' => 'Hi', 'body' => token, 'html_body' => token },
      )

      expect(shown['email']).to eq(
        'to' => ['a@example.com'], 'from' => 'b@example.com', 'subject' => 'Hi',
        'body' => "[redacted: auth mail body, #{token.length} characters]", 'html_body' => '[redacted]',
      )
    end

    it 'reads an email that came as text, and shows only the length of one it cannot read' do
      as_text = templated('welcome', 'secret' => token).to_json

      expect(described_class.payload(email_queue, as_text)['data']).to eq('secret' => '[redacted]')
      expect(described_class.payload(email_queue, "{broken #{token}")).to eq('[redacted: unreadable message, 27 characters]')
      expect(described_class.payload(email_queue, [token])).to match(/\A\[redacted: unreadable message/)
    end

    it 'shows only the length of an email that cannot be written as JSON again' do
      infinite = %({"template":"welcome","data":{"days_remaining":1e999,"secret":"#{token}"}})

      expect(described_class.payload(email_queue, infinite)).to match(/\A\[redacted: unreadable message, \d+ characters\]\z/)
    end

    it 'keeps the recipient and the ids of an email that a notification made' do
      message = templated('expiration_warning', 'to' => 'a@example.com', 'link' => token)
        .merge('correlation_id' => 'c-1', 'event_type' => 'secret.viewed', 'customer_extid' => 'ur_1')

      expect(described_class.payload(email_queue, message))
        .to eq(message.merge('data' => { 'to' => 'a@example.com', 'link' => '[redacted]' }))
    end

    it 'replaces the session id a sweep keeps, and nothing else of the sweep' do
      sweep = { 'custid' => 'ur_1', 'except_session_id' => token, 'requested_at' => '2026-12-28T00:00:00Z' }

      expect(described_class.payload('dlq.session.revoke', sweep)).to eq(sweep.merge('except_session_id' => '[redacted]'))
      expect(described_class.payload('dlq.session.revoke', sweep.merge('except_session_id' => nil)))
        .to include('except_session_id' => nil)
    end

    it 'returns the payload of another queue as it is' do
      billing = { 'event_id' => 'evt_1', 'payload' => '{"id":"evt_1"}' }

      expect(described_class.payload('dlq.billing.event', billing)).to equal(billing)
      expect(described_class.payload('dlq.billing.event', '{broken')).to eq('{broken')
    end

    it 'does not change the message it was given' do
      message = templated('welcome', 'secret' => token)

      expect { described_class.payload(email_queue, message) }.not_to(change { message.to_json })
    end
  end

  describe 'the list preview (Store.peek)' do
    let(:channel) { instance_double('Bunny::Channel', nack: nil) }
    let(:queue)   { instance_double('Bunny::Queue') }

    def previews(dlq_name, *bodies)
      deliveries = bodies.each_with_index.map do |body, i|
        [
          double("delivery_info-#{i}", delivery_tag: i),
          double("properties-#{i}", headers: {}, message_id: "msg-#{i}", timestamp: Time.now, content_type: 'application/json'),
          body,
        ]
      end
      allow(channel).to receive(:queue).and_return(queue)
      allow(queue).to receive(:pop).and_return(*deliveries)

      Onetime::Operations::Dlq::Store.peek(channel, dlq_name, bodies.size).map { |m| m[:payload_preview] }
    end

    it 'shows no token of a templated email' do
      body = templated('password_request', 'email_address' => 'a@example.com', 'secret' => token).to_json

      expect(previews(email_queue, body).first).to include('password_request', 'a@example.com', '[redacted]')
      expect(previews(email_queue, body).first).not_to include(token)
    end

    it 'shows no part of a raw email body, also when the body reaches past the preview' do
      body = { 'raw' => true, 'email' => { 'to' => 'a@example.com', 'body' => "#{token} #{'x' * 500}" } }.to_json

      expect(previews(email_queue, body).first).not_to include(token[0, 6])
    end

    it 'shows no session id of a sweep' do
      body = { 'custid' => 'ur_1', 'except_session_id' => token }.to_json

      expect(previews('dlq.session.revoke', body)).to eq(['{"custid":"ur_1","except_session_id":"[redacted]"}'])
    end

    it 'goes on to the next message after one it cannot read' do
      good  = templated('welcome', 'secret' => token).to_json
      bytes = "{\"template\":\"\xFF\",\"data\":{\"secret\":\"#{token}\"}}".b

      result = previews(email_queue, "{broken #{token}", bytes, good)

      expect(result.size).to eq(3)
      expect(result.join).not_to include(token)
      expect(result.last).to include('welcome')
    end

    it 'still cuts the preview at 201 characters' do
      body = { 'event_id' => 'evt_1', 'payload' => 'x' * 500 }.to_json

      expect(previews('dlq.billing.event', body)).to eq([body[0..200]])
    end
  end
end
