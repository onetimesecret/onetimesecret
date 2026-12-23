# apps/api/v2/spec/logic/secrets/passphrase_attempt_reservation_spec.rb
#
# frozen_string_literal: true

require_relative '../../../application'
require_relative File.join(Onetime::HOME, 'spec', 'spec_helper')

# Parallel passphrase guesses must not outrun the lockout.
#
# Verification is slow (Argon2). When a failure was counted only after it,
# every request already past the raise_concerns check had its guess verified
# before the first failure was recorded. These examples replay that
# interleaving without threads: every request passes raise_concerns first,
# then each one runs process.
RSpec.describe 'Passphrase attempt reservation', type: :integration do
  before(:all) do
    require 'onetime'
    Onetime.boot! :test
  end

  let(:max)    { Onetime::Security::PassphraseRateLimiter::MAX_ATTEMPTS }
  let(:right)  { 'correct horse battery' }
  let!(:pair)  { Onetime::Receipt.spawn_pair(nil, 3600, 'a secret value', passphrase: right) }
  let(:receipt) { pair.first }
  let(:secret)  { pair.last }

  def mock_session
    session = double('Session')
    allow(session).to receive(:[]).and_return(nil)
    allow(session).to receive(:[]=)
    allow(session).to receive(:empty?).and_return(true)
    session
  end

  def build_logic(logic_class, identifier, guess, ip)
    customer = double('Customer', custid: 'anon', anonymous?: true, objid: nil, extid: nil)
    org      = double('Organization', objid: "org_#{SecureRandom.hex(4)}")
    allow(org).to receive(:can?).and_return(true)

    strategy_result = double('StrategyResult',
      session: mock_session,
      user: customer,
      metadata: { organization: org, ip: ip },
      auth_method: 'noauth')

    logic_class.new(strategy_result,
      { 'identifier' => identifier, 'continue' => 'true', 'passphrase' => guess })
  end

  # Runs every request past raise_concerns before any runs process. Returns
  # how many had their passphrase verified and how many were refused.
  def race(logic_class, identifier, guesses, ip: ->(_i) { '203.0.113.7' })
    verified = 0
    allow_any_instance_of(Onetime::Secret).to receive(:passphrase?).and_wrap_original do |original, guess|
      verified += 1
      original.call(guess)
    end

    logics = guesses.each_with_index.map { |guess, i| build_logic(logic_class, identifier, guess, ip.call(i)) }
    logics.each(&:raise_concerns)
    refused = logics.count do |logic|
      logic.process
      false
    rescue Onetime::LimitExceeded
      true
    rescue OT::FormError
      false
    end

    [verified, refused]
  end

  {
    V2::Logic::Secrets::RevealSecret => :secret,
    V2::Logic::Secrets::ShowSecret => :secret,
    V2::Logic::Secrets::BurnSecret => :receipt,
  }.each do |logic_class, subject_name|
    describe logic_class do
      let(:identifier) { public_send(subject_name).identifier }

      it 'verifies at most MAX_ATTEMPTS guesses from one client' do
        verified, refused = race(logic_class, identifier, Array.new(max + 7, 'wrong'))

        expect(verified).to eq(max)
        expect(refused).to eq(7)
        expect(Onetime::Secret.load(secret.identifier)&.viewable?).to be true
      end

      it 'verifies at most GLOBAL_MAX_ATTEMPTS guesses across clients' do
        cap              = Onetime::Security::PassphraseRateLimiter::GLOBAL_MAX_ATTEMPTS
        verified, refused = race(logic_class, identifier, Array.new(cap + 4, 'wrong'), ip: ->(i) { "10.0.#{i}.0" })

        expect(verified).to eq(cap)
        expect(refused).to eq(4)
      end

      it 'accepts the right passphrase on the last allowed attempt and leaves no lockout' do
        _verified, refused = race(logic_class, identifier, Array.new(max - 1, 'wrong') + [right])

        expect(refused).to eq(0)
        expect(Onetime::Secret.load(secret.identifier)).to be_nil
        expect(Onetime::Secret.dbclient.keys("passphrase:*:#{secret.identifier}*")).to be_empty
      end
    end
  end
end
