# spec/integration/simple/email_change_ends_reset_link_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'account/logic'
require 'auth/operations/customers/change_email'

# In simple auth mode a password reset link is a secret that the customer's
# reset_secret names. It proves the mailbox it was sent to, so it stops working
# when the account gets another address.
#
# Run: tests/lanes/run simple --only spec/integration/simple/email_change_ends_reset_link_spec.rb
RSpec.describe 'An address change ends the password reset link', type: :integration do
  before(:all) { Onetime.boot! :test }

  let(:run) { SecureRandom.hex(8) }
  let(:old_address) { "old-#{run}@example.com" }
  let(:new_address) { "new-#{run}@example.com" }
  let(:mailed) { [] }
  let!(:customer) do
    Onetime::Customer.create!(email: old_address, verified: true, verified_by: 'email')
      .tap { |record| record.update_passphrase!('original-password123') }
  end

  before do
    expect(Onetime.auth_config.simple_enabled?).to be true
    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email) do |template, data, **|
      mailed << data if template == :password_request
      true
    end
  end

  after do
    mailed.each { |data| data[:secret].destroy! if data[:secret].exists? }
    record = Onetime::Customer.load(customer.objid)
    record&.reset_secret&.delete!
    record&.destroy!
  end

  def strategy
    Otto::Security::Authentication::StrategyResult.new(
      session: {}, user: nil, auth_method: 'noauth', strategy_name: 'noauth', metadata: {},
    )
  end

  def request_reset(address = old_address)
    logic = AccountAPI::Logic::Authentication::ResetPasswordRequest.new(strategy, { 'login' => address })
    logic.raise_concerns
    logic.process
  end

  def redeem(token)
    logic = AccountAPI::Logic::Authentication::ResetPassword.new(
      strategy, { 'key' => token, 'password' => 'replacement-password123', 'password-confirm' => 'replacement-password123' },
    )
    logic.raise_concerns
    logic.process
  end

  def change_email(**)
    Auth::Operations::Customers::ChangeEmail.new(
      customer: Onetime::Customer.load(customer.objid), new_email: new_address, actor: 'cli', dry_run: false,
      require_verification: false, **
    ).call
  end

  def password?(value) = Onetime::Customer.load(customer.objid).passphrase?(value)

  it 'accepts the link while the address is the same' do
    request_reset
    redeem(mailed.first[:secret].identifier)

    expect(password?('replacement-password123')).to be true
  end

  [
    ['an operator', {}],
    ['the owner', { self_service: true }],
  ].each do |who, options|
    it "refuses the link that the old address got before #{who} changed the address", :aggregate_failures do
      request_reset
      token = mailed.first[:secret].identifier

      expect(change_email(**options).status).to eq(:success)

      expect { redeem(token) }.to raise_error(OT::MissingSecret)
      expect(password?('original-password123')).to be true
    end
  end

  it 'refuses the link also when its secret could not be destroyed', :aggregate_failures do
    request_reset
    token = mailed.first[:secret].identifier
    allow_any_instance_of(Onetime::Secret).to receive(:destroy!).and_raise(Redis::CannotConnectError)

    expect(change_email.status).to eq(:partial)

    allow_any_instance_of(Onetime::Secret).to receive(:destroy!).and_call_original
    expect { redeem(token) }.to raise_error(OT::FormError, /Invalid reset secret/)
    expect(password?('original-password123')).to be true
  end

  # A second run is :no_change, so nothing would end the link later.
  it 'ends the link also when a later step of the change fails', :aggregate_failures do
    request_reset
    token = mailed.first[:secret].identifier
    allow_any_instance_of(Auth::Operations::Customers::ChangeEmail).to receive(:clear_pending_change)
      .and_raise(Redis::TimeoutError)

    result = change_email

    expect(result.status).to eq(:partial)
    expect(result.warnings).to include(:old_links_not_ended)
    expect { redeem(token) }.to raise_error(OT::MissingSecret)
  end

  it 'ends the link on the second try when the first one fails', :aggregate_failures do
    request_reset
    token = mailed.first[:secret].identifier
    tries = 0
    allow_any_instance_of(Onetime::Customer).to receive(:revoke_reset_link!).and_wrap_original do |original, *args|
      tries += 1
      raise Redis::TimeoutError if tries == 1

      original.call(*args)
    end

    result = change_email

    expect(result.status).to eq(:partial)
    expect(result.warnings).not_to include(:old_links_not_ended)
    expect { redeem(token) }.to raise_error(OT::MissingSecret)
  end

  it 'mails a link that works to the new address afterwards', :aggregate_failures do
    request_reset
    change_email

    request_reset(new_address)

    expect(mailed.last[:email_address]).to eq(new_address)
    redeem(mailed.last[:secret].identifier)
    expect(password?('replacement-password123')).to be true
  end

  it 'keeps the link in a preview' do
    request_reset
    change_email(dry_run: true)
    redeem(mailed.first[:secret].identifier)

    expect(password?('replacement-password123')).to be true
  end

  it 'mails nothing when the address changes while the link is being made', :aggregate_failures do
    allow(Onetime::Secret).to receive(:create!).and_wrap_original do |original, **args|
      change_email
      original.call(**args)
    end

    expect(request_reset).to eq({ objid: nil, sent: true })

    expect(mailed).to be_empty
    expect(Onetime::Customer.load(customer.objid).reset_secret.value).to be_nil
  end
end
