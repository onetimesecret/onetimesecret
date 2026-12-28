# apps/web/auth/spec/integration/full_mfa/auth_mail_after_commit_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration: the auth emails go out with no transaction open
#            (full mode + AUTH_VERIFY_ACCOUNT_ENABLED and AUTH_EMAIL_AUTH_ENABLED)
# =============================================================================
#
# Without a job queue the request itself talks to the mail server. On SQLite an
# open transaction holds the write lock of the whole auth database, so an email
# sent inside one makes every sign-in wait for that mail server
# (Auth::Config::Email::Delivery, Auth::Config::Features::VerificationKey).
#
# Each example runs the real publisher with jobs off and looks at the
# connection at the moment the mail layer is called.
#
# WHY THIS LANE: verify_account and email_auth are on in full-mfa only.
#
# RUN:
#   tests/lanes/run full-mfa \
#     --only apps/web/auth/spec/integration/full_mfa/auth_mail_after_commit_spec.rb
# =============================================================================

require_relative '../../spec_helper'

RSpec.describe 'Auth emails and the auth database transaction',
  :aggregate_failures,
  :full_auth_mode,
  type: :integration do
  include UnlockAccountHelper

  let(:password) { 'AfterCommit-1234!xyz' }

  # One entry per email: whether a transaction was open, and the message.
  let(:deliveries) { [] }

  before(:all) do
    next if [:verify_account, :email_auth, :lockout].all? { |name| Auth::Config.features.include?(name) }

    raise 'verify_account, email_auth and lockout have to be loaded: run via `tests/lanes/run full-mfa`'
  end

  before do
    publisher = Onetime::Jobs::Publisher.new
    allow(publisher).to receive(:jobs_enabled?).and_return(false)
    allow(Onetime::Jobs::Publisher).to receive(:new).and_return(publisher)
    # The other notices go out on a thread of their own.
    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email).and_return(true)
    allow(Onetime::Mail).to receive(:deliver_raw) do |message, **|
      deliveries << { in_transaction: auth_db.in_transaction?, message: message }
      true
    end
  end

  def address(prefix)
    "#{prefix}-#{SecureRandom.hex(8)}@example.com"
  end

  def post_auth(path, **params)
    clear_cookies
    csrf_json_post("/auth/#{path}", **params)
    last_response
  end

  def expect_one_email_outside_a_transaction(email)
    expect(deliveries.size).to eq(1)
    expect(Array(deliveries.first[:message][:to])).to eq([email])
    expect(deliveries.first[:in_transaction]).to be(false)
  end

  def verification_key_row(account_id)
    auth_db[:account_verification_keys].where(id: account_id).first
  end

  # An unverified account outside both resend throttles.
  def unverified_account(email)
    expect(post_auth('create-account', login: email, password: password).status).to eq(200)
    account = auth_db[:accounts].where(email: email).first
    auth_db[:account_verification_keys].where(id: account[:id]).update(email_last_sent: Time.now - 3600)
    Onetime::Security::VerificationEmailWindow.reset!(email)
    deliveries.clear
    account
  end

  it 'sends a password reset link after the commit' do
    email = address('reset')
    id    = seed_account_with_password(email, password: password)

    expect(post_auth('reset-password-request', login: email).status).to eq(200)

    expect_one_email_outside_a_transaction(email)
    expect(auth_db[:account_password_reset_keys].where(id: id).count).to eq(1)
  end

  it 'sends an unlock link after the commit' do
    email = address('unlock')
    lock_account(seed_account_with_password(email, password: password))

    expect(post_auth('unlock-account-request', login: email).status).to eq(200)

    expect_one_email_outside_a_transaction(email)
  end

  it 'sends a sign-in link after the commit' do
    email = address('magic')
    seed_account_with_password(email, password: password)

    expect(post_auth('email-login-request', login: email).status).to eq(200)

    expect_one_email_outside_a_transaction(email)
  end

  it 'sends the link of a sign-up after the commit' do
    email = address('signup')

    expect(post_auth('create-account', login: email, password: password).status).to eq(200)

    expect_one_email_outside_a_transaction(email)
  end

  it 'sends no link when the request is rolled back' do
    email = address('rolled-back')
    id    = seed_account_with_password(email, password: password)
    allow(Auth::Logging).to receive(:log_auth_event).and_call_original
    allow(Auth::Logging).to receive(:log_auth_event).with(:password_reset_requested, any_args).and_raise('boom')

    expect(post_auth('reset-password-request', login: email).status).to eq(500)

    expect(auth_db[:account_password_reset_keys].where(id: id).count).to eq(0)
    expect(deliveries).to be_empty
  end

  describe 'a resend of the verification link' do
    it 'goes out with no transaction open and stores the mailed key afterwards' do
      email   = address('resend')
      account = unverified_account(email)
      before  = verification_key_row(account[:id])
      during  = nil
      allow(Onetime::Mail).to receive(:deliver_raw) do |message, **|
        during = verification_key_row(account[:id])
        deliveries << { in_transaction: auth_db.in_transaction?, message: message }
        true
      end

      expect(post_auth('verify-account-resend', login: email).status).to eq(200)

      expect_one_email_outside_a_transaction(email)
      expect(during).to eq(before)
      after = verification_key_row(account[:id])
      expect(after[:key]).not_to eq(before[:key])
      expect(after[:email_last_sent]).to be > before[:email_last_sent]
    end

    # The key is replaced when a credential changes, so that links sent before
    # stop working. The link of a resend that was on its way is one of those.
    it 'does not bring back a key that was replaced while the email went out' do
      email    = address('replaced')
      account  = unverified_account(email)
      replaced = SecureRandom.hex(16)
      allow(Onetime::Mail).to receive(:deliver_raw) do |message, **|
        auth_db[:account_verification_keys].where(id: account[:id]).update(key: replaced)
        deliveries << { message: message }
        true
      end

      expect(post_auth('verify-account-resend', login: email).status).to eq(200)

      expect(deliveries.size).to eq(1)
      expect(verification_key_row(account[:id])[:key]).to eq(replaced)
    end

    it 'still records the time when the address already got its email for the window' do
      email   = address('window')
      account = unverified_account(email)
      before  = verification_key_row(account[:id])
      expect(Onetime::Security::VerificationEmailWindow.claim?(email)).to be(true)

      expect(post_auth('verify-account-resend', login: email).status).to eq(200)

      expect(deliveries).to be_empty
      after = verification_key_row(account[:id])
      expect(after.slice(:key, :requested_at)).to eq(before.slice(:key, :requested_at))
      expect(after[:email_last_sent]).to be > before[:email_last_sent]
    end
  end
end
