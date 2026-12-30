# spec/api/v3/incoming_mailbox_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'
require_relative '../../../apps/api/incoming/application'

RSpec.describe 'Incoming recipient mailboxes', type: :integration do
  before(:all) { Onetime.boot! :test }

  let(:invalid) { 'a,b@example.com' }

  before do
    conf = YAML.load(YAML.dump(OT.conf))

    (conf['features'] ||= {})['incoming'] = {
      'enabled' => true,
      'recipients' => [
        { 'email' => invalid, 'name' => 'Invalid YAML' },
        ['a=?utf-8?q?=40example.org=2cx?=@example.com', 'Invalid array'],
        ['ops+support@example.com', 'Support'],
      ],
    }
    allow(OT).to receive(:conf).and_return(OT::Config.wrap(conf))
  end

  it 'keeps only single mailboxes in both the public list and the lookup' do
    original_public = OT.incoming_public_recipients
    original_lookup = OT.incoming_recipient_lookup
    Onetime::Initializers::SetupIncomingRecipients.new.execute(nil)

    expect(OT.incoming_public_recipients.map { |r| r['display_name'] }).to eq(['Support'])
    digest = OT.incoming_public_recipients.first.fetch('digest')
    expect(OT.incoming_recipient_lookup).to eq(digest => 'ops+support@example.com')
  ensure
    OT.instance_variable_set(:@incoming_public_recipients, original_public)
    OT.instance_variable_set(:@incoming_recipient_lookup, original_lookup)
  end

  it 'rejects a stale lookup before creating a secret even when Truemail accepts it' do
    expect(Truemail.validate(invalid, with: :regex).result.valid?).to be(true)
    digest = 'a' * 64
    allow(OT).to receive(:lookup_incoming_recipient).with(digest).and_return(invalid)

    strategy = double(
      'IncomingStrategy',
      user: nil,
      session: {},
      auth_method: 'noauth',
      metadata: { domain_strategy: :canonical, display_domain: nil },
    )
    logic    = Incoming::Logic::CreateIncomingSecret.new(
      strategy,
      { 'secret' => { 'recipient' => digest, 'secret' => 'fixture' } },
    )
    allow(logic).to receive(:enforce_incoming_rate_limit!)

    expect { logic.raise_concerns }.to raise_error(Onetime::FormError, 'Invalid recipient configuration')
  end
end
