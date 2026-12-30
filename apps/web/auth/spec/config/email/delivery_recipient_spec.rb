# apps/web/auth/spec/config/email/delivery_recipient_spec.rb
#
# frozen_string_literal: true

# Which recipient the send_email hook hands to the mail layer. The mail gem
# splits and decodes an address when it parses the message, so the hook has to
# pass on the address as Rodauth gave it: the mail layer can then refuse one
# that is not a single mailbox.

require 'spec_helper'
require 'rodauth'
require 'mail'

module Auth; end
Auth.const_set(:Config, Class.new(Rodauth::Auth)) unless defined?(Auth::Config)
Auth::Config.const_set(:Email, Module.new) unless Auth::Config.const_defined?(:Email, false)

require_relative '../../../config/email/delivery'

RSpec.describe 'Auth::Config::Email::Delivery recipient' do
  let(:sent) { [] }
  let(:hook) do
    captured = nil
    auth     = Object.new
    auth.define_singleton_method(:auth_class_eval) { |&_| nil }
    auth.define_singleton_method(:send_email) { |&block| captured = block }
    Auth::Config::Email::Delivery.configure(auth)
    captured
  end
  let(:rodauth) do
    Object.new.tap do |context|
      context.define_singleton_method(:once_transaction_is_over) { |&block| block.call }
      context.define_singleton_method(:account) { nil }
    end
  end

  before do
    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email_raw) { |message, **_| sent << message }
  end

  def deliver(address)
    rodauth.instance_exec(Mail.new(to: address, from: 'noreply@example.com', subject: 'Verify', body: 'x'), &hook)
    sent.first[:to]
  end

  it 'passes on an ordinary address in a list of one' do
    expect(deliver('user@example.com')).to eq(['user@example.com'])
  end

  [
    'user,x@example.com',
    'user=?utf-8?q?=40other.example.org?=,b@example.com',
    'user=?utf-8?q?=40other.example.org=2cx?=@example.com',
  ].each do |address|
    it "passes on #{address} unchanged, and the mail layer refuses it" do
      expect(deliver(address)).to eq([address])

      backend = Onetime::Mail::Delivery::SMTP.new('host' => 'localhost', 'port' => 2525)
      expect(backend).not_to receive(:deliver_with_settings)
      expect { backend.deliver(to: sent.first[:to], from: 'noreply@example.com', subject: 'Verify', text_body: 'x') }
        .to raise_error(Onetime::Mail::DeliveryError, /not a single email address/)
    end
  end
end
