# spec/api/account/request_email_change_spec.rb
#
# frozen_string_literal: true

require_relative '../../integration/integration_spec_helper'

# Regression coverage for two PR #3915 review findings on
# AccountAPI::Logic::Account::RequestEmailChange:
#
# 1. Quota-vs-durability ordering (item 3, P1): increment_request_count must
#    run only after the pending-change secret is durably saved. A Redis write
#    failure during secret creation must NOT consume the MAX_REQUESTS quota —
#    previously five flaky saves locked the user out for 24 hours with no
#    pending change ever created. Conversely, a failure AFTER the secret is
#    saved (e.g. email enqueue) must still count, since durable state exists.
#
# 2. Single password verification (item 5): field_specific_concerns and
#    valid_update? share one memoized verify_password result via
#    password_verified?, avoiding a second Rodauth valid_login_and_password?
#    DB round-trip per successful change request in full auth mode.
#
# Tests drive the logic class directly (no HTTP layer), following the pattern
# in spec/api/account/get_permissions_spec.rb. Runs in simple auth mode only
# (skips when AUTHENTICATION_MODE=full): verify_password delegates to
# cust.passphrase? in simple mode, and the memoization contract under test
# is mode-independent. The spec:api rake task and tests/lanes/api lane both
# set AUTHENTICATION_MODE=simple; the skip guard handles direct invocation
# with a full-mode shell environment.
#
RSpec.describe 'AccountAPI::Logic::Account::RequestEmailChange', type: :integration do
  before(:all) do
    Onetime.boot! :test

    skip 'requires simple auth mode' if Onetime.auth_config.full_enabled?

    require 'account/logic/account/request_email_change'
  end

  # Distinct error class so assertions can't accidentally match an unrelated
  # StandardError raised elsewhere in the flow.
  simulated_redis_failure = Class.new(StandardError)

  let(:password) { 'testpass123' }
  let(:run_id) { "emailchange_#{Familia.now.to_i}_#{SecureRandom.hex(4)}" }
  let(:new_email) { "#{run_id}-new@test.com" }

  let!(:customer) do
    cust = Onetime::Customer.new(email: "#{run_id}@test.com")
    cust.update_passphrase(password)
    cust.save
    cust
  end

  let(:strategy_result) do
    Otto::Security::Authentication::StrategyResult.new(
      session: { 'authenticated' => true, 'external_id' => customer.extid },
      user: customer,
      auth_method: 'sessionauth',
      strategy_name: 'sessionauth',
      metadata: { ip: '127.0.0.1' },
    )
  end

  let(:rate_limit_key) { "email_change_request:#{customer.objid}" }

  def build_logic(params = {})
    defaults = { 'password' => password, 'new_email' => new_email }
    AccountAPI::Logic::Account::RequestEmailChange.new(strategy_result, defaults.merge(params), 'en')
  end

  def request_count
    Familia.dbclient.get(rate_limit_key).to_i
  end

  before do
    # Keep the focus on quota/verification behavior: no real SMTP/queue work.
    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email)
  end

  describe 'rate-limit quota vs. secret durability (PR #3915 item 3)' do
    it 'consumes quota on a successful request' do
      logic = build_logic
      logic.raise_concerns
      result = logic.process

      expect(result[:sent]).to be(true)
      expect(request_count).to eq(1)
    end

    it 'does NOT consume quota when the secret save fails' do
      allow_any_instance_of(Onetime::Secret)
        .to receive(:save)
        .and_raise(simulated_redis_failure, 'simulated Redis write failure')

      logic = build_logic
      logic.raise_concerns

      expect { logic.process }.to raise_error(simulated_redis_failure)
      expect(request_count).to eq(0)
    end

    it 'still consumes quota when a post-save step (email enqueue) fails' do
      allow(Onetime::Jobs::Publisher)
        .to receive(:enqueue_email)
        .and_raise(StandardError, 'simulated enqueue failure')

      logic = build_logic
      # Silence the expected rescue logging (it dumps the simulated exception's
      # backtrace at :error level, which is pure noise in test output).
      allow(logic).to receive(:auth_logger).and_return(double('auth_logger', error: nil))
      logic.raise_concerns
      result = logic.process

      # Both enqueues are best-effort (each wrapped in begin/rescue); the
      # durable pending-change secret exists, so the request must count.
      expect(result[:sent]).to be(true)
      expect(request_count).to eq(1)
      expect(customer.pending_email_change.to_s).not_to be_empty
    end
  end

  # The link proves the mailbox that it is mailed to, and the account then
  # stores the normalized address, so the two have to be the same characters.
  describe 'an address that normalization changes' do
    ["\u00DF", "\u1E9E", "\u017F", "\uFB01"].each do |character|
      it "refuses U+#{format('%04X', character.ord)}, which case folding turns into other letters" do
        logic = build_logic('new_email' => "#{run_id}-stra#{character}e@test.com")

        expect { logic.raise_concerns }.to raise_error(Onetime::FormError) { |error|
          expect(error.field).to eq('new_email')
          expect(error.error_type).to eq('invalid')
        }
        expect(customer.pending_email_change.value).to be_nil
        expect(Onetime::Jobs::Publisher).not_to have_received(:enqueue_email)
      end
    end

    it 'mails the link to the characters that the account stores' do
      logic = build_logic('new_email' => "#{run_id}-Jose\u0301@Test.com")
      logic.raise_concerns
      logic.process

      expect(Onetime::Jobs::Publisher).to have_received(:enqueue_email).with(
        :email_change_confirmation,
        hash_including(new_email: "#{run_id}-jos\u00E9@test.com"),
        fallback: :sync,
      )
      expect(logic.new_email).to eq(OT::Utils.normalize_email(logic.new_email))
    end
  end

  it 'keeps the pending confirmation when the encryption key mismatches' do
    first = build_logic
    first.raise_concerns
    first.process
    pending_id = customer.pending_email_change.value.to_s
    expect(Onetime::Secret.find_by_identifier(pending_id)).to exist

    allow(Onetime).to receive(:secret_verifier_state).and_return(:mismatch)
    replacement = build_logic('new_email' => "#{run_id}-replacement@test.com")
    replacement.raise_concerns

    expect { replacement.process }
      .to raise_error(Onetime::TemporarilyUnavailable) { |error|
        expect(error.reason).to eq(:secret_key_mismatch)
      }
    expect(replacement.greenlighted).to be(false)
    expect(customer.pending_email_change.value.to_s).to eq(pending_id)
    expect(Onetime::Secret.find_by_identifier(pending_id)).to exist
    expect(request_count).to eq(1)
  end

  describe 'password verification memoization (PR #3915 item 5)' do
    it 'checks the stored password even when the session loaded the customer before the reset' do
      logic = build_logic
      Onetime::Customer.load(customer.objid).update_passphrase!('replacement-password')

      expect { logic.raise_concerns }.to raise_error(Onetime::FormError, 'Current password is incorrect')
    end

    it 'discards the new secret if cancellation invalidates the generation during creation' do
      logic = build_logic
      logic.raise_concerns
      secret_id = nil
      allow_any_instance_of(Onetime::Secret).to receive(:save).and_wrap_original do |save, *args|
        save.call(*args).tap do
          secret_id = save.receiver.identifier
          customer.cancel_pending_email_change!
        end
      end

      expect { logic.process }.to raise_error(Onetime::FormError)
      expect(secret_id).not_to be_nil
      expect(Onetime::Secret.find_by_identifier(secret_id)).to be_nil
      expect(customer.pending_email_change.value).to be_nil
      expect(request_count).to eq(0)
      expect(Onetime::Jobs::Publisher).not_to have_received(:enqueue_email)
    end

    it 'publishes neither the link nor its delivery status if cancellation wins at EXEC' do
      logic = build_logic
      logic.raise_concerns
      allow(customer).to receive(:transaction).and_wrap_original do |original, &write|
        customer.email_change_generation.delete!
        original.call(&write)
      end

      expect { logic.process }.to raise_error(Onetime::FormError)
      expect(customer.pending_email_change.value).to be_nil
      expect(customer.pending_email_delivery_status.value).to be_nil
      expect(request_count).to eq(0)
      expect(Onetime::Jobs::Publisher).not_to have_received(:enqueue_email)
    end

    it 'verifies the password exactly once across raise_concerns + process' do
      logic = build_logic

      expect(logic).to receive(:verify_password).once.and_call_original

      logic.raise_concerns
      result = logic.process

      expect(result[:sent]).to be(true)
    end

    it 'verifies a wrong password exactly once (failed result is memoized)' do
      logic = build_logic('password' => 'wrong-password')

      expect(logic).to receive(:verify_password).once.and_call_original

      expect { logic.raise_concerns }
        .to raise_error(Onetime::FormError, 'Current password is incorrect')
    end
  end
end
