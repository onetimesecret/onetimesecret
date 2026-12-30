# spec/unit/onetime/security/input_sanitizers_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'onetime/security/input_sanitizers'

RSpec.describe Onetime::Security::InputSanitizers do
  subject(:sanitizer) { Object.new.extend(described_class) }

  describe '#sanitize_plain_text' do
    it 'bounds raw text before parsing and applies max_length only to the output' do
      bounded = 'é' * 4096
      expect(Sanitize).to receive(:fragment).with(bounded).and_call_original
      expect(sanitizer.sanitize_plain_text(bounded + 'x', max_length: 3)).to eq('ééé')
    end

    it 'distinguishes a sanitization error from empty text when requested' do
      allow(Sanitize).to receive(:fragment).and_raise(ArgumentError)
      expect(sanitizer.sanitize_plain_text('text')).to eq('')
      expect(sanitizer.sanitize_plain_text('text', on_error: nil)).to be_nil
    end

    it 'handles an error in the final entity decode' do
      allow(Sanitize).to receive(:fragment).with('text').and_return('text')
      allow(Nokogiri::HTML5).to receive(:fragment).with('text').and_raise(ArgumentError)
      expect(sanitizer.sanitize_plain_text('text')).to eq('')
      expect(sanitizer.sanitize_plain_text('text', on_error: nil)).to be_nil
    end
  end

  describe '#sanitize_email' do
    it 'parses the entire input at the ceiling' do
      address = 'User@example.com'.rjust(512)
      expect(Sanitize).to receive(:fragment).with(address).and_call_original
      expect(sanitizer.sanitize_email(address)).to eq('user@example.com')
    end

    it 'rejects longer input without sending a prefix to the parser' do
      expect(Sanitize).not_to receive(:fragment)
      expect(sanitizer.sanitize_email('a' * 513)).to eq('')
      expect(sanitizer.sanitize_email('a' * 513, on_error: nil)).to be_nil
    end

    it 'signals parser failure even for an otherwise valid address' do
      allow(Sanitize).to receive(:fragment).and_raise(ArgumentError)
      expect(sanitizer.sanitize_email('user@example.com')).to eq('')
      expect(sanitizer.sanitize_email('user@example.com', on_error: nil)).to be_nil
    end
  end
end
