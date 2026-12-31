# spec/unit/onetime/initializers/setup_incoming_recipients_spec.rb
#
# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Onetime::Initializers::SetupIncomingRecipients do
  let(:warnings) { [] }
  let(:recipients) { [] }

  around do |example|
    original_public = OT.incoming_public_recipients
    original_lookup = OT.incoming_recipient_lookup
    example.run
  ensure
    OT.instance_variable_set(:@incoming_public_recipients, original_public)
    OT.instance_variable_set(:@incoming_recipient_lookup, original_lookup)
  end

  before do
    conf = {
      'site' => { 'secret' => 'incoming-recipients-spec' },
      'features' => { 'incoming' => { 'enabled' => true, 'recipients' => recipients } },
    }
    allow(OT).to receive(:conf).and_return(OT::Config.wrap(conf))
    allow(OT).to receive(:info)
    allow(OT).to receive(:lw) { |message| warnings << message }
    described_class.new.execute(nil)
  end

  def registered
    OT.incoming_public_recipients.map do |recipient|
      [OT.lookup_incoming_recipient(recipient['digest']), recipient['display_name']]
    end
  end

  it 'runs after logging and Truemail are configured' do
    expect(described_class.depends_on).to eq([:logging, :email_validation])
  end

  context 'with usable entries in each format' do
    let(:recipients) do
      [
        ['ops@example.com'],
        [' security@example.com ', ' Security Team '],
        { 'email' => 'admin@example.com' },
        { 'email' => 'support@example.com', 'name' => 'Support' },
      ]
    end

    it 'registers every one and logs no warning', :aggregate_failures do
      expect(registered).to eq(
        [
          ['ops@example.com', 'ops'],
          ['security@example.com', 'Security Team'],
          ['admin@example.com', 'admin'],
          ['support@example.com', 'Support'],
        ],
      )
      expect(warnings).to be_empty
    end
  end

  context 'with a display name that is blank or not text' do
    let(:recipients) { [['ops@example.com', ' '], { 'email' => 'admin@example.com', 'name' => 911 }] }

    it 'registers the recipient', :aggregate_failures do
      expect(registered).to eq([['ops@example.com', 'ops'], ['admin@example.com', '911']])
      expect(warnings).to be_empty
    end
  end

  # What the shipped config gives for INCOMING_RECIPIENT_N variables that are
  # not set, set to nothing, set to a space and set to a comma.
  context 'with unset slots around a recipient' do
    let(:recipients) { [nil, [], [' '], ','.split(','), '', ['ops@example.com']] }

    it 'skips the slots and logs no warning', :aggregate_failures do
      expect(registered).to eq([['ops@example.com', 'ops']])
      expect(warnings).to be_empty
    end
  end

  # The position counts unset slots, so it is the N of INCOMING_RECIPIENT_N.
  {
    'expected a single valid email address' => {
      'no TLD' => ['ops@localhost', 'Private Ops'],
      'no TLD, from YAML' => { 'email' => 'ops@localhost', 'name' => 'Private Ops' },
      'a trailing dot' => ['ops@example.com.', 'Private Ops'],
      'a leading zero-width space' => ["\u200Bops@example.com", 'Private Ops'],
      'two addresses' => { 'email' => 'ops@example.com, b@example.com', 'name' => 'Private Ops' },
      'no domain' => ['ops', 'Private Ops'],
      'an address in binary text' => ['josé@example.com'.b, 'Private Ops'],
    },
    'no email address' => {
      'a name only' => ['', 'Private Ops'],
      'no email key' => { 'name' => 'Private Ops', 'address' => 'ops@example.com' },
      'a blank email' => { 'email' => ' ', 'name' => 'Private Ops' },
      'a null email' => { 'email' => nil, 'name' => 'Private Ops' },
    },
    'expected a list ([email, name]) or a mapping with an email key' => {
      'a plain string' => 'ops@example.com',
      'a plain string that contains "email"' => 'email@example.com',
      'a number' => 42,
    },
  }.each do |reason, entries|
    entries.each do |description, entry|
      context "with an entry that has #{description}" do
        let(:recipients) { [nil, ['first@example.com'], nil, entry, ['last@example.com']] }

        it 'skips it, keeps the others and logs its position and the reason only', :aggregate_failures do
          expect(registered.map(&:first)).to eq(['first@example.com', 'last@example.com'])
          expect(warnings).to eq(["[IncomingSecrets] Skipping recipient 4: #{reason}"])
        end
      end
    end
  end
end
