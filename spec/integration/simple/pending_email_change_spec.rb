# spec/integration/simple/pending_email_change_spec.rb
#
# frozen_string_literal: true

# A change of address waits up to a day for the link that was mailed to the new
# address, and following that link needs no sign-in (ConfirmEmailChange). A
# password reset and a password change cancel it, in simple auth mode in
# AccountAPI's ResetPassword and UpdatePassword. In full mode the Rodauth hooks
# do it: spec/integration/full/hooks/account_lifecycle_spec.rb.
#
# Run: tests/lanes/run simple --only spec/integration/simple/pending_email_change_spec.rb

require_relative '../integration_spec_helper'

RSpec.describe 'A requested change of address in simple mode', :aggregate_failures, type: :integration do
  include_context 'auth_rack_test'

  let(:password) { 'Before-Change1234!' }
  let(:new_password) { 'After-Change5678!' }
  let(:email) { "address-change-#{SecureRandom.hex(8)}@integration-test.example.com" }
  let(:new_email) { "address-changed-#{SecureRandom.hex(8)}@integration-test.example.com" }
  let!(:customer) do
    Onetime::Customer.create!(email: email, verified: true, verified_by: 'legacy').tap do |record|
      record.update_passphrase!(password)
    end
  end
  let(:app) do
    @pending_email_change_app ||= begin
      Onetime::Application::Registry.reset!
      Onetime::Application::Registry.prepare_application_registry
      Onetime::Application::Registry.generate_rack_url_map
    end
  end

  before(:all) { Onetime.boot! :test }

  before do
    skip 'requires simple auth mode' unless Onetime.auth_config.simple_enabled?

    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email).and_return(true)
    clear_cookies
  end

  after { stored&.destroy! }

  def stored
    Onetime::Customer.load(customer.objid)
  end

  def sign_in(with: password)
    clear_cookies
    post_json '/auth/login', { login: email, password: with }
    last_response.status
  end

  def request_change
    expect(sign_in).to eq(200), last_response.body
    post_json '/api/account/change-email', { password: password, new_email: new_email }
    expect(last_response.status).to eq(200), last_response.body
    stored.pending_email_change.value.tap { |token| expect(token.to_s).not_to be_empty }
  end

  def confirm_change(token)
    clear_cookies
    post_json '/api/account/confirm-email-change', { token: token }
    last_response.status
  end

  def change_password
    post_json '/api/account/change-password',
      { password: password, newpassword: new_password, 'password-confirm': new_password }
    last_response.status
  end

  def reset_password
    clear_cookies
    post_json '/auth/reset-password-request', { login: email }
    expect(last_response.status).to eq(200), last_response.body
    post_json '/auth/reset-password',
      { key: stored.reset_secret.value, password: new_password, 'password-confirm': new_password }
    last_response.status
  end

  def expect_cancelled(token)
    expect(confirm_change(token)).to eq(404), last_response.body
    expect(stored.email).to eq(email)
    expect(stored.pending_email_change.value).to be_nil
    expect(stored.pending_email_delivery_status.value).to be_nil
  end

  # The change cannot be cancelled until the block returns.
  def while_it_cannot_be_cancelled(token)
    broken = true
    allow_any_instance_of(Onetime::Secret).to receive(:destroy!).and_wrap_original do |original, *args|
      raise Redis::CannotConnectError if broken && original.receiver.identifier == token

      original.call(*args)
    end
    yield
  ensure
    broken = false
  end

  it 'is cancelled by a password reset' do
    token = request_change

    expect(reset_password).to eq(200), last_response.body

    expect(stored.passphrase?(new_password)).to be(true)
    expect_cancelled(token)
  end

  it 'refuses a request that checked the password before a reset' do
    strategy = double(session: {}, user: stored, auth_method: 'sessionauth', metadata: {})
    request  = AccountAPI::Logic::Account::RequestEmailChange.new(
      strategy, { 'password' => password, 'new_email' => new_email }
    )
    request.raise_concerns

    expect(reset_password).to eq(200), last_response.body

    expect { request.process }.to raise_error(Onetime::FormError)
    expect(stored.pending_email_change.value).to be_nil
    expect(stored.pending_email_delivery_status.value).to be_nil
    expect(stored.passphrase?(new_password)).to be(true)
  end

  it 'refuses a confirmation that checked the link before a reset' do
    token = request_change
    strategy = double(session: {}, user: nil, auth_method: 'noauth', metadata: {})
    confirmation = AccountAPI::Logic::Account::ConfirmEmailChange.new(strategy, { 'token' => token })
    confirmation.raise_concerns

    expect(reset_password).to eq(200), last_response.body

    expect { confirmation.process }.to raise_error(Onetime::FormError)
    expect(stored.email).to eq(email)
    expect(stored.passphrase?(new_password)).to be(true)
  end

  it 'is cancelled by a password change' do
    token = request_change

    expect(change_password).to eq(200), last_response.body

    expect(stored.passphrase?(new_password)).to be(true)
    expect_cancelled(token)
  end

  it 'leaves the password as it was when a reset cannot cancel it' do
    token = request_change

    while_it_cannot_be_cancelled(token) { expect(reset_password).to be >= 500 }
    expect(stored.passphrase?(password)).to be(true)

    # The first link is used up. The next one finishes the work.
    expect(reset_password).to eq(200), last_response.body
    expect_cancelled(token)
  end

  it 'leaves the password as it was when a password change cannot cancel it' do
    token = request_change

    while_it_cannot_be_cancelled(token) { expect(change_password).to be >= 500 }
    expect(stored.passphrase?(password)).to be(true)

    expect(change_password).to eq(200), last_response.body
    expect_cancelled(token)
  end

  # Case folding turns the first address into the second one, which is a
  # different mailbox and got no mail.
  describe 'to an address that case folding turns into a different one' do
    let(:mailed) { new_email.sub('@', "-stra\u00DFe@") }
    let(:folded) { new_email.sub('@', '-strasse@') }

    it 'is refused when it is requested' do
      expect(sign_in).to eq(200), last_response.body
      post_json '/api/account/change-email', { password: password, new_email: mailed }

      expect(last_response.status).to eq(422), last_response.body
      expect(stored.pending_email_change.value).to be_nil
      expect(Onetime::Jobs::Publisher).not_to have_received(:enqueue_email)
    end

    # A request from before the check, with its link still open.
    it 'is refused when an open link is followed or mailed again' do
      token             = request_change
      secret            = Onetime::Secret.find_by_identifier(token)
      secret.ciphertext = mailed
      secret.save

      post_json '/api/account/resend-email-change-confirmation'
      expect(last_response.status).to eq(422), last_response.body
      expect(Onetime::Jobs::Publisher).not_to have_received(:enqueue_email)
        .with(:email_change_confirmation, hash_including(new_email: mailed), anything)

      expect(confirm_change(token)).to eq(422), last_response.body
      expect(last_response.body).to include('This confirmation link is no longer valid')
      expect(stored.email).to eq(email)
      expect(Onetime::Customer.email_exists?(folded)).to be(false)
    end
  end

  it 'works when the person signs out and in again' do
    token = request_change
    post_json '/auth/logout'
    expect(sign_in).to eq(200), last_response.body

    expect(confirm_change(token)).to eq(200), last_response.body
    expect(stored.email).to eq(new_email)
  end
end
