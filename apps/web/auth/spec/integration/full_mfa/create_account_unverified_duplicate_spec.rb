# apps/web/auth/spec/integration/full_mfa/create_account_unverified_duplicate_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration: sign-up for an address that already has an
#            UNVERIFIED account (full mode + AUTH_VERIFY_ACCOUNT_ENABLED=true)
# =============================================================================
#
# POST /auth/create-account answers a login that already has an account with
# the response a fresh sign-up gets (audit 2026-08-02 M-2,
# config/overrides/account_enumeration.rb and the before_create_account
# duplicate branch in config/hooks/account.rb). For an unverified account it
# sends nothing and leaves the verification key alone. The address owner can
# use Resend (POST /auth/verify-account-resend), which still mails.
#
# FEATURE GATE: verify_account is one-shot per process and on only in the
# full-mfa lane (tests/lanes/full-mfa/env, AUTH_VERIFY_ACCOUNT_ENABLED=true).
# Elsewhere a new account is created open, there is no verification email,
# and the examples skip.
#
# RUN:
#   tests/lanes/run full-mfa \
#     --only apps/web/auth/spec/integration/full_mfa/create_account_unverified_duplicate_spec.rb
# =============================================================================

require_relative '../../spec_helper'
require 'auth/operations/customers/expire_unverified'
require 'auth/operations/customers/set_verification'
require 'onetime/operations/sessions/store'

