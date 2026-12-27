# spec/unit/onetime/operations/delete_sender_domain_installation_identity_spec.rb
#
# frozen_string_literal: true

# A mail provider has one sender identity per sender domain. A sender config
# can name the domain that the installation's own sender address
# (emailer.from) is on. DeleteSenderDomain leaves that identity in place:
# deleting it with the config would take it from the installation as well.

require 'spec_helper'
require 'onetime/operations/delete_sender_domain'

# rubocop:disable RSpec/SpecFilePathFormat
RSpec.describe Onetime::Operations::DeleteSenderDomain, 'with the identity the installation sends with' do
  # Opaque to the operation, which hands them to the strategy.
  let(:provider_settings) { { 'region' => 'us-east-1' } }
  let(:config) { mailer_config_for('ses') }
  let(:strategy) { instance_double(Onetime::Mail::SenderStrategies::SESSenderStrategy) }
  let(:log) { double('logger', info: nil, error: nil) }
  let(:deleted) { { outcome: :deleted, deleted: true, message: 'identity deleted', error: nil } }

  def mailer_config_for(provider, from_address: 'sender@example.com')
    double('MailerConfig', domain_id: 'cd:test123', effective_provider: provider, from_address: from_address)
  end

  def installation_sends_from(address)
    allow(Onetime::Mail::Mailer).to receive(:from_address).and_return(address)
  end

  before do
    allow(Onetime).to receive(:get_logger).and_return(log)
    allow(Onetime::Mail::Mailer).to receive(:provider_credentials).and_return(provider_settings)
    allow(Onetime::Mail::SenderStrategies).to receive(:for_provider).with('ses').and_return(strategy)
    allow(strategy).to receive(:delete_sender_identity).and_return(deleted)
    installation_sends_from('system@installation.test')
  end

  it 'deletes the identity when the installation sends from another domain' do
    result = described_class.new(mailer_config: config).call

    expect(result.outcome).to eq(:deleted)
    expect(strategy).to have_received(:delete_sender_identity).with(config, credentials: provider_settings).once
  end

  [
    'ops@example.com',
    'Ops@EXAMPLE.com',
    'ops@example.com.',
    'Onetime Secret <ops@example.com>',
    '<ops@example.com>',
    '"Onetime, Inc." <ops@example.com>',
    'ops@example.com (operations)',
    'ops@mail.example.com',
    'Onetime Secret <ops@eu.mail.example.com>',
  ].each do |installation_address|
    it "keeps it while the installation sends from #{installation_address}" do
      installation_sends_from(installation_address)

      result = described_class.new(mailer_config: config).call

      expect(result.success?).to be true
      expect(result.outcome).to eq(:kept)
      expect(result.message).to eq('kept: the installation sends with this identity')
      expect(result.error).to be_nil
      expect(strategy).not_to have_received(:delete_sender_identity)
    end
  end

  it 'keeps it under another spelling of an internationalised domain' do
    installation_sends_from('ops@xn--bcher-kva.example')
    unicode_config = mailer_config_for('ses', from_address: "sender@b\u00FCcher.example")

    expect(described_class.new(mailer_config: unicode_config).call.outcome).to eq(:kept)
    expect(strategy).not_to have_received(:delete_sender_identity)
  end

  ['Sender@EXAMPLE.com', 'sender@example.com.'].each do |config_address|
    it "keeps it for the sender config address #{config_address}" do
      installation_sends_from('ops@example.com')
      spelled = mailer_config_for('ses', from_address: config_address)

      expect(described_class.new(mailer_config: spelled).call.outcome).to eq(:kept)
      expect(strategy).not_to have_received(:delete_sender_identity)
    end
  end

  # The rule does not ask the provider whether the installation depends on a
  # parent's identity, and a public suffix is a parent like any other.
  it 'keeps the identity of a public suffix above the installation domain' do
    installation_sends_from('ops@example.co.uk')
    suffix = mailer_config_for('ses', from_address: 'sender@co.uk')

    expect(described_class.new(mailer_config: suffix).call.outcome).to eq(:kept)
    expect(strategy).not_to have_received(:delete_sender_identity)
  end

  Onetime::Mail::SenderStrategies::PROVISIONING_PROVIDERS.each do |provider|
    it "keeps it on #{provider}" do
      installation_sends_from('ops@mail.example.com')
      provider_strategy = double("#{provider} strategy", delete_sender_identity: deleted)
      allow(Onetime::Mail::SenderStrategies).to receive(:for_provider).with(provider).and_return(provider_strategy)

      result = described_class.new(mailer_config: mailer_config_for(provider)).call

      expect(result.outcome).to eq(:kept)
      expect(provider_strategy).not_to have_received(:delete_sender_identity)
    end
  end

  # The identity of example.com is not the installation's when the
  # installation sends from a parent of it or from a name that only looks
  # like it.
  %w[ops@com ops@notexample.com ops@example.com.other.test ops@example.org].each do |installation_address|
    it "deletes it when the installation sends from #{installation_address}" do
      installation_sends_from(installation_address)

      expect(described_class.new(mailer_config: config).call.outcome).to eq(:deleted)
      expect(strategy).to have_received(:delete_sender_identity).once
    end
  end

  ['not-an-address', '', nil].each do |installation_address|
    it "deletes it when the installation address is #{installation_address.inspect}" do
      installation_sends_from(installation_address)

      expect(described_class.new(mailer_config: config).call.outcome).to eq(:deleted)
    end
  end

  it 'logs the kept identity without a sender address' do
    installation_sends_from('Onetime Secret <ops@example.com>')
    logged = []
    allow(log).to receive(:info) { |*args, **fields| logged << [args, fields] }

    result = described_class.new(mailer_config: config).call

    expect(logged).to eq([[['Sender domain kept (installation identity)'],
      { domain_id: 'cd:test123', provider: 'ses', outcome: :kept, message: result.message }]])
    expect(logged.to_s).not_to include('@')
    expect(log).not_to have_received(:error)
  end

  it 'deletes nothing and fails when the comparison cannot be made' do
    allow(Onetime::Mail::Mailer).to receive(:from_address).and_raise(Onetime::ConfigError, 'config unreadable')

    result = described_class.new(mailer_config: config).call

    expect(result.failed?).to be true
    expect(result.outcome).to eq(:failed)
    expect(result.error).to eq('config unreadable')
    expect(strategy).not_to have_received(:delete_sender_identity)
  end

  it 'leaves a provider without identities to its own outcome' do
    installation_sends_from('ops@example.com')
    smtp_strategy = Onetime::Mail::SenderStrategies::SMTPSenderStrategy.new
    allow(Onetime::Mail::SenderStrategies).to receive(:for_provider).with('smtp').and_return(smtp_strategy)

    result = described_class.new(mailer_config: mailer_config_for('smtp')).call

    expect(result.outcome).to eq(:skipped)
    expect(result.message).to eq('SMTP providers do not have sender identities to delete.')
  end

  it 'leaves a config address without a domain part to the strategy' do
    installation_sends_from('ops@example.com')
    bare = mailer_config_for('ses', from_address: 'not-an-address')
    allow(strategy).to receive(:delete_sender_identity)
      .and_return({ outcome: :failed, deleted: false, message: 'Invalid from_address', error: 'invalid_from_address' })

    result = described_class.new(mailer_config: bare).call

    expect(result.outcome).to eq(:failed)
    expect(strategy).to have_received(:delete_sender_identity).with(bare, credentials: provider_settings)
  end
end
# rubocop:enable RSpec/SpecFilePathFormat
