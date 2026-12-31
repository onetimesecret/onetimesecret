# spec/api/v3/incoming_mailbox_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require_relative '../../../apps/api/incoming/application'

RSpec.describe 'Incoming recipient mailboxes', type: :integration do
  before(:all) { Onetime.boot! :test }

  let(:invalid) { 'a,b@example.com' }
  let(:recipients) do
    [
      { 'email' => invalid, 'name' => 'Invalid YAML' },
      ['a=?utf-8?q?=40example.org=2cx?=@example.com', 'Invalid array'],
      ['ops+support@example.com', 'Support'],
    ]
  end
  let(:strategy) do
    double(
      'IncomingStrategy',
      user: nil,
      session: {},
      auth_method: 'noauth',
      metadata: { domain_strategy: domain_strategy, display_domain: nil },
    )
  end
  let(:domain_strategy) { :canonical }

  around do |example|
    original_public = OT.incoming_public_recipients
    original_lookup = OT.incoming_recipient_lookup
    example.run
  ensure
    OT.instance_variable_set(:@incoming_public_recipients, original_public)
    OT.instance_variable_set(:@incoming_recipient_lookup, original_lookup)
  end

  before do
    conf = YAML.load(YAML.dump(OT.conf))

    (conf['features'] ||= {})['incoming'] = {
      'enabled' => true,
      'recipients' => recipients,
    }
    allow(OT).to receive(:conf).and_return(OT::Config.wrap(conf))
    Onetime::Initializers::SetupIncomingRecipients.new.execute(nil)
  end

  it 'keeps only single mailboxes in both the public list and the lookup' do
    expect(OT.incoming_public_recipients.map { |r| r['display_name'] }).to eq(['Support'])
    digest = OT.incoming_public_recipients.first.fetch('digest')
    expect(OT.incoming_recipient_lookup).to eq(digest => 'ops+support@example.com')
  end

  def public_config
    logic = Incoming::Logic::GetConfig.new(strategy, {})
    logic.raise_concerns
    logic.process.fetch(:config)
  end

  [:canonical, nil].each do |strategy_name|
    context "with domain strategy #{strategy_name.inspect}" do
      let(:domain_strategy) { strategy_name }

      it 'stays enabled when a valid recipient survives filtering' do
        expect(public_config).to include(enabled: true, recipients: OT.incoming_public_recipients)
        expect(public_config[:recipients].size).to eq(1)
      end

      context 'when the only YAML recipient is invalid' do
        let(:recipients) { [{ 'email' => invalid, 'name' => 'Support' }] }

        it 'reports disabled with no recipients' do
          expect(public_config).to include(enabled: false, recipients: [])
          expect(OT.incoming_recipient_lookup).to be_empty
        end
      end

      context 'when the only array recipient is invalid' do
        let(:recipients) { [['a=?utf-8?q?=40example.org=2cx?=@example.com', 'Support']] }

        it 'reports disabled with no recipients' do
          expect(public_config).to include(enabled: false, recipients: [])
          expect(OT.incoming_recipient_lookup).to be_empty
        end
      end

      context 'when no recipients are configured' do
        let(:recipients) { [] }

        it 'reports disabled with no recipients' do
          expect(public_config).to include(enabled: false, recipients: [])
        end
      end

      it 'respects a disabled feature flag even when recipients exist' do
        OT.conf.get('features.incoming')['enabled'] = false

        expect(public_config).to include(enabled: false)
      end
    end
  end

  # Startup and secret creation must agree: each recipient on the form can be
  # sent a secret, and an address that creation refuses is not on the form.
  context 'when an address passes only the mailbox check' do
    let(:recipients) { [['ops@localhost', 'No TLD'], ['ops@example.com.', 'Dot'], ['ops@example.com', 'Support']] }

    it 'offers only the recipient that creation accepts', :aggregate_failures do
      offered = public_config[:recipients]
      expect(offered.map { |r| r['display_name'] }).to eq(['Support'])

      logic = Incoming::Logic::CreateIncomingSecret.new(
        strategy,
        { 'secret' => { 'recipient' => offered.first['digest'], 'secret' => 'fixture' } },
      )
      allow(logic).to receive(:enforce_incoming_rate_limit!)
      expect { logic.raise_concerns }.not_to raise_error
    end
  end

  # Truemail accepts the first address and the mailbox check accepts the second.
  ['a,b@example.com', 'ops@localhost'].each do |stale|
    it "rejects a stale lookup of #{stale} before creating a secret" do
      digest = 'a' * 64
      allow(OT).to receive(:lookup_incoming_recipient).with(digest).and_return(stale)

      logic    = Incoming::Logic::CreateIncomingSecret.new(
        strategy,
        { 'secret' => { 'recipient' => digest, 'secret' => 'fixture' } },
      )
      allow(logic).to receive(:enforce_incoming_rate_limit!)

      expect { logic.raise_concerns }.to raise_error(Onetime::FormError, 'Invalid recipient configuration')
    end
  end
end
