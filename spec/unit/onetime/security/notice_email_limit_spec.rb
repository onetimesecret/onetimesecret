# spec/unit/onetime/security/notice_email_limit_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'onetime/jobs/publisher'
require 'onetime/security/notice_email_limit'

# The cap on notices per address, tested where it applies: at
# Publisher.enqueue_email, with only the queue replaced.
#
# RUN:
#   tests/lanes/run unit --only spec/unit/onetime/security/notice_email_limit_spec.rb
RSpec.describe Onetime::Security::NoticeEmailLimit do
  before(:all) { Onetime.boot! :test }

  let(:address) { "notice-limit-#{SecureRandom.hex(8)}@example.com" }
  let(:published) { [] }
  let(:settings) { {} }

  before do
    allow_any_instance_of(Onetime::Jobs::Publisher).to receive(:jobs_enabled?).and_return(true)
    allow_any_instance_of(Onetime::Jobs::Publisher).to receive(:publish) do |_publisher, _queue, message|
      published << message
      'message-id'
    end

    conf            = Marshal.load(Marshal.dump(OT.conf.to_h))
    conf['emailer'] = conf['emailer'].merge('notice_limit' => settings)
    allow(OT).to receive(:conf).and_return(conf)
  end

  def enqueue(template, to: address, **data)
    key = described_class::TEMPLATES.fetch(template, [:email_address]).first
    Onetime::Jobs::Publisher.enqueue_email(template, { key => to, **data })
  end

  described_class::TEMPLATES.each do |template, (_key, _setting, max)|
    it "sends #{max} #{template} notices to one address and holds back the rest" do
      results = Array.new(max + 3) { enqueue(template) }

      expect(results).to eq(([true] * max) + ([false] * 3))
      expect(published.size).to eq(max)
    end
  end

  it 'holds back the notice on the fallback path too' do
    allow_any_instance_of(Onetime::Jobs::Publisher).to receive(:jobs_enabled?).and_return(false)
    delivered = 0
    allow_any_instance_of(Onetime::Jobs::Publisher).to receive(:execute_fallback) do
      delivered += 1
      false
    end

    12.times { enqueue(:password_changed) }

    expect(delivered).to eq(10)
  end

  it 'counts each kind of notice on its own' do
    11.times { enqueue(:password_changed) }

    expect(enqueue(:mfa_disabled)).to be(true)
  end

  it 'counts each address on its own' do
    11.times { enqueue(:password_changed) }

    expect(enqueue(:password_changed, to: "other-#{address}")).to be(true)
  end

  it 'counts an address in another case as the same address' do
    10.times { enqueue(:password_changed) }

    expect(enqueue(:password_changed, to: " #{address.upcase} ")).to be(false)
  end

  it 'never holds back mail that a person needs to continue' do
    results = %i[welcome password_request magic_link sso_link_verification organization_invitation secret_link].flat_map do |template|
      Array.new(35) { enqueue(template) }
    end

    expect(results).to all(be(true))
  end

  it 'ends the window by itself, and a refused notice does not extend it' do
    enqueue(:password_changed)
    key = described_class.key_for(:password_changed, address)
    described_class.redis.expire(key, 100)
    15.times { enqueue(:password_changed) }

    expect(described_class.redis.ttl(key)).to be_between(1, 100)

    described_class.redis.del(key)
    expect(enqueue(:password_changed)).to be(true)
  end

  it 'starts the window at one hour and keeps the address out of the key' do
    enqueue(:password_changed)
    key = described_class.key_for(:password_changed, address)

    expect(described_class.redis.ttl(key)).to be_between(3590, 3600)
    expect(key).not_to include(address)
  end

  context 'with other numbers in the config' do
    let(:settings) { { 'max_account_notices' => '2', 'max_reveal_notices' => 3, 'window' => 60 } }

    it 'uses them' do
      expect(Array.new(3) { enqueue(:password_changed) }).to eq([true, true, false])
      expect(Array.new(4) { enqueue(:secret_revealed) }).to eq([true, true, true, false])
      expect(described_class.redis.ttl(described_class.key_for(:password_changed, address))).to be_between(1, 60)
    end
  end

  context 'with numbers that are not positive integers' do
    let(:settings) { { 'max_account_notices' => 0, 'window' => 'soon' } }

    it 'uses the defaults' do
      expect(Array.new(11) { enqueue(:password_changed) }).to eq(([true] * 10) + [false])
    end
  end

  context 'when it is turned off' do
    let(:settings) { { 'enabled' => false } }

    it 'sends every notice' do
      expect(Array.new(12) { enqueue(:password_changed) }).to all(be(true))
    end
  end

  context 'when the whole section is false' do
    let(:settings) { false }

    it 'sends every notice' do
      expect(Array.new(12) { enqueue(:password_changed) }).to all(be(true))
    end
  end

  # The path a person takes: each reveal of a secret sends the owner a notice.
  it 'limits the notices of an owner whose secrets are revealed one after the other' do
    owner = Onetime::Customer.new(email: address)
    owner.notify_on_reveal = 'true'
    owner.verified         = 'true'
    owner.save

    32.times do
      _receipt, secret = Onetime::Receipt.spawn_pair(owner.objid, 3600, 'notice limit fixture')
      expect(secret.reveal!).to eq('notice limit fixture')
    end

    expect(published.count { |message| message[:template] == :secret_revealed }).to eq(30)
  ensure
    owner&.destroy!
  end
end
