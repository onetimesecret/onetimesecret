# spec/integration/full/api_key_password_change_spec.rb
#
# frozen_string_literal: true

# An API key is shown in the account settings, and any signed-in session can
# make a new one. So a key from before a password change or reset goes with
# the old password, as the sessions do: in full auth mode in the Rodauth
# hooks after_change_password and after_reset_password
# (apps/web/auth/config/hooks/account.rb). In simple mode AccountAPI's
# UpdatePassword and ResetPassword do it:
# spec/integration/simple/api_key_password_change_spec.rb.
#
# Database and application setup is handled by FullModeSuiteDatabase
# (see spec/support/full_mode_suite_database.rb).

require 'spec_helper'

RSpec.describe 'An API key in full mode', :aggregate_failures, :full_auth_mode, type: :integration do
  include_context 'auth_rack_test'

  let(:email) { "api-key-#{SecureRandom.hex(8)}@example.com" }
  let(:password) { 'SecureP@ss123!' }
  let(:new_password) { 'NewSecureP@ss456!' }

  before do
    post_json '/auth/create-account',
      { login: email, 'login-confirm': email, password: password, 'password-confirm': password }
    expect(last_response.status).to eq(200), last_response.body[0..500]
    sign_in
  end

  def stored
    Onetime::Customer.find_by_email(email)
  end

  def sign_in(with: password)
    clear_cookies
    post_json '/auth/login', { login: email, password: with }
    expect(last_response.status).to eq(200), last_response.body[0..500]
  end

  def password_accepted?(candidate)
    clear_cookies
    post_json '/auth/login', { login: email, password: candidate }
    last_response.status == 200
  end

  # As the account settings do.
  def make_api_key
    post_json '/api/account/apitoken'
    expect(last_response.status).to eq(200), last_response.body[0..500]
    json_response.dig('record', 'apitoken').tap { |key| expect(key.to_s).not_to be_empty }
  end

  # An API client has none of the browser's cookies.
  def api_status(key)
    with_session(:api_client) do
      get '/api/v2/receipt/recent', {},
        { 'HTTP_AUTHORIZATION' => "Basic #{Base64.strict_encode64("#{email}:#{key}")}" }
      last_response.status
    end
  end

  # Rodauth's own route.
  def change_password
    post_json '/auth/change-password',
      { password: password, 'new-password': new_password, 'password-confirm': new_password }
    last_response.status
  end

  # The reset key is stored as an HMAC, so the link in the mail is the only
  # place the value appears. Returns the key.
  def reset_password
    captured = []
    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email_raw)
      .and_wrap_original do |original, payload, **kwargs|
        captured << payload
        original.call(payload, **kwargs)
      end

    clear_cookies
    post_json '/auth/reset-password-request', { login: email }
    match = captured.map { |mail| mail[:body].to_s }.join("\n").match(/[?&]key=([^"'&\s<>]+)/)
    expect(match).not_to be_nil, 'no reset link in the captured mail'

    CGI.unescape(match[1]).tap { |key| reset_password_with(key) }
  end

  def reset_password_with(key)
    post_json '/auth/reset-password', { key: key, password: new_password, 'password-confirm': new_password }
    last_response.status
  end

  # API v1 answers every refused key with 404, and names the status it means.
  def api_v1_status(key)
    with_session(:api_v1_client) do
      get '/api/v1/authcheck', {},
        { 'HTTP_AUTHORIZATION' => "Basic #{Base64.strict_encode64("#{email}:#{key}")}" }
      [last_response.status, last_response.headers['X-OTS-Intended-Status']]
    end
  end

  def expect_removed(key)
    expect(api_status(key)).to eq(401)
    expect(api_v1_status(key)).to eq([404, '401'])
    expect(stored.apitoken.to_s).to be_empty
  end

  # The key cannot be removed until the block returns.
  def while_it_cannot_be_removed
    broken = true
    allow_any_instance_of(Onetime::Customer).to receive(:discard_apitoken!).and_wrap_original do |original, *args|
      raise Redis::CannotConnectError if broken

      original.call(*args)
    end
    yield
  ensure
    broken = false
  end

  # A request of a session that was signed in before the password changed,
  # stopped after the session was accepted and before the key is written.
  def api_key_request_in_flight
    strategy = double(
      session: { 'authenticated' => true, 'authenticated_at' => Familia.now.to_i - 60 },
      user: stored, auth_method: 'sessionauth', metadata: {},
    )
    AccountAPI::Logic::Account::GenerateAPIToken.new(strategy, {}).tap(&:raise_concerns)
  end

  # A request of such a session that saves the customer it loaded when it
  # was accepted.
  def preference_update_in_flight
    strategy = double(
      session: { 'authenticated' => true, 'authenticated_at' => Familia.now.to_i - 60 },
      user: stored, auth_method: 'sessionauth', metadata: {},
    )
    AccountAPI::Logic::Account::UpdateNotificationPreference
      .new(strategy, { 'field' => 'notify_on_reveal', 'value' => 'true' }).tap(&:raise_concerns)
  end

  # Whether the watermark was stamped by the time the key was removed.
  def stamped_before_removal?
    earlier = stored.last_password_update.to_i
    stamped = nil
    allow_any_instance_of(Onetime::Customer).to receive(:discard_apitoken!).and_wrap_original do |original, *args|
      stamped = stored.last_password_update.to_i > earlier
      original.call(*args)
    end
    yield
    stamped
  end

  # The watermark of the account's last password change is a second in the
  # past, so that the next stamp differs from it.
  def a_second_after_the_last_change
    sleep 0.05 while Familia.now.to_i <= stored.last_password_update.to_i
  end

  describe 'after a password change' do
    it 'is removed' do
      key = make_api_key
      expect(api_status(key)).to eq(200)
      expect(api_v1_status(key).first).to eq(200)
      allow(Auth::Logging).to receive(:log_auth_event).and_call_original

      expect(change_password).to eq(200), last_response.body[0..500]

      expect(password_accepted?(new_password)).to be(true)
      expect_removed(key)
      expect(Auth::Logging).to have_received(:log_auth_event)
        .with(:api_key_removed_on_change, hash_including(level: :info))
    end

    # GenerateAPIToken can only remove the key of a retired session once the
    # watermark is stamped, so the key has to go after the stamp.
    it 'is removed once the watermark is stamped' do
      make_api_key
      a_second_after_the_last_change

      expect(stamped_before_removal? { change_password }).to be(true)
    end

    it 'is not written back by a request that began before the change' do
      key     = make_api_key
      request = preference_update_in_flight

      expect(change_password).to eq(200), last_response.body[0..500]
      watermark = stored.last_password_update.to_i
      changed   = stored.updated.to_f
      request.process

      expect(stored.notify_on_reveal?).to be(true)
      expect(stored.updated.to_f).to be > changed
      expect(stored.last_password_update.to_i).to eq(watermark)
      expect_removed(key)
    end

    it 'can be made again by the session that changed the password' do
      key = make_api_key
      expect(change_password).to eq(200), last_response.body[0..500]

      new_key = make_api_key

      expect(new_key).not_to eq(key)
      expect(api_status(new_key)).to eq(200)
      expect(api_status(key)).to eq(401)
    end

    it 'is not left behind by a session that the change retires' do
      request = api_key_request_in_flight

      expect(change_password).to eq(200), last_response.body[0..500]

      expect { request.process }.to raise_error(Onetime::FormError)
      expect(request.apitoken).to be_nil
      expect(stored.apitoken.to_s).to be_empty
    end

    # The change stands: failing it would leave the old password accepted.
    it 'is reported when it cannot be removed, and the password is changed' do
      key = make_api_key
      allow(Auth::Logging).to receive(:log_auth_event).and_call_original

      while_it_cannot_be_removed { expect(change_password).to eq(200), last_response.body[0..500] }

      expect(Auth::Logging).to have_received(:log_auth_event)
        .with(:api_key_discard_FAILED, hash_including(level: :error, hook: :after_change_password))
      expect(password_accepted?(new_password)).to be(true)
      expect(password_accepted?(password)).to be(false)
      expect(api_status(key)).to eq(200)
    end

    it 'records nothing for an account without one' do
      allow(Auth::Logging).to receive(:log_auth_event).and_call_original

      expect(change_password).to eq(200), last_response.body[0..500]

      expect(Auth::Logging).not_to have_received(:log_auth_event).with(:api_key_removed_on_change, any_args)
    end
  end

  describe 'after a password reset' do
    it 'is removed once the watermark is stamped' do
      make_api_key
      a_second_after_the_last_change

      expect(stamped_before_removal? { reset_password }).to be(true)
    end

    it 'is removed' do
      key = make_api_key
      expect(api_status(key)).to eq(200)
      allow(Auth::Logging).to receive(:log_auth_event).and_call_original

      reset_password
      expect(last_response.status).to eq(200), last_response.body[0..500]

      expect(password_accepted?(new_password)).to be(true)
      expect_removed(key)
      expect(Auth::Logging).to have_received(:log_auth_event)
        .with(:api_key_removed_on_reset, hash_including(level: :info))
    end

    it 'is not left behind by a session that the reset retires' do
      request = api_key_request_in_flight

      reset_password
      expect(last_response.status).to eq(200), last_response.body[0..500]

      expect { request.process }.to raise_error(Onetime::FormError)
      expect(stored.apitoken.to_s).to be_empty
    end

    it 'is reported when it cannot be removed, and the password is reset' do
      key = make_api_key
      allow(Auth::Logging).to receive(:log_auth_event).and_call_original

      while_it_cannot_be_removed { reset_password }
      expect(last_response.status).to eq(200), last_response.body[0..500]

      expect(Auth::Logging).to have_received(:log_auth_event)
        .with(:api_key_discard_FAILED, hash_including(level: :error, hook: :after_reset_password))
      expect(password_accepted?(new_password)).to be(true)
      expect(password_accepted?(password)).to be(false)
      expect(api_status(key)).to eq(200)
    end
  end
end
