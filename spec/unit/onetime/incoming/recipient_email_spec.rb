# spec/unit/onetime/incoming/recipient_email_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require 'onetime/incoming/recipient_email'

RSpec.describe Onetime::Incoming, '.valid_recipient_email?' do
  let(:settings) { ->(_config) {} }

  before do
    configured = Truemail::Configuration.new do |config|
      config.verifier_email = 'verifier@example.com'
      settings.call(config)
    end
    allow(Truemail).to receive(:configuration).and_return(configured)
  end

  it 'accepts one address with a full domain' do
    expect(described_class.valid_recipient_email?('ops+support@example.com')).to be(true)
  end

  [nil, '', 'ops@localhost', 'ops@example.com.', 'a,b@example.com', 'josé@example.com'.b].each do |address|
    it "refuses #{address.inspect}" do
      expect(described_class.valid_recipient_email?(address)).to be(false)
    end
  end

  # The logger settings of etc/defaults/config.defaults.yaml.
  context 'with the Truemail logger on stdout' do
    let(:settings) { ->(config) { config.logger = { tracking_event: :error, stdout: true } } }

    it 'does not write the refused address' do
      expect { described_class.valid_recipient_email?('private-ops@localhost') }
        .not_to output.to_stdout_from_any_process
    end
  end

  context 'with a DNS check configured for the domain' do
    let(:settings) { ->(config) { config.validation_type_for = { 'example.com' => :mx } } }

    it 'still checks the format only' do
      expect(Truemail::Validate::Mx).not_to receive(:check)
      expect(described_class.valid_recipient_email?('ops@example.com')).to be(true)
    end
  end

  context 'with allow and block lists' do
    let(:settings) do
      lambda do |config|
        config.whitelisted_emails  = ['ops@example.org']
        config.blacklisted_domains = ['example.com']
      end
    end

    it 'applies them', :aggregate_failures do
      expect(described_class.valid_recipient_email?('ops@example.org')).to be(true)
      expect(described_class.valid_recipient_email?('ops@example.com')).to be(false)
      expect(described_class.valid_recipient_email?('ops@example.net')).to be(true)
    end
  end

  context 'with allowed domains only' do
    let(:settings) do
      lambda do |config|
        config.whitelist_validation = true
        config.whitelisted_domains  = ['example.org']
      end
    end

    it 'applies that setting', :aggregate_failures do
      expect(described_class.valid_recipient_email?('ops@example.org')).to be(true)
      expect(described_class.valid_recipient_email?('ops@example.com')).to be(false)
    end
  end
end
