# frozen_string_literal: true

require 'spec_helper'
require_relative '../../../apps/api/incoming/application'

RSpec.describe 'Incoming Secrets creation controls', type: :integration do
  before(:all) { Onetime.boot! :test }

  let(:run_id) { SecureRandom.hex(6) }
  let(:owner) { Onetime::Customer.create!(email: "#{run_id}@example.com") }
  let(:organization) { Onetime::Organization.create!("Incoming #{run_id}", owner, owner.email) }
  let(:domain) { Onetime::CustomDomain.create!("incoming-#{run_id}.example.com", organization.objid) }
  let(:recipient) { 'help@example.net' }
  let(:phrase) { ' Sender passphrase! 23 ' }
  let(:strategy) do
    double('IncomingStrategy', user: nil, session: {}, auth_method: 'noauth', metadata: {
      domain_strategy: :custom, display_domain: domain.display_domain, custom_domain_id: domain.identifier,
      custom_domain_lookup: Onetime::CustomDomain::Lookup.found(domain.display_domain, domain),
    })
  end
  let!(:config) do
    Onetime::CustomDomain::IncomingConfig.create!(
      domain_id: domain.identifier, enabled: true, recipients: [{ email: recipient, name: 'Help' }],
      passphrase_required: true, max_ttl: 120, email_disabled: true,
    )
  end

  before do
    allow_any_instance_of(Incoming::Logic::CreateIncomingSecret).to receive(:enforce_incoming_rate_limit!)
    organization.replace_sharing_policy!(organization.sharing_policy.merge('recipient_email_mode' => 'disabled', 'max_ttl' => 60))
  end

  after do
    config.destroy!
    domain.destroy!
    organization.destroy!
    owner.destroy!
  end

  def public_config
    logic = Incoming::Logic::GetConfig.new(strategy, {})
    logic.raise_concerns
    logic.process.fetch(:config)
  end

  def incoming_secret(passphrase, fields = {})
    Incoming::Logic::CreateIncomingSecret.new(strategy, {
      'secret' => { 'secret' => 'confidential', 'recipient' => config.public_recipients.first.fetch('digest'),
                    'passphrase' => passphrase, 'ttl' => 604_801 }.merge(fields),
    })
  end

  it 'identifies a recipient that is no longer configured so the sender can choose again' do
    expect { incoming_secret(nil, 'recipient' => 'former').raise_concerns }.to raise_error(Onetime::FormError) do |error|
      expect(error.to_h).to include(field: :recipient, error_key: 'api.incoming.errors.invalid_recipient')
    end
  end

  it 'returns the effective lifetime and prompt, keeping delivery settings private' do
    expect(Onetime::CustomDomain::IncomingConfig.load(domain.identifier).settings).to include(email_disabled: true)
    expect(public_config).to include(passphrase_input_required: true, default_ttl: 60)
    expect(public_config.keys).not_to include(:post_url, :email_disabled)
  end

  # R4-01: demo mode removes every share at the purge interval, so the form
  # must not announce a longer lifetime than the share gets.
  it 'returns a lifetime no longer than the demo purge interval' do
    allow(Onetime).to receive(:demo_mode)
      .and_return(Onetime::DemoMode.from_env('DEMO_MODE' => 'true', 'DEMO_PURGE_INTERVAL' => '45'))

    expect(public_config).to include(default_ttl: 45)
    canonical = Onetime::Incoming::RecipientResolver.new(domain_strategy: :canonical).config_data
    expect(canonical).to include(default_ttl: 45)
  end

  it 'ignores a post_url saved by an earlier build and drops it on the next write' do
    stored = JSON.parse(config.settings_json).except('memo_label', 'memo_prompt', 'memo_required')
    stored['post_url'] = 'http://169.254.169.254/latest'
    config.settings_json = JSON.generate(stored)
    config.save

    reloaded = Onetime::CustomDomain::IncomingConfig.load(domain.identifier)
    expect(reloaded.settings.keys).to contain_exactly(
      :passphrase_required, :max_ttl, :email_disabled, :memo_required, :memo_label, :memo_prompt,
    )
    expect(reloaded.settings).to include(passphrase_required: true, max_ttl: 120, email_disabled: true)
    expect(public_config).to include(memo_required: false, memo_label: nil, memo_prompt: nil)

    reloaded.apply_settings(max_ttl: 300)
    expect(JSON.parse(reloaded.settings_json).keys).not_to include('post_url')
  end

  it 'refuses post_url as a model setting' do
    expect(Onetime::CustomDomain::IncomingConfig.invalid_setting(post_url: 'https://hooks.example.net/x')).to eq(:post_url)
  end

  describe 'custom domain memo' do
    def update_settings(**settings)
      Onetime::CustomDomain::IncomingConfig.update_for_domain!(domain.identifier) do |stored|
        stored.apply_settings(settings)
      end
    end

    it 'normalizes copy on creation and exposes it only for the configured domain' do
      other = Onetime::CustomDomain.create!("other-#{run_id}.example.com", organization.objid)
      other_config = Onetime::CustomDomain::IncomingConfig.create!(
        domain_id: other.identifier, memo_label: " \u00a0<b>Case</b> ", memo_prompt: ' A &amp; B ', memo_required: true,
      )
      resolver = Onetime::Incoming::RecipientResolver.new(domain_strategy: :custom, display_domain: other.display_domain)
      expect(resolver.config_data).to include(memo_label: 'Case', memo_prompt: 'A & B', memo_required: true)
      expect(public_config).to include(memo_required: false, memo_label: nil, memo_prompt: nil)
      canonical = Onetime::Incoming::RecipientResolver.new(domain_strategy: :canonical).config_data
      expect(canonical.slice(:memo_label, :memo_prompt, :memo_required)).to be_empty
    ensure
      other_config&.destroy!
      other&.destroy!
    end

    it 'rechecks the current requirement even without a passphrase and refuses blank references' do
      expect(public_config[:memo_required]).to be false
      update_settings(passphrase_required: false, memo_required: true)
      expect(public_config[:passphrase_input_required]).to be false
      expect(Onetime::Receipt).not_to receive(:spawn_pair)
      expect(Onetime::Jobs::Publisher).not_to receive(:enqueue_email)
      [{}, { 'memo' => nil }, { 'memo' => '' }, { 'memo' => " \t\u00a0\u3000" }, { 'memo' => '<b></b>&nbsp;' }].each do |fields|
        expect { incoming_secret(nil, fields).raise_concerns }.to raise_error(Onetime::FormError) do |error|
          expect(error.to_h).to include(field: :memo, error_key: 'api.incoming.errors.memo_required')
        end
      end
    end

    it 'reads a null memo as no memo when the reference is optional' do
      logic = incoming_secret(phrase, 'memo' => nil)
      expect { logic.raise_concerns }.not_to raise_error
      expect(logic.memo).to eq('')
    end

    it 'rejects malformed references even for an optional memo, without silently clipping them' do
      expect(Onetime::Receipt).not_to receive(:spawn_pair)
      expect(Onetime::Jobs::Publisher).not_to receive(:enqueue_email)
      [false, 3, ['case'], { 'case' => 'a' }].each do |invalid|
        expect { incoming_secret(phrase, 'memo' => invalid).raise_concerns }.to raise_error(Onetime::FormError) do |error|
          expect(error.to_h).to include(field: :memo, error_key: 'api.incoming.errors.memo_invalid')
        end
      end
      expect { incoming_secret(phrase, 'memo' => '📌' * 51).raise_concerns }.to raise_error(Onetime::FormError) do |error|
        expect(error.to_h).to include(field: :memo, error_key: 'api.incoming.errors.memo_too_long')
        expect(error.args).to eq(max: 50)
      end
    end

    it 'saves only the normalized memo on the receipt and queues its label as submitted' do
      update_settings(memo_required: true, memo_label: 'Ticket number')
      reference = '📌' * 50
      logic = incoming_secret(phrase, 'memo' => " \u00a0#{reference} ", 'memo_label' => 'Sender label')
      logic.raise_concerns
      update_settings(memo_label: 'New label')
      expect(Onetime::Jobs::Publisher).to receive(:enqueue_email).once.with(
        :incoming_secret, hash_including(memo_label: 'Ticket number', memo: reference), domain_id: domain.identifier,
      )
      response = logic.process
      expect(response[:details]).to include(memo: reference)
      expect(response.to_s).not_to match(/Ticket number|New label|Sender label/)
      expect(Onetime::Receipt.load(logic.receipt.identifier).memo).to eq(reference)
    end
  end

  it 'rejects blank or malformed required passphrases before storing a secret or queuing mail' do
    expect(Onetime::Receipt).not_to receive(:spawn_pair)
    expect(Onetime::Jobs::Publisher).not_to receive(:enqueue_email)
    [nil, '', " \t\u00a0", ['invalid']].each do |blank|
      expect { incoming_secret(blank).raise_concerns }.to raise_error(Onetime::FormError, /passphrase/i)
    end
  end

  [300, 86_400].each do |shown|
    it "refuses a stale #{shown}-second lifetime and accepts the refreshed one" do
      organization.replace_sharing_policy!(organization.sharing_policy.merge('max_ttl' => 604_800))
      set_limit = lambda do |seconds|
        Onetime::CustomDomain::IncomingConfig.update_for_domain!(domain.identifier) do |stored|
          stored.apply_settings(max_ttl: seconds)
        end
        public_config.fetch(:default_ttl)
      end

      previous = set_limit.call(shown)
      current = set_limit.call(shown == 300 ? 86_400 : 300)
      expect(previous).to eq(shown)
      expect(current).not_to eq(previous)
      expect { incoming_secret(phrase, 'expected_ttl' => previous).raise_concerns }.to raise_error(Onetime::FormError) do |error|
        expect(error.to_h).to include(field: :expected_ttl, error_key: 'api.incoming.errors.lifetime_changed')
      end

      expect(Onetime::Jobs::Publisher).to receive(:enqueue_email).once
      confirmed = incoming_secret(phrase, 'expected_ttl' => current)
      confirmed.raise_concerns
      confirmed.process
      expect(Onetime::Secret.load(confirmed.secret.identifier).lifespan).to eq(current)
    end
  end

  it 'stores the clamped lifetime and passphrase and still queues email to the configured recipient' do
    logic = incoming_secret(phrase)
    expect(Onetime::Jobs::Publisher).to receive(:enqueue_email).once.with(
      :incoming_secret, hash_including(recipient: recipient, has_passphrase: true, memo: ''), domain_id: domain.identifier,
    )
    logic.raise_concerns
    logic.process
    stored = Onetime::Secret.load(logic.secret.identifier)
    expect(stored.passphrase?(phrase)).to be true
    expect(stored.lifespan).to eq(60)
    expect(stored.dbclient.ttl(stored.dbkey)).to be_between(58, 60)
  end

  it 'uses the Incoming lifetime when it is shorter than the organization ceiling' do
    organization.replace_sharing_policy!(organization.sharing_policy.merge('max_ttl' => 604_800))
    expect(public_config).to include(default_ttl: 120)
    expect(incoming_secret(phrase).tap(&:raise_concerns).ttl).to eq(120)
  end

  it 'requires the organization passphrase even when Incoming has no local requirement' do
    Onetime::CustomDomain::IncomingConfig.update_for_domain!(domain.identifier) do |stored|
      stored.apply_settings(passphrase_required: false)
    end
    organization.replace_sharing_policy!(organization.sharing_policy.merge('passphrase_required' => true))
    expect(public_config[:passphrase_input_required]).to be true
    expect { incoming_secret(nil).raise_concerns }.to raise_error(Onetime::FormError, /passphrase/i)
  end

  it 'uses the operator passphrase when configured and ignores a sender replacement' do
    modified_conf = YAML.load(YAML.dump(OT.conf))
    modified_conf['features']['incoming']['default_passphrase'] = 'operator passphrase'
    allow(OT).to receive(:conf).and_return(OT::Config.wrap(modified_conf))
    expect(public_config[:passphrase_input_required]).to be false
    expect(incoming_secret(phrase).tap(&:raise_concerns).passphrase).to eq('operator passphrase')
  end
end
