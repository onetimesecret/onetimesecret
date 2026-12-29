# spec/unit/onetime/utils/email_format_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'mail'
require 'onetime/cli'
require 'v1/logic'

RSpec.describe Onetime::Utils::EmailFormat do
  describe '.single_mailbox?' do
    [
      'user@example.com', "o'brien+tag@example.com", 'josé@example.com', 'x@bücher.example',
      'a=b?c@example.com', 'user@localhost'
    ].each do |address|
      it "accepts #{address}, which the mail gem reads the same way" do
        expect(described_class.single_mailbox?(address)).to be(true)
        expect(Mail.new(to: address).to).to eq([address])
      end
    end

    [
      nil, '', 'user', 'user@', '@example.com', 'a@b@example.com', 'a,b@example.com', 'a;b@example.com',
      'g:a@example.com', 'a b@example.com', 'a@example.com ', "a@example.com\n", "a\u0000@example.com",
      "a\u00A0@example.com", '"a"@example.com', 'a(b)@example.com', 'A <a@example.com>',
      'a=?utf-8?q?=40example.org?=@example.com', "a\xFF@example.com",
      "a\u037Eb@example.com", 'josé@example.com, b@example.com'.b
    ].each do |address|
      it "refuses #{address.inspect}" do
        expect(described_class.single_mailbox?(address)).to be(false)
      end
    end
  end

  it 'reads a binary string as UTF-8' do
    expect(described_class.single_mailbox?('josé@example.com'.b)).to be(true)
  end

  it 'reads text in another encoding' do
    expect(described_class.single_mailbox?('josé@example.com'.encode('ISO-8859-1'))).to be(true)
  end

  it 'refuses text that UTF-8 cannot represent' do
    expect(described_class.single_mailbox?("a\x81@example.com".dup.force_encoding('Windows-1252'))).to be(false)
  end

  # Truemail alone accepts these, so each check that uses it needs the other.
  {
    'Onetime::Logic::Base' => -> { Onetime::Logic::Base.allocate },
    'V1::Logic::Base' => -> { V1::Logic::Base.allocate },
    'Onetime::CLI::Command' => -> { Onetime::CLI::Command.new },
  }.each do |name, build|
    describe "#{name}#valid_email?" do
      let(:checker) { build.call }

      it 'accepts an ordinary address' do
        expect(checker.send(:valid_email?, 'user@example.com')).to be(true)
      end

      ['a,b@example.com', 'a=?utf-8?q?=40example.org=2cx?=@example.com'].each do |address|
        it "refuses #{address}, which Truemail accepts" do
          expect(Truemail.validate(address, with: :regex).result.valid?).to be(true)
          expect(checker.send(:valid_email?, address)).to be(false)
        end
      end
    end
  end
end