RSpec.describe 'Sign-up for an address that has an unverified account',
  :aggregate_failures,
  :full_auth_mode,
  type: :integration do
  let(:password) { 'Unverified-Dup1234!xyz' }

  # Every email a request sends, verification or otherwise.
  let(:mailed) { [] }

  before do
    unless Auth::Config.features.include?(:verify_account)
      skip 'verify_account feature disabled at boot (AUTH_VERIFY_ACCOUNT_ENABLED); ' \
           'new accounts are created open and get no verification email'
    end

    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email_raw) do |*args, **|
      mailed << args
      true
    end
    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email) do |*args, **|
      mailed << args
      true
    end
  end

  # Signup addresses must pass Truemail and SignupValidation, so they use
  # @example.com (as create_account_enumeration_spec.rb does), not
  # unique_test_email's domain.
  def signup_email(prefix)
    "#{prefix}-#{SecureRandom.hex(8)}@example.com"
  end

  # Exercise the real publisher's inline fallback without a broker.
  def disable_background_jobs
    publisher = Onetime::Jobs::Publisher.new
    allow(publisher).to receive(:jobs_enabled?).and_return(false)
    allow(Onetime::Jobs::Publisher).to receive(:new).and_return(publisher)
  end

  # One sign-up from a fresh browser: new session, new CSRF token.
  def sign_up(email)
    clear_cookies
    csrf_json_post('/auth/create-account', login: email, password: password)
    answer(last_response)
  end

  # Everything a caller can compare two answers by. The CSRF token, the
  # request id and the session cookie's value and expiry are per request, so
  # only their presence, and the cookie's name and attributes, are kept.
  def answer(response)
    headers = response.headers.to_h.transform_keys(&:downcase)
    {
      status: response.status,
      body: JSON.parse(response.body),
      headers: headers.except('x-csrf-token', 'x-request-id', 'set-cookie'),
      per_request_headers: headers.slice('x-csrf-token', 'x-request-id').transform_values { |v| !v.to_s.empty? },
      cookies: headers['set-cookie'].to_s.split("\n").map { |cookie| cookie_shape(cookie) },
    }
  end

  def cookie_shape(cookie)
    name, *attributes = cookie.split(/;\s*/)
    [name.split('=', 2).first, *attributes.map { |attribute| attribute.sub(/\Aexpires=.*/i, 'expires') }]
  end

  def account_rows(email)
    auth_db[:accounts].where(email: OT::Utils.normalize_email(email)).all
  end

  def verification_key_row(account_id)
    auth_db[:account_verification_keys].where(id: account_id).first
  end

  # An unverified account made by an ordinary sign-up, its verification email
  # last sent an hour ago: outside Rodauth's resend window
  # (verify_account_skip_resend_email_within, 300 seconds) and outside the
  # per-address window (Onetime::Security::VerificationEmailWindow), so
  # neither alone would hold a resend back. Clears the mail the sign-up sent.
  def unverified_account(email)
    expect(sign_up(email)[:status]).to eq(200)
    account = account_rows(email).first
    expect(account[:status_id]).to eq(AuthTestConstants::STATUS_UNVERIFIED)
    expect(verification_key_row(account[:id])).not_to be_nil

    auth_db[:account_verification_keys].where(id: account[:id]).update(email_last_sent: Time.now - 3600)
    Onetime::Security::VerificationEmailWindow.reset!(email)
    mailed.clear
    account
  end

  it 'sends no email and leaves the account and its verification key as they were' do
    email   = signup_email('dup-unverified')
    account = unverified_account(email)
    key     = verification_key_row(account[:id])

    expect(sign_up(email)[:status]).to eq(200)

    expect(mailed).to be_empty, "a duplicate sign-up sent: #{mailed.inspect}"
    expect(verification_key_row(account[:id])).to eq(key)
    expect(account_rows(email)).to eq([account])
  end

  it 'answers exactly like a fresh sign-up and like a sign-up for a verified account' do
    email = signup_email('dup-unverified')
    unverified_account(email)

    verified = signup_email('dup-verified')
    expect(sign_up(verified)[:status]).to eq(200)
    auth_db[:accounts].where(email: verified).update(status_id: AuthTestConstants::STATUS_VERIFIED)

    duplicate = sign_up(email)

    expect(duplicate[:status]).to eq(200)
    expect(duplicate[:body]).not_to have_key('error')
    expect(duplicate[:body]).not_to have_key('field-error')
    expect(duplicate).to eq(sign_up(signup_email('fresh')))
    expect(duplicate).to eq(sign_up(verified))
  end

  it 'leaves Resend working for that account after the duplicate sign-up' do
    email   = signup_email('dup-resend')
    account = unverified_account(email)
    key     = verification_key_row(account[:id])

    sign_up(email)
    mailed.clear

    clear_cookies
    csrf_json_post('/auth/verify-account-resend', login: email)

    expect(last_response.status).to eq(200)
    expect(mailed.map(&:first)).to contain_exactly(include(to: contain_exactly(email))),
      "expected one resend to #{email}, got: #{mailed.inspect}"
    # A new link, not the first one again (review finding G06-V1-1).
    expect(verification_key_row(account[:id])[:key]).not_to eq(key[:key])
  end

  it 'lets the mailbox owner choose a new password after duplicate signup and resend' do
    email   = signup_email('dup-owner')
    account = unverified_account(email)
    expect(auth_db[:account_password_hashes].where(id: account[:id]).count).to eq(0)

    expect(sign_up(email)[:status]).to eq(200)
    expect(mailed).to be_empty

    clear_cookies
    csrf_json_post('/auth/verify-account-resend', login: email)
    expect(last_response.status).to eq(200)
    expect(mailed.size).to eq(1)
    link = mailed.first.first[:body].to_s[%r{https?://\S+?/verify-account\?key=\S+}]
    expect(link).not_to be_nil
    key = Rack::Utils.parse_query(URI.parse(link).query).fetch('key')

    owner_password = 'MailboxOwner-Password123!'
    clear_cookies
    csrf_json_post('/auth/verify-account', key: key, password: owner_password)
    expect(last_response.status).to eq(200), last_response.body

    clear_cookies
    csrf_json_post('/auth/login', login: email, password: password)
    expect(last_response.status).not_to eq(200)

    clear_cookies
    csrf_json_post('/auth/login', login: email, password: owner_password)
    expect(last_response.status).to eq(200), last_response.body
  end

  # Review finding G06-V1-1: the emailed key had no deadline of its own, and a
  # resend mailed the same key again.
  describe 'the link a resend sends' do
    def resend(email, via: :auth)
      clear_cookies
      if via == :api
        json_post('/api/account/resend-verification-email', login: email)
      else
        csrf_json_post('/auth/verify-account-resend', login: email)
      end
      answer(last_response)
    end

    def follow(key)
      clear_cookies
      csrf_json_post('/auth/verify-account', key: key, password: password)
      last_response.status
    end

    # The key as the link carries it: the account id and an HMAC of the
    # stored value, so it is read from the email.
    def mailed_key
      link = mailed.last.first[:body].to_s[%r{https?://\S+?/verify-account\?key=\S+}]
      expect(link).not_to be_nil
      Rack::Utils.parse_query(URI.parse(link).query).fetch('key')
    end

    # Signs up and returns the account and the key of its first email, with
    # both resend throttles out of the way.
    def signed_up(prefix)
      email = signup_email(prefix)
      expect(sign_up(email)[:status]).to eq(200)
      key     = mailed_key
      account = account_rows(email).first
      reopen_resend(account)
      [email, account, key]
    end

    def reopen_resend(account)
      auth_db[:account_verification_keys].where(id: account[:id]).update(email_last_sent: Time.now - 3600)
      Onetime::Security::VerificationEmailWindow.reset!(account[:email])
      mailed.clear
    end

    def age_key(account, seconds)
      auth_db[:account_verification_keys].where(id: account[:id])
        .update(requested_at: Sequel.date_sub(Sequel::CURRENT_TIMESTAMP, seconds: seconds))
    end

    def customer_of(account)
      Onetime::Customer.find_by_extid(account[:external_id])
    end

    it 'is a new one, and the one sent before stops working' do
      email, _account, first_key = signed_up('renewed')

      expect(resend(email)[:status]).to eq(200)

      expect(mailed.size).to eq(1)
      expect(mailed_key).not_to eq(first_key)
      expect(follow(first_key)).to eq(401)
      expect(follow(mailed_key)).to eq(200)
    end

    it 'works for an account whose first link is past its deadline' do
      email, account, first_key = signed_up('late')
      Onetime::Customer.cancel_unverified_expiration(customer_of(account).objid)
      age_key(account, Onetime::Customer.unverified_account_ttl + 60)
      expect(follow(first_key)).to eq(401)

      expect(resend(email)[:status]).to eq(200)

      expect(follow(mailed_key)).to eq(200)
      expect(account_rows(email).first[:status_id]).to eq(AuthTestConstants::STATUS_VERIFIED)
    end

    it 'leaves the first link working when the address already got its email for the window' do
      email, account, first_key = signed_up('held-back')
      expect(Onetime::Security::VerificationEmailWindow.claim?(email)).to be(true)
      key_before = verification_key_row(account[:id])

      expect(resend(email)[:status]).to eq(200)

      expect(mailed).to be_empty
      expect(verification_key_row(account[:id]).slice(:key, :requested_at)).to eq(key_before.slice(:key, :requested_at))
      expect(follow(first_key)).to eq(200)
    end

    it 'does not outlive the unverified deadline of the account' do
      email, account, _first_key = signed_up('capped')
      customer                   = customer_of(account)
      deadline                   = customer.unverified_expiration_at

      expect(resend(email)[:status]).to eq(200)
      expect(customer.unverified_expiration_at).to eq(deadline)

      Onetime::Customer.schedule_unverified_expiration(customer.objid, Familia.now.to_i - 1)
      expect(follow(mailed_key)).to eq(401)
    ensure
      Onetime::Customer.cancel_unverified_expiration(customer.objid) if customer
    end

    it 'is not sent, and nothing changes, for an account past its unverified deadline' do
      email, account, _first_key = signed_up('past-due')
      customer                   = customer_of(account)
      Onetime::Customer.schedule_unverified_expiration(customer.objid, Familia.now.to_i - 1)
      key_before = verification_key_row(account[:id])

      answered = resend(email)

      expect(answered).to eq(resend(signup_email('nobody')))
      expect(mailed).to be_empty
      expect(verification_key_row(account[:id])).to eq(key_before)
      expect(Onetime::Security::VerificationEmailWindow.claim?(email)).to be(true)
    ensure
      Onetime::Customer.cancel_unverified_expiration(customer.objid) if customer
    end

    def use_sync_delivery
      allow(Onetime::Jobs::Publisher).to receive(:enqueue_email_raw).and_call_original
      disable_background_jobs
    end

    [:auth, :api].each do |route|
      it "keeps the first link and uniform response when synchronous resend fails via #{route}" do
        email, account, first_key = signed_up('mail-down')
        key_before                = verification_key_row(account[:id])
        use_sync_delivery
        allow(Onetime::Mail).to receive(:deliver_raw).and_raise(Onetime::Mail::DeliveryError.new('down'))

        response = resend(email, via: route)
        expect(Onetime::Mail).to have_received(:deliver_raw).once
        expect(response[:status]).to eq(200)
        expect(response).to eq(resend(signup_email('nobody'), via: route))
        expect(verification_key_row(account[:id])).to eq(key_before)
        expect(follow(first_key)).to eq(200)
      end
    end

    # Neither route tells the person that the email was not sent, so the
    # operator has to hear of it, with the reason (review finding G26-V4-2).
    [:auth, :api].each do |route|
      it "reports the failed delivery of a resend to the operator via #{route}" do
        email, account, _first_key = signed_up('mail-down-report')
        failure                    = Onetime::Mail::DeliveryError.new('down')
        use_sync_delivery
        allow(Onetime::Mail).to receive(:deliver_raw).and_raise(failure)
        allow(Auth::Logging).to receive(:log_error).and_call_original
        stub_const('Sentry', double('Sentry', initialized?: true, capture_exception: nil))

        expect(resend(email, via: route)[:status]).to eq(200)

        expect(Auth::Logging).to have_received(:log_error)
          .with(:verify_account_resend_delivery_failed, exception: failure, account_id: account[:id])
        expect(Sentry).to have_received(:capture_exception).with(failure)
      end
    end

    # Only a resend raises for an email that cannot be sent. The others answer
    # as after a send: a sign-up has its account, a reset its key.
    it 'does not change how a sign-up and a password reset answer when their email cannot be sent' do
      registered = signup_email('mail-down-reset')
      seed_account_with_password(registered, password: password)
      sent       = sign_up(signup_email('mail-up-sign-up'))
      use_sync_delivery
      allow(Onetime::Mail).to receive(:deliver_raw).and_raise(Onetime::Mail::DeliveryError.new('down'))

      email = signup_email('mail-down-sign-up')
      expect(sign_up(email)).to eq(sent)
      expect(verification_key_row(account_rows(email).first[:id])).not_to be_nil

      resets = [registered, signup_email('nobody')].map do |login|
        clear_cookies
        csrf_json_post('/auth/reset-password-request', login: login)
        answer(last_response)
      end
      expect(resets.first[:status]).to eq(200)
      expect(resets.uniq.size).to eq(1)
      expect(Onetime::Mail).to have_received(:deliver_raw).twice
    end

    # Delivery skips an address on the suppression list, in the request or in
    # the job worker (Onetime::EmailSuppression). No new link arrives then, so
    # the one in the mailbox has to go on working (review finding G26-V5-3).
    # The email is handed over all the same, with that link, so that the skip
    # is logged and counted like every other one (review finding G26-V6-2).
    [:auth, :api].product([:sync, :queue]).each do |route, delivery|
      it "keeps the first link when the address is suppressed via #{route} (#{delivery})" do
        email, account, first_key = signed_up('suppressed')
        key_before                = verification_key_row(account[:id])
        Onetime::EmailSuppression.suppress!(address: email, reason: 'complaint', source: 'spec')
        use_sync_delivery if delivery == :sync
        skipped                   = Onetime::EmailSuppression.sends_skipped.to_i

        response = resend(email, via: route)

        if delivery == :sync
          expect(Onetime::EmailSuppression.sends_skipped.to_i - skipped).to eq(1)
        else
          expect(mailed.size).to eq(1)
          expect(mailed_key).to eq(first_key)
        end
        expect(response[:status]).to eq(200)
        expect(response).to eq(resend(signup_email('nobody'), via: route))
        expect(verification_key_row(account[:id]).slice(:key, :requested_at))
          .to eq(key_before.slice(:key, :requested_at))
        expect(follow(first_key)).to eq(200)
      ensure
        Onetime::EmailSuppression.remove!(email) if email
      end
    end

    it 'is a new one when the suppression list cannot be read' do
      email, _account, first_key = signed_up('suppression-down')
      allow(Onetime::EmailSuppression).to receive(:suppressed?).and_raise(Redis::CannotConnectError)

      expect(resend(email)[:status]).to eq(200)

      expect(Onetime::EmailSuppression).to have_received(:suppressed?).with(email)
      expect(mailed_key).not_to eq(first_key)
      expect(follow(mailed_key)).to eq(200)
    end

    it 'commits a successfully delivered synchronous resend through the account API' do
      email, _account, first_key = signed_up('mail-up')
      use_sync_delivery
      allow(Onetime::Mail).to receive(:deliver_raw) { |message, **| mailed << [message] }

      expect(resend(email, via: :api)[:status]).to eq(200)
      expect(follow(first_key)).to eq(401)
      expect(follow(mailed_key)).to eq(200)
    end

    it 'comes from the account API too' do
      email, _account, first_key = signed_up('api')

      expect(resend(email, via: :api)[:status]).to eq(200)
      expect(mailed.size).to eq(1)
      expect(mailed_key).not_to eq(first_key)
      expect(follow(mailed_key)).to eq(200)
    end

    # Review finding G05-V3-1. The account's own deadline is on its customer
    # record, so a link to an accounts row without one had no such limit. The
    # link is refused, and a resend creates the record and sends a new link.
    context 'when the account has no customer record' do
      before { stub_const('Onetime::Customer::STALE_EMAIL_INDEX_GRACE', 0) }

      # As release 0.27.0 left it: the record gone by its key TTL, the
      # accounts row, the key and the email index entry still there.
      def lose_customer_record(account)
        customer = customer_of(account)
        Onetime::Customer.cancel_unverified_expiration(customer.objid)
        Onetime::Customer.dbclient.del(customer.dbkey)
        expect(customer_of(account)).to be_nil
      end

      def verified?(account)
        auth_db[:accounts].where(id: account[:id]).get(:status_id) == AuthTestConstants::STATUS_VERIFIED
      end

      it 'refuses the link, and says that it is the link' do
        _email, account, key = signed_up('no-customer')
        lose_customer_record(account)

        expect(follow(key)).to eq(401)

        expect(json_body['reason']).to eq('invalid_verify_account_key')
        expect(verified?(account)).to be(false)
        expect(auth_db[:account_password_hashes].where(id: account[:id]).count).to eq(0)
      end

      # An unreadable datastore is not the same as no record: the person must
      # not be told that a good link is bad.
      it 'answers with an error, and keeps the link, when the record cannot be looked up' do
        _email, account, key = signed_up('lookup-down')
        allow(Onetime::Customer).to receive(:find_by_extid).and_raise(Redis::CannotConnectError)

        begin
          expect(follow(key)).to eq(500)
        rescue Redis::CannotConnectError
          nil
        end
        expect(verified?(account)).to be(false)

        allow(Onetime::Customer).to receive(:find_by_extid).and_call_original
        expect(follow(key)).to eq(200)
        expect(verified?(account)).to be(true)
      end

      it 'sends a link that works through Resend, and gives the account a record with a deadline' do
        email, account, first_key = signed_up('no-customer-resend')
        lose_customer_record(account)

        expect(resend(email)[:status]).to eq(200)

        customer = customer_of(account_rows(email).first)
        expect(customer.pending?).to be(true)
        expect(customer.unverified_expiration_at).to be > Familia.now.to_i
        expect(follow(first_key)).to eq(401)
        expect(follow(mailed_key)).to eq(200)
        expect(verified?(account)).to be(true)
        expect(customer_of(account_rows(email).first).account_verified?).to be(true)

        clear_cookies
        csrf_json_post('/auth/login', login: email, password: password)
        expect(last_response.status).to eq(200), last_response.body
      end

      it 'creates no record and no new key when the address already got its email for the window' do
        email, account, = signed_up('no-customer-window')
        lose_customer_record(account)
        key_before = verification_key_row(account[:id])[:key]
        expect(Onetime::Security::VerificationEmailWindow.claim?(email)).to be(true)

        expect(resend(email)[:status]).to eq(200)

        expect(mailed).to be_empty
        expect(verification_key_row(account[:id])[:key]).to eq(key_before)
        expect(customer_of(account)).to be_nil
      end

      it 'does not give the account the record that somebody else has at the address', :aggregate_failures do
        email, account, = signed_up('no-customer-taken')
        lose_customer_record(account)
        Onetime::Customer.email_index.remove(email)
        newcomer = Onetime::Customer.create!(email: email)
        named    = account_rows(email).first[:external_id]

        expect(resend(email)).to eq(resend(signup_email('nobody')))

        expect(mailed).to be_empty
        expect(account_rows(email).first[:external_id]).to eq(named)
      ensure
        newcomer&.destroy!
      end

      it 'answers a resend like any other, and sends nothing, when the record cannot be created' do
        email, account, = signed_up('no-customer-broken')
        lose_customer_record(account)
        allow(Onetime::Customer).to receive(:create!).and_raise(Onetime::Problem, 'not written')

        expect(resend(email)).to eq(resend(signup_email('nobody')))

        expect(mailed).to be_empty
      end
    end
  end

  # Review finding G05-V3-1. A sign-up whose customer record cannot be
  # written used to go through: the accounts row stayed without a record, and
  # its link is now refused. It is undone instead, and the person is told at
  # once and can try again.
  describe 'a sign-up whose customer record cannot be written' do
    def follow_mailed_link
      link = mailed.last.first[:body].to_s[%r{https?://\S+?/verify-account\?key=\S+}]
      clear_cookies
      csrf_json_post('/auth/verify-account',
        key: Rack::Utils.parse_query(URI.parse(link).query).fetch('key'), password: password)
      last_response.status
    end

    def fail_once(receiver, method)
      failed = false
      allow(receiver).to receive(method).and_wrap_original do |original, *args, **options|
        next original.call(*args, **options) if failed

        failed = true
        raise Onetime::Problem, 'not written'
      end
    end

    # Makes the given methods raise on customers built from now on, while the
    # block answers true.
    def break_new_customers(*methods, &broken)
      allow(Onetime::Customer).to receive(:new).and_wrap_original do |build, *args, **fields|
        build.call(*args, **fields).tap do |customer|
          methods.each do |method|
            allow(customer).to receive(method).and_wrap_original do |original, *rest, **options|
              raise Redis::CannotConnectError if broken.call

              original.call(*rest, **options)
            end
          end
        end
      end
    end

    {
      'before the record exists' => ->(example) { example.fail_once(Onetime::Customer, :create!) },
      # Customer.create! writes the record, then saves it a second time.
      'between the two writes of the record' => ->(example) do
        failed = false
        example.break_new_customers(:save) { failed ? false : (failed = true) }
      end,
      'after the record exists' => ->(example) do
        failed = false
        example.allow_any_instance_of(Auth::Operations::EnsureCustomerForAccount)
          .to example.receive(:link_to_rodauth_account).and_wrap_original { |original, *args|
            next original.call(*args) if failed

            failed = true
            raise Onetime::Problem, 'not linked'
          }
      end,
    }.each do |moment, break_it|
      it "is refused and leaves nothing behind when it fails #{moment}, and works when tried again" do
        email = signup_email('no-record')
        break_it.call(self)

        refused = sign_up(email)

        expect(refused[:status]).to eq(400)
        expect(refused[:body]['error']).to eq('Unable to create account')
        expect(account_rows(email)).to be_empty
        expect(Onetime::Customer.email_exists?(email)).to be(false)
        expect(mailed).to be_empty

        # At once: the refused attempt used up neither the address nor its
        # one email per window.
        expect(sign_up(email)[:status]).to eq(200)
        expect(account_rows(email).size).to eq(1)
        expect(mailed.size).to eq(1)
        expect(follow_mailed_link).to eq(200)
        expect(account_rows(email).first[:status_id]).to eq(AuthTestConstants::STATUS_VERIFIED)
      end
    end

    # The record keeps the address, so without its accounts row every later
    # sign-up would be answered as a duplicate and Resend would find nothing.
    it 'keeps the account, and its link and Resend work, when the record cannot be removed' do
      email  = signup_email('record-stays')
      broken = true
      break_new_customers(:save, :destroy!) { broken }

      sign_up(email)
      broken = false

      record = Onetime::Customer.find_by_email(email)
      expect(record).not_to be_nil
      expect(account_rows(email).size).to eq(1)

      auth_db[:account_verification_keys].update(email_last_sent: Time.now - 86_400)
      Onetime::Security::VerificationEmailWindow.reset!(email)
      expect { csrf_json_post('/auth/verify-account-resend', login: email) }.to change(mailed, :size).by(1)

      expect(follow_mailed_link).to eq(200), last_response.body
      expect(account_rows(email).first[:status_id]).to eq(AuthTestConstants::STATUS_VERIFIED)
      clear_cookies
      csrf_json_post('/auth/login', login: email, password: password)
      expect(last_response.status).to eq(200), last_response.body
      expect(account_rows(email).first[:external_id]).to eq(record.extid)
      expect(Onetime::Customer.find_by_extid(record.extid)&.account_verified?).to be(true)
    end

    # Familia takes the address in the email index first and writes the record
    # after that. When the record is not written and the entry cannot be
    # removed, there is no record to delete, and the address is taken.
    it 'keeps the account, and Resend works, when only the address was taken' do
      stub_const('Onetime::Customer::STALE_EMAIL_INDEX_GRACE', 0)
      email  = signup_email('address-stays')
      broken = true
      break_new_customers(:persist_to_storage, :release_unique_email_index!) { broken }

      sign_up(email)
      broken = false

      expect(Onetime::Customer.email_exists?(email)).to be(true)
      expect(Onetime::Customer.find_by_email(email)).to be_nil
      expect(account_rows(email).size).to eq(1)

      auth_db[:account_verification_keys].update(email_last_sent: Time.now - 86_400)
      Onetime::Security::VerificationEmailWindow.reset!(email)
      expect { csrf_json_post('/auth/verify-account-resend', login: email) }.to change(mailed, :size).by(1)

      expect(follow_mailed_link).to eq(200), last_response.body
      expect(account_rows(email).first[:status_id]).to eq(AuthTestConstants::STATUS_VERIFIED)
      expect(Onetime::Customer.find_by_email(email)&.account_verified?).to be(true)
    end

    # Only the half-written record of such a sign-up is found by address. The
    # stamp is mailbox proof (Customer::MAILBOX_VERIFIED_BY), so any other
    # account that is not linked to a record leaves the record as it is.
    it 'does not mark a complete record verified through an account that is not linked to it' do
      email = signup_email('unlinked')
      expect(sign_up(email)[:status]).to eq(200)
      record = Onetime::Customer.find_by_email(email)
      auth_db[:accounts].where(email: email).update(external_id: nil)

      expect(follow_mailed_link).to eq(200), last_response.body

      expect(account_rows(email).first[:status_id]).to eq(AuthTestConstants::STATUS_VERIFIED)
      expect(Onetime::Customer.load(record.objid).account_verified?).to be(false)
    end
  end

  # Review finding G26-C4. Basic auth accepts an API key whether or not the
  # address of its customer is verified, so a key made before the emailed link
  # was followed was made without proving the address. The owner chooses the
  # password on the page of the link; the key goes, as it does when an SSO
  # sign-in verifies the account.
  describe 'an API key the account had before its link was followed' do
    let(:email) { signup_email('link-api-key') }

    before { allow(Onetime.auth_config).to receive(:paseto_enabled?).and_return(true) }

    # Signs up and returns the customer and the key of the emailed link.
    def signed_up_customer
      expect(sign_up(email)[:status]).to eq(200)
      link = mailed.last.first[:body].to_s[%r{https?://\S+?/verify-account\?key=\S+}]
      expect(link).not_to be_nil
      [customer_record, Rack::Utils.parse_query(URI.parse(link).query).fetch('key')]
    end

    def customer_record
      Onetime::Customer.find_by_extid(account_rows(email).first[:external_id])
    end

    def follow(key)
      clear_cookies
      csrf_json_post('/auth/verify-account', key: key, password: password)
      last_response.status
    end

    # A key made a minute ago, so that a token minted with it is older than
    # the moment the link is followed.
    def older_api_key(customer)
      customer.regenerate_apitoken.tap { customer.last_apitoken_update!(Familia.now.to_i - 60) }
    end

    def basic(api_key)
      "Basic #{Base64.strict_encode64("#{email}:#{api_key}")}"
    end

    def request_as(method, path, authorization)
      clear_cookies
      clear_body_headers
      header 'Accept', 'application/json'
      header 'Authorization', authorization
      public_send(method, path)
      last_response.status
    ensure
      header 'Authorization', nil
    end

    def mint_token(api_key)
      expect(request_as(:post, '/api/v3/token', basic(api_key))).to eq(200), last_response.body
      json_body.dig('record', 'token')
    end

    def token_status(token)
      request_as(:get, '/api/v3/receipt/recent', "Bearer #{token}")
    end

    it 'stops working once the link is followed, and so do the tokens minted with it' do
      customer, link_key = signed_up_customer
      api_key            = older_api_key(customer)
      token              = mint_token(api_key)
      expect(request_as(:get, '/api/account/', basic(api_key))).to eq(200)
      expect(token_status(token)).to eq(200)
      # The second the token was minted in, so that it is older than the link.
      sleep 1.1

      expect(follow(link_key)).to eq(200), last_response.body

      expect(customer_record.account_verified?).to be(true)
      expect(customer_record.apitoken.to_s).to eq('')
      expect(request_as(:get, '/api/account/', basic(api_key))).to eq(401)
      expect(token_status(token)).to eq(401)

      # The password chosen with the link is the owner's own and stays.
      clear_cookies
      csrf_json_post('/auth/login', login: email, password: password)
      expect(last_response.status).to eq(200), last_response.body
    end

    # Fail closed, and the link is not used up.
    it 'leaves the account unverified, and the link working, when it cannot be removed' do
      customer, link_key = signed_up_customer
      api_key            = customer.regenerate_apitoken
      broken             = true
      allow_any_instance_of(Onetime::Customer).to receive(:remove_field).and_wrap_original do |original, *args|
        raise Redis::CannotConnectError if broken && args.first == :apitoken

        original.call(*args)
      end

      begin
        expect(follow(link_key)).to eq(500)
      rescue Redis::CannotConnectError
        nil
      end
      account = account_rows(email).first
      expect(account[:status_id]).to eq(AuthTestConstants::STATUS_UNVERIFIED)
      expect(auth_db[:account_password_hashes].where(id: account[:id]).count).to eq(0)
      expect(customer_record.account_verified?).to be(false)

      broken = false
      expect(follow(link_key)).to eq(200), last_response.body
      expect(request_as(:get, '/api/account/', basic(api_key))).to eq(401)
    end

    it 'can be replaced after the verification, and the new one is kept when the link is followed again' do
      customer, link_key = signed_up_customer
      customer.regenerate_apitoken
      expect(follow(link_key)).to eq(200), last_response.body

      api_key = customer_record.regenerate_apitoken
      expect(follow(link_key)).to eq(401)

      expect(request_as(:get, '/api/account/', basic(api_key))).to eq(200), last_response.body
    end
  end

  # A change of address waits up to a day for the link that was mailed to the
  # new address. Following that link needs no sign-in, so a change requested
  # before the account's own address was proven goes when it is.
  describe 'a change of address that was requested before' do
    let(:email) { signup_email('address-change') }
    let(:new_email) { signup_email('address-changed') }

    after { Onetime::Customer.find_by_email(new_email)&.destroy! }

    def account
      account_rows(email).first
    end

    def customer_record
      Onetime::Customer.find_by_extid(account[:external_id])
    end

    def operator_sets(verified:)
      Auth::Operations::Customers::SetVerification.new(
        customer: customer_record, verified: verified, actor: 'spec', verified_by: verified ? 'cli_provision' : nil,
      ).call
    end

    def sign_in
      clear_cookies
      csrf_login(email, password: password)
    end

    # Requested on the open account, with the password.
    def request_change
      sign_in
      csrf_json_post('/api/account/change-email', password: password, new_email: new_email)
      expect(last_response.status).to eq(200), last_response.body
      clear_cookies
      customer_record.pending_email_change.value.tap { |token| expect(token.to_s).not_to eq('') }
    end

    # Un-verified by an operator while the change waits.
    def unverified_account_with_change
      seed_account_with_password(email, password: password)
      expect(operator_sets(verified: true)).to eq(:success)
      token = request_change
      expect(operator_sets(verified: false)).to eq(:success)
      expect(account[:status_id]).to eq(AuthTestConstants::STATUS_UNVERIFIED)
      token
    end

    # A sign-up whose emailed link still works, and which was open for a while.
    def signed_up_account_with_change
      expect(sign_up(email)[:status]).to eq(200)
      link = mailed.last.first[:body].to_s[%r{https?://\S+?/verify-account\?key=\S+}]
      expect(link).not_to be_nil
      hash = Argon2::Password.new(t_cost: 1, m_cost: 5, p_cost: 1).create(password)
      auth_db[:account_password_hashes].insert(id: account[:id], password_hash: hash)
      set_status(AuthTestConstants::STATUS_VERIFIED)
      token = request_change
      set_status(AuthTestConstants::STATUS_UNVERIFIED)
      auth_db[:account_password_hashes].where(id: account[:id]).delete
      [Rack::Utils.parse_query(URI.parse(link).query).fetch('key'), token]
    end

    def set_status(status_id)
      auth_db[:accounts].where(id: account[:id]).update(status_id: status_id)
    end

    def follow(key)
      clear_cookies
      csrf_json_post('/auth/verify-account', key: key, password: password)
      last_response.status
    rescue Redis::CannotConnectError
      500
    end

    def confirm_change(token)
      clear_cookies
      csrf_json_post('/api/account/confirm-email-change', token: token)
      last_response.status
    end

    def expect_cancelled(token)
      expect(confirm_change(token)).to eq(404), last_response.body
      expect(account).not_to be_nil
      expect(account_rows(new_email)).to be_empty
      expect(customer_record.email).to eq(email)
      expect(Onetime::Secret.find_by_identifier(token)).to be_nil
      expect(customer_record.pending_email_change.value).to be_nil
      expect(customer_record.pending_email_delivery_status.value).to be_nil
    end

    # The change cannot be cancelled until the block returns.
    def while_it_cannot_be_cancelled
      broken = true
      allow_any_instance_of(Onetime::Secret).to receive(:destroy!).and_wrap_original do |original, *args|
        raise Redis::CannotConnectError if broken

        original.call(*args)
      end
      yield
    ensure
      broken = false
    end

    def sso_sign_in
      clear_cookies
      response = sso_callback(email: email, uid: "sub-#{SecureRandom.hex(8)}")
      skip 'OmniAuth route not registered (OIDC discovery not available at boot)' if response.status == 404
    end

    it 'is cancelled when the emailed link is followed' do
      key, token = signed_up_account_with_change

      expect(follow(key)).to eq(200), last_response.body

      expect(account[:status_id]).to eq(AuthTestConstants::STATUS_VERIFIED)
      expect_cancelled(token)
    end

    it 'leaves the account unverified, and the emailed link working, when it cannot be cancelled' do
      key, token = signed_up_account_with_change

      while_it_cannot_be_cancelled { expect(follow(key)).to eq(500), last_response.body }
      expect(account[:status_id]).to eq(AuthTestConstants::STATUS_UNVERIFIED)
      expect(customer_record.account_verified?).to be(false)

      expect(follow(key)).to eq(200), last_response.body
      expect_cancelled(token)
    end

    context 'when an SSO sign-in verifies the account' do
      before do
        enable_platform_fallback
        allow(Onetime.auth_config).to receive(:trust_email_for_linking?).and_return(true)
      end

      it 'is cancelled' do
        token = unverified_account_with_change

        sso_sign_in

        expect(last_response.location.to_s).not_to include('auth_error')
        expect(account[:status_id]).to eq(AuthTestConstants::STATUS_VERIFIED)
        expect_cancelled(token)
      end

      it 'leaves the account unverified when it cannot be cancelled' do
        token = unverified_account_with_change

        while_it_cannot_be_cancelled { sso_sign_in }
        expect(account[:status_id]).to eq(AuthTestConstants::STATUS_UNVERIFIED)
        expect(auth_db[:account_identities].where(account_id: account[:id]).count).to eq(0)

        sso_sign_in
        expect(account[:status_id]).to eq(AuthTestConstants::STATUS_VERIFIED)
        expect_cancelled(token)
      end

      it 'is kept when the account was verified already, and works after signing in and out' do
        seed_account_with_password(email, password: password)
        expect(operator_sets(verified: true)).to eq(:success)
        token = request_change

        sso_sign_in
        expect(last_response.location.to_s).not_to include('auth_error')
        csrf_json_post('/auth/logout')
        expect(last_response.status).to eq(200), last_response.body
        sign_in

        expect(confirm_change(token)).to eq(200), last_response.body
        expect(account_rows(email)).to be_empty
        moved = account_rows(new_email).first
        expect(moved[:status_id]).to eq(AuthTestConstants::STATUS_VERIFIED)
        expect(Onetime::Customer.find_by_email(new_email)&.extid).to eq(moved[:external_id])
      end
    end
  end

  # Lettermint complaint case (Dec 2026): one verification email per address
  # per window, whatever Rodauth's per-account resend window says.
  it 'sends at most one verification email per address per window' do
    email   = signup_email('window')
    account = unverified_account(email)

    clear_cookies
    csrf_json_post('/auth/verify-account-resend', login: email)
    expect(last_response.status).to eq(200)
    expect(mailed.size).to eq(1), "expected the first resend to mail, got: #{mailed.inspect}"

    # Out of Rodauth's own resend window again: only the address window
    # is left to hold this one back.
    auth_db[:account_verification_keys].where(id: account[:id]).update(email_last_sent: Time.now - 3600)
    mailed.clear

    clear_cookies
    csrf_json_post('/auth/verify-account-resend', login: email)
    expect(last_response.status).to eq(200)
    expect(mailed).to be_empty, "expected no second email in the window, got: #{mailed.inspect}"
  end

  # Lettermint complaint case (Dec 2026): an account nobody verifies is
  # removed after a period (Customer::Features::UnverifiedExpiration,
  # Auth::Operations::Customers::ExpireUnverified). The registry and the
  # operation's other outcomes are covered in
  # try/unit/models/customer/unverified_expiration_try.rb and
  # try/unit/auth/operations/expire_unverified_try.rb; these examples cover
  # what full auth mode adds, the accounts row and its verification key.
  describe 'expiry of an account that was never verified' do
    def customer_of(account)
      Onetime::Customer.find_by_extid(account[:external_id])
    end

    # The key of the verification link in the last email sent.
    def mailed_verification_key
      link = mailed.last.first[:body].to_s[%r{https?://\S+?/verify-account\?key=\S+}]
      expect(link).not_to be_nil
      Rack::Utils.parse_query(URI.parse(link).query).fetch('key')
    end

    # Put the account's deadline in the past and run the scheduled removal,
    # for this account alone: the lane datastore can have due accounts of
    # other examples (review finding G05-V2-3). A block runs once the run has
    # read what is due.
    def expire(customer)
      Onetime::Customer.schedule_unverified_expiration(customer.objid, Familia.now.to_i - 60)
      allow(Onetime::Customer).to receive(:unverified_expirations_due).and_wrap_original do |original, now:, **|
        due = original.call(now: now, limit: 10_000) & [customer.objid]
        yield if block_given?
        due
      end
      result = Auth::Operations::Customers::ExpireUnverified.new(dry_run: false).call
      result.results.first
    end

    it 'gives the new, unverified customer a deadline and no key TTL' do
      account  = unverified_account(signup_email('deadline'))
      customer = customer_of(account)

      expect(customer.ttl).to eq(-1)
      expect(customer.unverified_expiration_at)
        .to be_within(300).of(Familia.now.to_i + Onetime::Customer.unverified_account_ttl)
    end

    it 'removes the customer, its workspace and the accounts row together' do
      email     = signup_email('expired')
      account   = unverified_account(email)
      customer  = customer_of(account)
      workspace = Onetime::Organization.find_by_contact_email(email)
      expect(workspace).not_to be_nil

      expect(expire(customer)).to include(status: :expired)

      expect(Onetime::Customer.exists?(customer.objid)).to be(false)
      expect(Onetime::Customer.email_exists?(email)).to be(false)
      expect(Onetime::Customer.find_by_extid(account[:external_id])).to be_nil
      expect(Onetime::Organization.load(workspace.objid)).to be_nil
      expect(Onetime::Organization.contact_email_index.get(email)).to be_nil
      expect(account_rows(email)).to be_empty
      expect(verification_key_row(account[:id])).to be_nil
      expect(customer.unverified_expiration_at).to be_nil
    end

    it 'refuses the old verification link afterwards, and the address can sign up again' do
      email = signup_email('again')
      expect(sign_up(email)[:status]).to eq(200)
      old_key  = mailed_verification_key
      account  = account_rows(email).first
      customer = customer_of(account)

      expect(expire(customer)).to include(status: :expired)

      clear_cookies
      csrf_json_post('/auth/verify-account', key: old_key, password: password)
      expect(last_response.status).not_to eq(200)
      expect(account_rows(email)).to be_empty

      # The deadline is days after the sign-up, well past the per-address
      # email window, which this example has not waited out.
      Onetime::Security::VerificationEmailWindow.reset!(email)
      mailed.clear

      expect(sign_up(email)[:status]).to eq(200)

      renewed = account_rows(email)
      expect(renewed.size).to eq(1)
      expect(renewed.first[:id]).not_to eq(account[:id])
      expect(renewed.first[:status_id]).to eq(AuthTestConstants::STATUS_UNVERIFIED)
      expect(mailed.size).to eq(1), "expected one verification email, got: #{mailed.inspect}"
      expect(mailed_verification_key).not_to eq(old_key)

      replacement = customer_of(renewed.first)
      expect(replacement.objid).not_to eq(customer.objid)
      expect(replacement.unverified_expiration_at).not_to be_nil
    end

    it 'cancels the deadline when the address is verified' do
      email = signup_email('verified-in-time')
      expect(sign_up(email)[:status]).to eq(200)
      key      = mailed_verification_key
      customer = customer_of(account_rows(email).first)
      expect(customer.unverified_expiration_at).not_to be_nil

      clear_cookies
      csrf_json_post('/auth/verify-account', key: key, password: password)
      expect(last_response.status).to eq(200), last_response.body

      expect(customer.unverified_expiration_at).to be_nil
      expect(Onetime::Customer.unverified_expirations_due(now: Familia.now.to_i + (365 * 86_400), limit: 10_000))
        .not_to include(customer.objid)
    end

    # rodauth-omniauth verifies an unverified account it signs in
    # (omniauth_verify_account) and does not run after_verify_account, so
    # the deadline has to be cancelled there as well. A provider trusted for
    # email linking reaches that step for an unverified password sign-up.
    context 'when an SSO sign-in verifies the account' do
      before do
        enable_platform_fallback
        allow(Onetime.auth_config).to receive(:trust_email_for_linking?).and_return(true)
      end

      after { teardown_mock_auth }

      it 'cancels the deadline' do
        email    = signup_email('sso-verified')
        account  = unverified_account(email)
        customer = customer_of(account)
        expect(customer.unverified_expiration_at).not_to be_nil

        response = sso_callback(email: email, uid: "sub-#{SecureRandom.hex(8)}")
        skip 'OmniAuth route not registered (OIDC discovery not available at boot)' if response.status == 404

        expect(response.status).to eq(302), response.body
        expect(auth_db[:accounts].where(id: account[:id]).get(:status_id))
          .to eq(AuthTestConstants::STATUS_VERIFIED)
        expect(Onetime::Customer.exists?(customer.objid)).to be(true)
        expect(customer.unverified_expiration_at).to be_nil
      end

      # Review finding R3-03. The customer record used to stay unverified, so
      # the owner of an open account got no reveal notice and no expiration
      # warning.
      it 'marks the customer record verified by SSO, which is no proof of the mailbox', :aggregate_failures do
        email    = signup_email('sso-customer')
        account  = unverified_account(email)
        customer = customer_of(account)
        expect(customer.notifiable?).to be(false)

        response = sso_callback(email: email, uid: "sub-#{SecureRandom.hex(8)}")
        skip 'OmniAuth route not registered (OIDC discovery not available at boot)' if response.status == 404

        expect(response.status).to eq(302), response.body
        stored = customer_of(account)
        expect(stored.account_verified?).to be(true)
        expect(stored.verified_by).to eq('sso')
        expect(stored.notifiable?).to be(true)
        expect(stored.mailbox_verified?).to be(false)
        expect(account_rows(email).first).to include(email_verified_at: nil, email_verified_by: nil)
      end

      # The two stores can disagree: an un-verify writes the accounts row first,
      # and the write of the customer record can fail.
      it 'keeps how the address was proven when the customer record still reads verified', :aggregate_failures do
        email                = signup_email('sso-keeps-proof')
        account              = unverified_account(email)
        customer             = customer_of(account)
        customer.verified    = true
        customer.verified_by = 'email'
        customer.save

        response = sso_callback(email: email, uid: "sub-#{SecureRandom.hex(8)}")
        skip 'OmniAuth route not registered (OIDC discovery not available at boot)' if response.status == 404

        expect(response.status).to eq(302), response.body
        expect(account_rows(email).first[:status_id]).to eq(AuthTestConstants::STATUS_VERIFIED)
        stored = customer_of(account)
        expect(stored.account_verified?).to be(true)
        expect(stored.verified_by).to eq('email')
        expect(stored.unverified_expiration_at).to be_nil
      end

      it 'signs in when the customer record cannot be marked', :aggregate_failures do
        email    = signup_email('sso-stamp-fails')
        account  = unverified_account(email)
        allow(Auth::Operations::SetCustomerVerification)
          .to receive(:record_sso_verification).and_raise(Redis::ConnectionError, 'down')

        response = sso_callback(email: email, uid: "sub-#{SecureRandom.hex(8)}")
        skip 'OmniAuth route not registered (OIDC discovery not available at boot)' if response.status == 404

        expect(Auth::Operations::SetCustomerVerification).to have_received(:record_sso_verification)
        expect(response.status).to eq(302), response.body
        expect(response.headers['Location'].to_s).not_to include('auth_error')
        expect(account_rows(email).first[:status_id]).to eq(AuthTestConstants::STATUS_VERIFIED)
        expect(customer_of(account)).to have_attributes(account_verified?: false, unverified_expiration_at: nil)
      end

      # The sign-in loads the customer before it removes the old credentials
      # and ends the other sessions.
      it 'keeps what another process recorded on the customer during the sign-in', :aggregate_failures do
        email   = signup_email('sso-stale-copy')
        account = unverified_account(email)
        allow(Auth::Operations::DiscardUnprovenCredentials).to receive(:call).and_wrap_original do |original, **options|
          original.call(**options)
          other             = customer_of(account)
          other.verified    = true
          other.verified_by = 'cli_provision'
          other.suspended   = true
          other.save
        end

        response = sso_callback(email: email, uid: "sub-#{SecureRandom.hex(8)}")
        skip 'OmniAuth route not registered (OIDC discovery not available at boot)' if response.status == 404

        expect(Auth::Operations::DiscardUnprovenCredentials).to have_received(:call)
        expect(customer_of(account)).to have_attributes(verified_by: 'cli_provision', suspended?: true)
      end

      # The provider's word is about the address of the accounts row.
      it 'leaves a customer record with another address unverified', :aggregate_failures do
        email    = signup_email('sso-drift')
        account  = unverified_account(email)
        customer = customer_of(account)
        customer.dbclient.hset(customer.dbkey, 'email', customer.serialize_value("other-#{email}"))

        response = sso_callback(email: email, uid: "sub-#{SecureRandom.hex(8)}")
        skip 'OmniAuth route not registered (OIDC discovery not available at boot)' if response.status == 404

        expect(account_rows(email).first[:status_id]).to eq(AuthTestConstants::STATUS_VERIFIED)
        expect(customer_of(account)).to have_attributes(account_verified?: false, unverified_expiration_at: nil)
      end

      # The session sweep runs after the commit, and inline without a queue. An
      # un-verify in that time used to be followed by the stamp.
      it 'does not mark a customer an operator un-verified right after the account was verified', :aggregate_failures do
        email   = signup_email('sso-unverified-again')
        account = unverified_account(email)
        allow(Onetime::Jobs::Publisher).to receive(:enqueue_session_revocation_sweep) do
          expect(account_rows(email).first[:status_id]).to eq(AuthTestConstants::STATUS_VERIFIED)
          Auth::Operations::Customers::SetVerification.new(
            customer: customer_of(account), verified: false, actor: 'cli:spec', verified_by: nil,
          ).call
          true
        end

        response = sso_callback(email: email, uid: "sub-#{SecureRandom.hex(8)}")
        skip 'OmniAuth route not registered (OIDC discovery not available at boot)' if response.status == 404

        expect(Onetime::Jobs::Publisher).to have_received(:enqueue_session_revocation_sweep)
        expect(account_rows(email).first[:status_id]).to eq(AuthTestConstants::STATUS_UNVERIFIED)
        expect(customer_of(account).account_verified?).to be(false)
      end
    end

    # The accounts row is the sign-in. A Verified row is never removed here,
    # even when the customer record still reads unverified.
    it 'keeps an account whose accounts row is verified' do
      email    = signup_email('row-verified')
      account  = unverified_account(email)
      customer = customer_of(account)
      auth_db[:accounts].where(id: account[:id]).update(status_id: AuthTestConstants::STATUS_VERIFIED)

      expect(expire(customer)).to include(status: :account_verified)

      expect(Onetime::Customer.exists?(customer.objid)).to be(true)
      expect(account_rows(email).map { |row| row[:id] }).to eq([account[:id]])
      expect(customer.unverified_expiration_at).to be_nil
    end

    # The same state, un-verified by an operator before the deadline. With
    # both stores unverified only the missing deadline tells this account, which
    # was in use, from a sign-up nobody verified (review finding G27-V1-1).
    it 'does not remove an account that an operator un-verified after only its accounts row was verified' do
      email    = signup_email('row-unverified-later')
      account  = unverified_account(email)
      customer = customer_of(account)
      auth_db[:accounts].where(id: account[:id]).update(status_id: AuthTestConstants::STATUS_VERIFIED)
      expect(customer.unverified_expiration_at).not_to be_nil

      result = Auth::Operations::Customers::SetVerification.new(
        customer: customer, verified: false, actor: 'cli:spec', verified_by: nil,
      ).call

      expect(result).to eq(:success)
      expect(account_rows(email).first[:status_id]).to eq(AuthTestConstants::STATUS_UNVERIFIED)
      expect(customer.unverified_expiration_at).to be_nil
    end

    # A run reads what is due once and then removes one account after the
    # other. The un-verify cancels the deadline of an account that is still
    # to come (review finding G27-V2-1).
    it 'does not remove an account that an operator un-verified after the run read what is due' do
      email    = signup_email('row-unverified-during')
      account  = unverified_account(email)
      customer = customer_of(account)
      auth_db[:accounts].where(id: account[:id]).update(status_id: AuthTestConstants::STATUS_VERIFIED)

      result = expire(customer) do
        Auth::Operations::Customers::SetVerification.new(
          customer: customer, verified: false, actor: 'cli:spec', verified_by: nil,
        ).call
      end

      expect(account_rows(email).map { |row| row[:status_id] }).to eq([AuthTestConstants::STATUS_UNVERIFIED])
      expect(Onetime::Customer.exists?(customer.objid)).to be(true)
      expect(result).to include(status: :cancelled)
    end

    # The removal reads the verification state, then takes several steps
    # before the accounts row goes. The owner can follow the link in between
    # (review finding G04-V1-1), so the state is read again at each step and,
    # for the accounts row, inside the transaction that deletes it.
    context 'when the owner verifies while the removal is under way' do
      # The route refuses a key once the deadline has passed (review finding
      # G06-V1-1), and these examples put the deadline in the past to run the
      # removal. The request that can still meet the removal half way is one
      # that loaded its account just before the deadline, so the link is
      # followed here as that request: past the deadline check.
      def follow_link(key)
        allow(Auth::Config::Hooks::Account).to receive(:unverified_deadline_passed?).and_return(false)
        clear_cookies
        csrf_json_post('/auth/verify-account', key: key, password: password)
        expect(last_response.status).to eq(200), last_response.body
      end

      def new_sign_up(prefix)
        email = signup_email(prefix)
        expect(sign_up(email)[:status]).to eq(200)
        account = account_rows(email).first
        [email, account, customer_of(account), mailed_verification_key]
      end

      it 'keeps the account when the link is followed just before the accounts row would be deleted' do
        _email, account, customer, key = new_sign_up('verified-at-delete')

        allow(Auth::Operations::RemoveAuthenticationData).to receive(:call).and_wrap_original do |original, **options|
          follow_link(key)
          original.call(**options)
        end

        expect(expire(customer)).to include(status: :verified)

        expect(auth_db[:accounts].where(id: account[:id]).get(:status_id))
          .to eq(AuthTestConstants::STATUS_VERIFIED)
        kept = Onetime::Customer.load(customer.objid)
        expect(kept).not_to be_nil
        expect(kept.account_verified?).to be(true)
        # The removal marked the record as closing before it reached the
        # accounts row. The account stays, so the marker goes.
        expect(kept.closing?).to be(false)
        expect(customer.unverified_expiration_at).to be_nil
      end

      it 'keeps the account and its workspace when the link is followed before the first removal step' do
        email, account, customer, key = new_sign_up('verified-at-start')
        workspace                     = Onetime::Organization.find_by_contact_email(email)
        expect(workspace).not_to be_nil

        followed = false
        allow(Auth::Operations::Customers::PurgePreflight).to receive(:new).and_wrap_original do |original, **options|
          unless followed
            followed = true
            follow_link(key)
          end
          original.call(**options)
        end

        expect(expire(customer)).to include(status: :verified)

        expect(Onetime::Organization.load(workspace.objid)).not_to be_nil
        expect(Onetime::Customer.load(customer.objid)&.account_verified?).to be(true)
        expect(auth_db[:accounts].where(id: account[:id]).get(:status_id))
          .to eq(AuthTestConstants::STATUS_VERIFIED)
        expect(customer.unverified_expiration_at).to be_nil
      end
    end

    # The deadline is read again before each step of a removal, as the
    # verification state is (review finding G27-V2-1).
    it 'keeps the account and its workspace when the deadline is cancelled before the first removal step' do
      email     = signup_email('cancelled-at-start')
      account   = unverified_account(email)
      customer  = customer_of(account)
      workspace = Onetime::Organization.find_by_contact_email(email)
      expect(workspace).not_to be_nil

      allow(Auth::Operations::Customers::PurgePreflight).to receive(:new).and_wrap_original do |original, **options|
        customer.clear_unverified_expiration!
        original.call(**options)
      end

      expect(expire(customer)).to include(status: :cancelled)

      expect(Onetime::Organization.load(workspace.objid)).not_to be_nil
      expect(Onetime::Customer.exists?(customer.objid)).to be(true)
      expect(account_rows(email).map { |row| row[:id] }).to eq([account[:id]])
      expect(Onetime::Customer.unverified_expiration_retry_at(customer.objid)).to be_nil
    end

    # Release 0.27.0 expired the customer record with a key TTL and left the
    # accounts row, its verification key and the email index entry behind.
    # The owner of such an address can still finish: Resend creates the
    # customer record again, which Customer.create! allows because it releases
    # the index entry of the record that is gone, and its link verifies.
    context 'with a 0.27.0 account whose customer record already expired by key TTL' do
      before { stub_const('Onetime::Customer::STALE_EMAIL_INDEX_GRACE', 0) }

      it 'verifies through Resend and signs in with the customer record Resend created' do
        email    = signup_email('key-ttl-gone')
        account  = unverified_account(email)
        customer = customer_of(account)
        Onetime::Customer.cancel_unverified_expiration(customer.objid)
        Onetime::Customer.dbclient.del(customer.dbkey)
        expect(Onetime::Customer.email_exists?(email)).to be(true)

        clear_cookies
        csrf_json_post('/auth/verify-account-resend', login: email)
        expect(last_response.status).to eq(200)
        expect(mailed.size).to eq(1)

        owner_password = 'MailboxOwner-Password123!'
        clear_cookies
        csrf_json_post('/auth/verify-account', key: mailed_verification_key, password: owner_password)
        expect(last_response.status).to eq(200), last_response.body
        expect(account_rows(email).first[:status_id]).to eq(AuthTestConstants::STATUS_VERIFIED)

        clear_cookies
        csrf_json_post('/auth/login', login: email, password: owner_password)
        expect(last_response.status).to eq(200), last_response.body

        recreated = Onetime::Customer.find_by_email(email)
        expect(recreated).not_to be_nil
        expect(recreated.objid).not_to eq(customer.objid)
        expect(recreated.account_verified?).to be(true)
        expect(account_rows(email).first[:external_id]).to eq(recreated.extid)
        expect(recreated.unverified_expiration_at).to be_nil
      end

      # Auth::Operations::Customers::PruneUnverifiedAccounts removes the row.
      # The address then has neither the row Resend works with nor, unless its
      # stale index entry goes too, a sign-up that creates anything.
      it 'signs up again and verifies after the leftover row was pruned', :aggregate_failures do
        require 'auth/operations/customers/prune_unverified_accounts'
        email    = signup_email('pruned')
        account  = unverified_account(email)
        customer = customer_of(account)
        Onetime::Customer.cancel_unverified_expiration(customer.objid)
        Onetime::Customer.dbclient.del(customer.dbkey)
        auth_db[:accounts].where(id: account[:id]).update(
          created_at: Sequel.date_sub(Sequel::CURRENT_TIMESTAMP, seconds: Onetime::Customer.unverified_account_ttl + 60),
        )

        pruned = Auth::Operations::Customers::PruneUnverifiedAccounts.new(dry_run: false).call
        expect(pruned.results).to include(include(account_id: account[:id], status: :removed))
        expect(account_rows(email)).to be_empty

        expect(sign_up(email)[:status]).to eq(200)
        renewed = account_rows(email).first
        expect(renewed).to include(status_id: AuthTestConstants::STATUS_UNVERIFIED)
        expect(renewed[:id]).not_to eq(account[:id])
        expect(mailed.size).to eq(1)

        clear_cookies
        csrf_json_post('/auth/verify-account', key: mailed_verification_key, password: password)
        expect(last_response.status).to eq(200), last_response.body
        expect(account_rows(email).first[:status_id]).to eq(AuthTestConstants::STATUS_VERIFIED)
        expect(customer_of(renewed).account_verified?).to be(true)
      end
    end
  end

  # Review finding G04-Q1. An SSO sign-in that reaches an unverified account
  # verifies it when the provider sends the account's own address, does not
  # withhold its verification, and no verification hold is recorded with the
  # account (omniauth_verify_account?, config/features/omniauth.rb). These
  # examples cover what that does to an unverified password sign-up: when the
  # sign-in reaches the account at all, and who can sign in afterwards.
  #
  # The sign-in reaches the account by its address only when the operator
  # has declared the provider trusted for email linking. The account address
  # and the provider address are then equal, so rodauth-omniauth's default
  # for omniauth_verify_account? (which compares the two) would verify it
  # too.
  describe 'an SSO sign-in for the address of an unverified sign-up' do
    # The key of the verification link in the last email sent.
    def emailed_key
      link = mailed.last.first[:body].to_s[%r{https?://\S+?/verify-account\?key=\S+}]
      expect(link).not_to be_nil
      Rack::Utils.parse_query(URI.parse(link).query).fetch('key')
    end

    def status_of(account)
      auth_db[:accounts].where(id: account[:id]).get(:status_id)
    end

    def identities_of(account)
      auth_db[:account_identities].where(account_id: account[:id]).all
    end

    def password_hashes_of(account)
      auth_db[:account_password_hashes].where(id: account[:id]).count
    end

    # Someone signs up with an address and a password of their choosing. The
    # verification email goes to the address, not to them.
    def sign_up_as_someone_else(email)
      expect(sign_up(email)[:status]).to eq(200)
      account = account_rows(email).first
      expect(account[:status_id]).to eq(AuthTestConstants::STATUS_UNVERIFIED)
      [account, emailed_key]
    end

    before { enable_platform_fallback }

    after { teardown_mock_auth }

    context 'when the provider is trusted for email linking' do
      before { allow(Onetime.auth_config).to receive(:trust_email_for_linking?).and_return(true) }

      it 'opens the account for the SSO identity and for nothing the sign-up supplied' do
        email        = signup_email('sso-opens')
        account, key = sign_up_as_someone_else(email)
        expect(password_hashes_of(account)).to eq(0)

        response = sso_callback(email: email, uid: "sub-#{SecureRandom.hex(8)}")
        skip 'OmniAuth route not registered (OIDC discovery not available at boot)' if response.status == 404

        expect(response.status).to eq(302), response.body
        expect(status_of(account)).to eq(AuthTestConstants::STATUS_VERIFIED)
        expect(identities_of(account).size).to eq(1)

        # The password given at sign-up was never stored, so it signs nobody in.
        expect(password_hashes_of(account)).to eq(0)
        clear_cookies
        csrf_json_post('/auth/login', login: email, password: password)
        expect(last_response.status).to eq(401), last_response.body

        # The emailed key went with the verification. It sets no password now.
        expect(verification_key_row(account[:id])).to be_nil
        clear_cookies
        csrf_json_post('/auth/verify-account', key: key, password: 'Chosen-After-Sso1234!')
        expect(last_response.status).to eq(401), last_response.body
        expect(password_hashes_of(account)).to eq(0)
      end

      # The verification takes the password, the API key and the sessions of
      # the account's customer record. A record that only has the same address
      # is not the account's.
      it 'verifies nothing when the accounts row names no customer record and another one has the address' do
        email      = signup_email('sso-unlinked')
        account, _ = sign_up_as_someone_else(email)
        other      = Onetime::Customer.find_by_extid(account[:external_id])
        other.update_passphrase(password)
        other.save
        other.regenerate_apitoken
        secrets    = [other.passphrase, other.apitoken]
        auth_db[:accounts].where(id: account[:id]).update(external_id: nil)

        response = sso_callback(email: email, uid: "sub-#{SecureRandom.hex(8)}")
        skip 'OmniAuth route not registered (OIDC discovery not available at boot)' if response.status == 404

        expect(response.location.to_s).to include('auth_error=account_needs_administrator')
        expect(status_of(account)).to eq(AuthTestConstants::STATUS_UNVERIFIED)
        expect(identities_of(account)).to be_empty
        kept = Onetime::Customer.load(other.objid)
        expect([kept.passphrase, kept.apitoken]).to eq(secrets)
      end
    end

    # Review finding G05-V1-5. A sign-up stores no password before its
    # address is verified, but an unverified account can have one: an operator
    # created it with a password, an earlier release stored it, or the account
    # was un-verified later. Nothing says who chose it, so when an SSO sign-in
    # is what verifies the address, that password stops working.
    context 'when the unverified account already has a password' do
      before { allow(Onetime.auth_config).to receive(:trust_email_for_linking?).and_return(true) }

      let(:email) { signup_email('sso-old-password') }

      def customer_of(account)
        Onetime::Customer.find_by_extid(account[:external_id])
      end

      def sso_sign_in(uid: "sub-#{SecureRandom.hex(8)}")
        clear_cookies
        response = sso_callback(email: email, uid: uid)
        skip 'OmniAuth route not registered (OIDC discovery not available at boot)' if response.status == 404

        expect(response.status).to eq(302), response.body
        expect(response.location).not_to include('auth_error')
      end

      def session_live?
        clear_body_headers
        get '/auth/account'
        last_response.status == 200
      end

      def session_stored?(sid)
        !Onetime::Operations::Sessions::Store.find_key(Familia.dbclient, sid).nil?
      end

      def api_key_status(key)
        clear_body_headers
        header 'Accept', 'application/json'
        header 'Authorization', "Basic #{Base64.strict_encode64("#{email}:#{key}")}"
        get '/api/account/'
        last_response.status
      ensure
        header 'Authorization', nil
      end

      def expect_password_refused
        clear_cookies
        csrf_json_post('/auth/login', login: email, password: password)
        expect(last_response.status).to eq(401), last_response.body
      end

      it 'stops accepting a password stored with the accounts row' do
        account = unverified_account(email)
        hash    = Argon2::Password.new(t_cost: 1, m_cost: 5, p_cost: 1).create(password)
        auth_db[:account_password_hashes].insert(id: account[:id], password_hash: hash)

        sso_sign_in

        expect(status_of(account)).to eq(AuthTestConstants::STATUS_VERIFIED)
        expect(session_live?).to be(true)
        expect(password_hashes_of(account)).to eq(0)
        expect_password_refused
      end

      # The login route accepts the password on the customer record when the
      # accounts row has none (config/overrides/password_migration.rb).
      it 'stops accepting a password stored on the customer record' do
        account = unverified_account(email)
        customer_of(account).update_passphrase!(password)

        sso_sign_in

        expect(status_of(account)).to eq(AuthTestConstants::STATUS_VERIFIED)
        expect(session_live?).to be(true)
        expect(customer_of(account).has_passphrase?).to be(false)
        expect_password_refused
        expect(password_hashes_of(account)).to eq(0)
      end

      def unverify_signed_in_account
        account_id = seed_account_with_password(email, password: password)
        account    = auth_db[:accounts].where(id: account_id).first
        clear_cookies
        csrf_json_post('/auth/login', login: email, password: password)
        expect(last_response.status).to eq(200), last_response.body

        other_browser = rack_mock_session.cookie_jar['onetime.session']

        Auth::Operations::Customers::SetVerification.new(
          customer: customer_of(account), verified: true, actor: 'spec', verified_by: 'cli_provision',
        ).call
        Auth::Operations::Customers::SetVerification.new(
          customer: customer_of(account), verified: false, actor: 'spec', verified_by: nil,
        ).call
        expect(status_of(account)).to eq(AuthTestConstants::STATUS_UNVERIFIED)
        expect(session_stored?(other_browser)).to be(true)
        [account, other_browser]
      end

      it 'ends the other sessions of the account and keeps the new one' do
        account, other_browser = unverify_signed_in_account

        sso_sign_in
        expect(session_live?).to be(true)
        expect(auth_db[:account_active_session_keys].where(account_id: account[:id]).count).to eq(1)

        clear_cookies
        set_cookie("onetime.session=#{other_browser}")
        expect(session_live?).to be(false)
        expect(session_stored?(other_browser)).to be(false)
      end

      # Everything that follows happens in one second.
      def stop_the_clock
        now = Time.now
        allow(Time).to receive(:now).and_return(now)
        allow(Familia).to receive(:now).and_return(now.to_f)
      end

      def untracked_login_in_verification_second
        stop_the_clock
        allow(Onetime.auth_config).to receive(:active_sessions_enabled?).and_return(false)

        tracking = Onetime::Operations::Sessions::TrackMetadata
        allow(tracking).to receive(:new).and_return(instance_double(tracking, call: nil))

        account, other_browser = unverify_signed_in_account
        expect(customer_of(account).active_sessions.revrange(0, -1)).to be_empty
        other_browser
      end

      it 'refuses an untracked same-second login before the session sweep runs' do
        other_browser = untracked_login_in_verification_second
        allow(Onetime::Jobs::Publisher).to receive(:enqueue_session_revocation_sweep).and_return(true)

        sso_sign_in
        expect(Onetime::Jobs::Publisher).to have_received(:enqueue_session_revocation_sweep)
        expect(session_live?).to be(true)
        expect(session_stored?(other_browser)).to be(true)

        clear_cookies
        set_cookie("onetime.session=#{other_browser}")
        expect(session_live?).to be(false)
      end

      it 'sweeps the untracked same-second login and keeps the verifying SSO session' do
        other_browser = untracked_login_in_verification_second
        disable_background_jobs

        sso_sign_in
        expect(session_live?).to be(true)
        expect(session_stored?(other_browser)).to be(false)

        clear_cookies
        set_cookie("onetime.session=#{other_browser}")
        expect(session_live?).to be(false)
      end

      # Review finding G26-V4-1. The sign-in that verified the account ended
      # the sessions of its own second. One that follows in that second, from
      # another device, is not one of them.
      it 'keeps an SSO sign-in that follows in the same second' do
        account = unverified_account(email)
        uid     = "sub-#{SecureRandom.hex(8)}"
        stop_the_clock

        sso_sign_in(uid: uid)
        verifying_browser = rack_mock_session.cookie_jar['onetime.session']
        expect(status_of(account)).to eq(AuthTestConstants::STATUS_VERIFIED)

        sso_sign_in(uid: uid)
        expect(session_live?).to be(true)

        # What the session sweep worker does, which may run after both.
        Onetime::Operations::Sessions::RevokeAllForCustomerExceptCurrent.new(
          customer: customer_of(account), honor_credential_watermark: true,
        ).call
        expect(session_live?).to be(true)

        clear_cookies
        set_cookie("onetime.session=#{verifying_browser}")
        expect(session_live?).to be(true)
      end

      # A password change ends the sessions of its second as well, and there
      # the order of the two is not known, so the sign-in is refused.
      it 'does not keep an SSO sign-in in the second of a password change' do
        account = unverified_account(email)
        uid     = "sub-#{SecureRandom.hex(8)}"
        sso_sign_in(uid: uid)
        hash    = Argon2::Password.new(t_cost: 1, m_cost: 5, p_cost: 1).create(password)
        auth_db[:account_password_hashes].insert(id: account[:id], password_hash: hash)

        stop_the_clock
        expect(Auth::Operations::UpdatePasswordMetadata.new(account: account).call).to be(true)

        sso_sign_in(uid: uid)
        expect(session_live?).to be(false)
      end

      # Review finding G26-C2. An API key acts for its customer whether or not
      # the address is verified, and an operator (bin/ots apitoken) or an old
      # release, which let a pending customer sign in, could give it one.
      it 'stops accepting an API key made before the address was proven, and the tokens minted with it' do
        account = unverified_account(email)
        api_key = customer_of(account).regenerate_apitoken
        clear_cookies
        expect(api_key_status(api_key)).to eq(200)
        minted_at = Familia.now.to_i

        sso_sign_in

        clear_cookies
        expect(api_key_status(api_key)).to eq(401)
        customer = customer_of(account)
        expect(customer.apitoken.to_s).to eq('')
        # The v3 verifier refuses a bearer token issued at or before this.
        expect(customer.bearer_token_watermark).to be >= minted_at
      end

      # What stays. A second factor, a passkey or another identity needs a
      # signed-in session of an open account, or the link in the email. On an
      # account an operator un-verified later they are the owner's own, and
      # taking them away would leave the account weaker.
      it 'keeps the second factors, passkeys and other identities of the account' do
        account = unverified_account(email)
        id      = account[:id]
        auth_db[:account_otp_keys].insert(id: id, key: 'otp-secret')
        auth_db[:account_recovery_codes].insert(id: id, code: 'recovery-code')
        auth_db[:account_webauthn_user_ids].insert(id: id, webauthn_id: "webauthn-user-#{id}")
        auth_db[:account_webauthn_keys].insert(
          account_id: id, webauthn_id: "passkey-#{id}", public_key: 'pk', sign_count: 0,
        )
        auth_db[:account_identities].insert(account_id: id, provider: 'github', issuer: '', uid: "gh-#{id}")

        sso_sign_in

        expect(status_of(account)).to eq(AuthTestConstants::STATUS_VERIFIED)
        expect(auth_db[:account_otp_keys].where(id: id).count).to eq(1)
        expect(auth_db[:account_recovery_codes].where(id: id).count).to eq(1)
        expect(auth_db[:account_webauthn_keys].where(account_id: id).count).to eq(1)
        expect(identities_of(account).map { |row| row[:provider] }).to contain_exactly('github', 'oidc')
      end

      # Fail closed: the account opens and the credentials go, or neither.
      it 'leaves the account unverified when the password cannot be cleared' do
        account = unverified_account(email)
        customer_of(account).update_passphrase!(password)
        allow_any_instance_of(Onetime::Customer).to receive(:remove_field).and_raise(Redis::CannotConnectError)

        clear_cookies
        sso_callback(email: email, uid: "sub-#{SecureRandom.hex(8)}")

        expect(status_of(account)).to eq(AuthTestConstants::STATUS_UNVERIFIED)
        expect(identities_of(account)).to be_empty
      end

      it 'leaves the account unverified when the API key cannot be cleared' do
        account = unverified_account(email)
        customer_of(account).regenerate_apitoken
        allow_any_instance_of(Onetime::Customer).to receive(:remove_field).and_call_original
        allow_any_instance_of(Onetime::Customer).to receive(:remove_field)
          .with(:apitoken).and_raise(Redis::CannotConnectError)

        clear_cookies
        sso_callback(email: email, uid: "sub-#{SecureRandom.hex(8)}")

        expect(status_of(account)).to eq(AuthTestConstants::STATUS_UNVERIFIED)
        expect(identities_of(account)).to be_empty
      end
    end

    # Review finding G04-Q1. An SSO sign-in also reaches an account through
    # an identity bound to it earlier, whatever address the provider sends.
    # An account an operator un-verified, or whose address an operator
    # changed, is Unverified and still has that identity. Only the provider's
    # word for the account's own address says anything about that mailbox.
    context 'when the identity is already bound to an account that was un-verified later' do
      let(:email) { signup_email('sso-bound') }
      let(:uid) { "sub-#{SecureRandom.hex(8)}" }

      # A first SSO sign-in creates the account, open, with its identity.
      def account_with_identity
        response = sso_callback(email: email, uid: uid)
        skip 'OmniAuth route not registered (OIDC discovery not available at boot)' if response.status == 404

        account = account_rows(email).first
        expect(account).not_to be_nil, "SSO sign-up created no account: #{response.location}"
        expect(status_of(account)).to eq(AuthTestConstants::STATUS_VERIFIED)
        expect(identities_of(account).size).to eq(1)

        clear_cookies
        account
      end

      def unverify(account)
        customer = Onetime::Customer.find_by_extid(account[:external_id])
        expect(
          Auth::Operations::Customers::SetVerification.new(
            customer: customer, verified: false, actor: 'spec', verified_by: nil,
          ).call,
        ).to eq(:success)
        expect(status_of(account)).to eq(AuthTestConstants::STATUS_UNVERIFIED)
      end

      def signed_in?
        clear_body_headers
        get '/auth/account'
        last_response.status == 200
      end

      it 'does not verify the account on another address, and signs nobody in' do
        account = account_with_identity
        unverify(account)

        response = sso_callback(email: signup_email('sso-other-address'), uid: uid)

        expect(response.status).to eq(302), response.body
        expect(response.location).to include('/signin?auth_error=account_unverified')
        expect(status_of(account)).to eq(AuthTestConstants::STATUS_UNVERIFIED)
        expect(signed_in?).to be(false)
      end

      it 'does not verify the account when the provider sends no address' do
        account = account_with_identity
        unverify(account)

        response = sso_callback(email: nil, uid: uid)

        expect(response.status).to eq(302), response.body
        expect(status_of(account)).to eq(AuthTestConstants::STATUS_UNVERIFIED)
        expect(signed_in?).to be(false)
      end

      # Un-verifying is not a block: the provider's word for this address
      # verifies it again. Suspending the account is the block.
      it 'verifies the account again when the provider sends its address in another letter case' do
        account = account_with_identity
        unverify(account)

        response = sso_callback(email: email.upcase, uid: uid)

        expect(response.status).to eq(302), response.body
        expect(status_of(account)).to eq(AuthTestConstants::STATUS_VERIFIED)
        expect(signed_in?).to be(true)
      end

      # Review finding G26-C1. The provider can send the account's address and
      # say in the same answer that it did not verify it. The JIT and the
      # trusted-link paths ask for that (email_verification_hold), and so
      # does this one. A claim that is absent is not a hold on any of them.
      def callback_with_claims(**claims)
        setup_mock_auth(email: email, uid: uid)
        mock = OmniAuth.config.mock_auth[:oidc]
        [mock.info, mock.extra.raw_info].each { |source| source.delete(:email_verified) }
        mock.extra.raw_info.merge!(claims)
        clear_body_headers
        post '/auth/sso/oidc/callback'
        last_response
      end

      {
        'says it did not verify the address' => { email_verified: false },
        'says so as a string' => { email_verified: 'false' },
        'says it did not verify the domain of the address' => { xms_edov: false },
      }.each do |provider_says, claims|
        it "does not verify the account when the provider #{provider_says}" do
          account = account_with_identity
          unverify(account)

          response = callback_with_claims(**claims)

          expect(response.status).to eq(302), response.body
          expect(response.location).to include('/signin?auth_error=account_unverified')
          expect(status_of(account)).to eq(AuthTestConstants::STATUS_UNVERIFIED)
          expect(signed_in?).to be(false)
        end
      end

      it 'does not verify the account when what the provider says cannot be read' do
        account = account_with_identity
        unverify(account)
        allow(Auth::Config::Hooks::OmniAuth).to receive(:fetch_claim).and_raise(TypeError, 'unreadable')

        response = callback_with_claims

        expect(response.location).to include('/signin?auth_error=account_unverified')
        expect(status_of(account)).to eq(AuthTestConstants::STATUS_UNVERIFIED)
        expect(signed_in?).to be(false)
      end

      it 'verifies the account when the provider does not say either way' do
        account = account_with_identity
        unverify(account)

        response = callback_with_claims

        expect(response.status).to eq(302), response.body
        expect(status_of(account)).to eq(AuthTestConstants::STATUS_VERIFIED)
        expect(signed_in?).to be(true)
      end

      it 'keeps signing in a verified account whose provider says it did not verify the address' do
        account = account_with_identity

        response = callback_with_claims(email_verified: false)

        expect(response.location).not_to include('auth_error')
        expect(status_of(account)).to eq(AuthTestConstants::STATUS_VERIFIED)
        expect(signed_in?).to be(true)
      end

      it 'keeps signing in a verified account whose provider sends another address' do
        account = account_with_identity

        response = sso_callback(email: signup_email('sso-renamed'), uid: uid)

        expect(response.status).to eq(302), response.body
        expect(response.location).not_to include('auth_error')
        expect(status_of(account)).to eq(AuthTestConstants::STATUS_VERIFIED)
        expect(signed_in?).to be(true)
      end

      # Review finding G26-C5. When the provider said at the first sign-in that
      # it did not verify the address, the account is open all the same, and
      # whoever signed in can have set a passkey, a second factor or another
      # identity on it. The reason is recorded (Customer#verification_hold).
      # Once an operator has un-verified the account, no later sign-in
      # verifies it: an operator does.
      context 'when the provider had not verified the address at the first sign-in' do
        def customer_of(account)
          Onetime::Customer.find_by_extid(account[:external_id])
        end

        def account_with_recorded_reason
          expect(callback_with_claims(email_verified: false).status).to eq(302), last_response.body
          account = account_rows(email).first
          expect(status_of(account)).to eq(AuthTestConstants::STATUS_VERIFIED)
          expect(customer_of(account).verification_hold).to eq('idp_unverified')
          clear_cookies
          account
        end

        def verify_as_operator(account)
          expect(
            Auth::Operations::Customers::SetVerification.new(
              customer: customer_of(account), verified: true, actor: 'spec', verified_by: 'cli_provision',
            ).call,
          ).to eq(:success)
        end

        def unverified_later
          account_with_recorded_reason.tap do |account|
            verify_as_operator(account)
            unverify(account)
          end
        end

        def recorded_with_the_row(account)
          auth_db[:accounts].where(id: account[:id]).get(:email_verification_hold)
        end

        def expect_refused(response, account)
          expect(response.status).to eq(302), response.body
          expect(response.location).to include('/signin?auth_error=account_unverified')
          expect(status_of(account)).to eq(AuthTestConstants::STATUS_UNVERIFIED)
          expect(signed_in?).to be(false)
        end

        # Either record of the reason is enough. The customer record can be
        # lost and made again without it, and a row written before migration
        # 015 has none.
        {
          'in both stores' => ->(_example, _account) {},
          'with the accounts row only' => ->(example, account) do
            example.customer_of(account).remove_field(:verification_hold)
            example.expect(example.customer_of(account).verification_held?).to example.be(false)
          end,
          'on the customer record only' => ->(example, account) do
            example.auth_db[:accounts].where(id: account[:id]).update(email_verification_hold: nil)
          end,
        }.each do |where, keep|
          it "does not verify the account, un-verified later, when the reason is recorded #{where}" do
            account = unverified_later
            expect(recorded_with_the_row(account)).to eq('idp_unverified')
            expect(customer_of(account).verification_hold).to eq('idp_unverified')
            keep.call(self, account)

            # The provider now says that it verified the account's address.
            expect_refused(sso_callback(email: email, uid: uid), account)
          end
        end

        # Review finding G26-V1-1. The customer record of such an account reads
        # unverified from the start, and only the accounts row says verified.
        it 'closes the account when an operator un-verifies it without verifying it first' do
          account = account_with_recorded_reason
          expect(customer_of(account).account_verified?).to be(false)

          unverify(account)

          expect(recorded_with_the_row(account)).to eq('idp_unverified')
          expect_refused(sso_callback(email: email, uid: uid), account)
        end

        it 'does not verify the account through a new identity of a provider trusted for email linking' do
          allow(Onetime.auth_config).to receive(:trust_email_for_linking?).and_return(true)
          account = unverified_later

          expect_refused(sso_callback(email: email, uid: "sub-#{SecureRandom.hex(8)}"), account)
          expect(identities_of(account).size).to eq(1)
        end

        it 'logs the account and the reason, and not the address' do
          account = unverified_later
          events  = []
          allow(Auth::Logging).to receive(:log_auth_event).and_wrap_original do |original, event, **payload|
            events << payload if event == :omniauth_verify_account_held
            original.call(event, **payload)
          end

          sso_callback(email: email, uid: uid)

          expect(events).to contain_exactly(
            include(account_id: account[:id], recorded_hold: 'idp_unverified', verification_hold: nil),
          )
          expect(events.inspect).not_to include(email)
        end

        it 'signs the person in again once an operator has verified the account' do
          account = unverified_later
          expect_refused(sso_callback(email: email, uid: uid), account)

          verify_as_operator(account)
          response = sso_callback(email: email, uid: uid)

          expect(response.location).not_to include('auth_error')
          expect(status_of(account)).to eq(AuthTestConstants::STATUS_VERIFIED)
          expect(signed_in?).to be(true)
        end

        # The reason alone refuses nobody: the account is open.
        it 'keeps signing in an account that was never un-verified' do
          account = account_with_recorded_reason

          response = callback_with_claims(email_verified: false)

          expect(response.location).not_to include('auth_error')
          expect(status_of(account)).to eq(AuthTestConstants::STATUS_VERIFIED)
          expect(signed_in?).to be(true)
        end
      end
    end

    context 'when the provider is not trusted for email linking' do
      it 'leaves the account unverified and binds no identity' do
        email      = signup_email('sso-untrusted')
        account, _ = sign_up_as_someone_else(email)

        response = sso_callback(email: email, uid: "sub-#{SecureRandom.hex(8)}")
        skip 'OmniAuth route not registered (OIDC discovery not available at boot)' if response.status == 404

        expect(response.status).to eq(302), response.body
        expect(status_of(account)).to eq(AuthTestConstants::STATUS_UNVERIFIED)
        expect(identities_of(account)).to be_empty
        expect(verification_key_row(account[:id])).not_to be_nil
      end
    end
  end
end
