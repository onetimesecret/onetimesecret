# spec/integration/simple/create_account_verification_resend_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration — verification resend on duplicate signup in SIMPLE
#            mode (security audit 2026-07-31, dead-branch finding)
# =============================================================================
#
# `verified` is a boolean_field, and Onetime::Models::FieldTypes::BooleanFieldType
# canonicalizes every stored value to the STRING 'true'/'false'
# (lib/onetime/models/field_types/boolean_field_type.rb). "false" is truthy in Ruby,
# so `if @cust.verified` in CreateAccount#process took the silent-success
# branch for EVERY persisted customer and the resend at
# apps/api/account/logic/account/create_account.rb:86 was unreachable — a user
# whose first verification email was lost could never get it resent, despite
# the behavior table at apps/web/core/controllers/registration.rb:21
# ("No-autoverify + existing unverified → Yes (resent)"). The fix reads the
# predicate: `if @cust.verified?`.
#
# The unit spec masked the bug by stubbing `verified:` with real Ruby booleans,
# values the model never returns. These examples drive the REAL simple-mode
# rack stack with REAL persisted customers — no model stubs — so the canonical
# string form is what the branch actually sees. The resend example fails
# against the raw-read code; that is the point of this file.
#
# This file MUST live in spec/integration/simple/: in full mode /auth/* is
# Rodauth's (apps/web/auth/application.rb mounts longest-prefix-first) and
# POST /auth/create-account never reaches this logic class.
#
# The suite config has autoverify: false (spec/config.test.yaml:74), which
# these examples require: with autoverify on, the first signup would persist
# verified='true' and the resend branch would be legitimately unreachable.
# The one 'with autoverify on' context at the end turns it on in-process.
#
# RUN (the lane runner scrubs the dev env and starts the test services):
#   tests/lanes/run simple --only spec/integration/simple/create_account_verification_resend_spec.rb
#
# =============================================================================

require_relative '../integration_spec_helper'
require 'onetime/security/verification_email_window'

RSpec.describe 'Duplicate-signup verification resend in simple mode (audit dead-branch finding)', type: :integration do
  include Rack::Test::Methods

  def app
    # Memoize: repeated generate_rack_url_map calls corrupt middleware state.
    @app ||= begin
      Onetime::Application::Registry.reset!
      Onetime::Application::Registry.prepare_application_registry
      Onetime::Application::Registry.generate_rack_url_map
    end
  end

  before(:all) do
    require 'onetime'
    require 'onetime/config'
    Onetime.boot! :test
    require 'onetime/application/registry'

    app
  end

  before do
    # Full mode would route /auth/create-account to Rodauth — these assertions
    # would then be testing the wrong code path.
    skip 'requires simple auth mode' if Onetime.auth_config.full_enabled?

    # These examples depend on the first signup persisting verified='false'.
    autoverify = OT.conf.get('site.authentication.autoverify')
    # Match production semantics (resolve_autoverify): only the string/boolean
    # 'true' counts as on — a YAML string "false" must not abort the suite.
    raise "Test precondition broken: autoverify must be false in spec/config.test.yaml, got #{autoverify.inspect}" if autoverify.to_s == 'true'

    # Intercept the email where send_verification_email hands it over
    # (lib/onetime/logic/base.rb). Jobs are off in this lane, so without this
    # stub the publisher would start a thread per example that attempts real
    # SMTP. Everything upstream of the seam (Receipt.spawn_pair, secret
    # persistence, reset_secret write) still runs for real.
    @deliveries = []
    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email) do |template, data, **|
      @deliveries << { template: template, email: data[:email_address] }
      true
    end

    # These examples cover the per-customer cooldown and send twice to one
    # address on purpose; the per-address window has its own tests
    # (try/unit/security/verification_email_window_try.rb).
    allow(Onetime::Security::VerificationEmailWindow).to receive(:claim?).and_return(true)

    @created_emails = []
  end

  after do
    Array(@created_emails).each do |email|
      cust = Onetime::Customer.find_by_email(email)
      next unless cust

      Onetime::Customer.dbclient.del("verification_resend:cooldown:#{cust.objid}")
      cust.destroy!
    rescue StandardError => e
      warn "[create-account resend spec] customer cleanup failed: #{e.message}"
    end
  end

  def unique_email(prefix)
    "#{prefix}-#{SecureRandom.hex(8)}@integration-test.example.com"
  end

  # CSRF-correct JSON POST to the Core signup route (apps/web/core/
  # routes.txt:32). Setup failure must be LOUD: a silently-nil shrimp draws a
  # 403 from the CSRF middleware and surfaces as a misleading status-assertion
  # failure three lines later.
  def post_signup(login)
    clear_cookies

    header 'Content-Type', nil
    header 'Content-Length', nil
    header 'Accept', 'application/json'
    get '/'
    token = last_response.headers['X-CSRF-Token']

    if token.to_s.empty?
      raise "CSRF setup failed: GET / returned #{last_response.status} with no X-CSRF-Token header " \
            "(headers: #{last_response.headers.keys.sort.join(', ')})."
    end

    header 'Content-Type', 'application/json'
    header 'Accept', 'application/json'
    header 'X-CSRF-Token', token
    post '/auth/create-account',
         JSON.generate(login: login, password: 'integration-test-pw', skill: '', shrimp: token)

    if last_response.status == 403
      raise "CSRF rejected by the stack (403): #{last_response.body}. " \
            'This is a session/middleware problem, not a signup result.'
    end

    last_response
  end

  # Both signup outcomes must be the enumeration-safe generic success — a
  # bare 200 check would also pass if the route stopped reaching this logic.
  # next_action comes from resolve_autoverify alone, so it must not change
  # between a new and an existing login either.
  def expect_signup_success(response, context, next_action: 'verify_email')
    expect(response.status).to eq(200),
      "#{context} should succeed, got #{response.status}: #{response.body}"
    expect(JSON.parse(response.body)).to include('next_action' => next_action)
  end

  it 'resends the verification email when an unverified account re-submits signup' do
    email = unique_email('resend')
    @created_emails << email

    expect_signup_success(post_signup(email), 'Initial signup')

    cust = Onetime::Customer.find_by_email(email)
    expect(cust).not_to be_nil
    # The model stores the CANONICAL STRING — the exact value that made the
    # raw `if @cust.verified` read always-truthy.
    expect(cust.verified).to eq('false')
    expect(cust.verified?).to be(false)
    # reset_secret is a Familia related `string` object (customer.rb:129) —
    # compare its VALUE; the wrapper object is equal to itself by key.
    first_secret = cust.reset_secret.value
    expect(first_secret).not_to be_nil, 'initial signup must bind a verification secret'
    expect(@deliveries).to eq([{ template: :welcome, email: email }])

    expect_signup_success(post_signup(email), 'Duplicate signup for the unverified account')

    # The resend is observable two independent ways: a second :welcome
    # delivery, and a FRESH verification secret bound to the customer. Under
    # the raw-read bug, both assertions fail — the silent-success branch sends
    # nothing and leaves reset_secret untouched.
    expect(@deliveries.size).to eq(2),
      "duplicate signup for an unverified account must resend verification, deliveries: #{@deliveries.inspect}"
    expect(@deliveries.last).to eq({ template: :welcome, email: email })
    cust.refresh!
    expect(cust.reset_secret.value).not_to eq(first_secret),
      'resend must bind a fresh verification secret'
  end

  it 'takes the silent-success branch for a mailbox-verified account: 200, no email, secret untouched' do
    email = unique_email('verified')
    @created_emails << email

    expect_signup_success(post_signup(email), 'Initial signup')
    cust = Onetime::Customer.find_by_email(email)
    # The silent branch keys on MAILBOX proof (#4735), not the bare flag: the
    # provenance a followed verification link records.
    cust.verified    = true
    cust.verified_by = 'email'
    cust.save
    expect(cust.verified).to eq('true')
    expect(cust.mailbox_verified?).to be(true)
    secret_before   = cust.reset_secret.value
    delivery_before = @deliveries.size

    expect_signup_success(post_signup(email), 'Duplicate signup for the verified account')

    expect(@deliveries.size).to eq(delivery_before),
      "mailbox-verified account must NOT receive email on duplicate signup, deliveries: #{@deliveries.inspect}"
    cust.refresh!
    expect(cust.reset_secret.value).to eq(secret_before)
  end

  # #4735: `verified: true` with a provenance that is not mailbox proof (a card,
  # an IdP, autoverify, or none at all) is an open account whose address was
  # never proven. A duplicate signup resends the verification link to that
  # same address — the only path by which such an account gains mailbox
  # proof in simple mode — under the same cooldown as the unverified case.
  it 'resends for a verified account WITHOUT mailbox proof (verified_by: stripe_payment)' do
    email = unique_email('cardverified')
    @created_emails << email

    expect_signup_success(post_signup(email), 'Initial signup')
    cust = Onetime::Customer.find_by_email(email)
    cust.verified    = true
    cust.verified_by = 'stripe_payment'
    cust.save
    expect(cust.verified?).to be(true)
    expect(cust.mailbox_verified?).to be(false)
    secret_before   = cust.reset_secret.value
    delivery_before = @deliveries.size

    expect_signup_success(post_signup(email), 'Duplicate signup for the card-verified account')

    expect(@deliveries.size).to eq(delivery_before + 1),
      "an account without mailbox proof must get the resend, deliveries: #{@deliveries.inspect}"
    expect(@deliveries.last).to eq({ template: :welcome, email: email })
    cust.refresh!
    expect(cust.reset_secret.value).not_to eq(secret_before)
  end

  # reset_secret is shared with password recovery. A verified account without
  # mailbox proof now gets the resend, so a duplicate signup from anyone could
  # otherwise overwrite the recovery pointer the holder is about to redeem
  # (#4735 review, F6). The resend still goes out; the pointer stays put.
  it 'preserves an outstanding password-recovery pointer when resending for a verified legacy account' do
    email = unique_email('legacy-recovering')
    @created_emails << email

    expect_signup_success(post_signup(email), 'Initial signup')
    cust = Onetime::Customer.find_by_email(email)
    cust.verified    = true
    cust.verified_by = 'legacy'
    cust.save
    expect(cust.mailbox_verified?).to be(false)

    # What ResetPasswordRequest mints: receiptless, kind password_reset,
    # recorded as the account's reset_secret.
    recovery                    = Onetime::Secret.create!(owner_id: cust.objid)
    recovery.default_expiration = 24 * 60 * 60
    recovery.verification       = 'true'
    recovery.kind               = 'password_reset'
    recovery.save
    cust.reset_secret = recovery.identifier
    delivery_before = @deliveries.size

    expect_signup_success(post_signup(email), 'Duplicate signup during an outstanding recovery')

    expect(@deliveries.size).to eq(delivery_before + 1)
    expect(@deliveries.last).to eq({ template: :welcome, email: email })
    cust.refresh!
    expect(cust.reset_secret.value).to eq(recovery.identifier),
      'the resend must not overwrite a live recovery pointer'
    expect(cust.valid_reset_secret!(recovery)).to be(true), 'the recovery link must still redeem'
  end

  # ---------------------------------------------------------------------------
  # Review finding R3-07: the verification email was sent inside the request,
  # so a sign-up that mailed took as long as the mail server did, and one for
  # a registered address answered at once. The time said which it was.
  # ---------------------------------------------------------------------------
  describe 'an answer that does not depend on the address being registered' do
    # What a caller can compare: everything but the per-request values.
    def comparable(response)
      headers = response.headers.to_h.transform_keys(&:downcase)
      [response.status, JSON.parse(response.body), headers.except('x-csrf-token', 'x-request-id', 'set-cookie').keys.sort]
    end

    it 'is the same for a new, an unverified and a verified address' do
      email    = unique_email('answer')
      verified = unique_email('answer-verified')
      @created_emails.push(email, verified)

      new_address = comparable(post_signup(email))
      unverified  = comparable(post_signup(email))

      post_signup(verified)
      cust             = Onetime::Customer.find_by_email(verified)
      cust.verified    = true
      cust.verified_by = 'email'
      cust.role        = 'colonel'
      cust.save

      expect(unverified).to eq(new_address)
      expect(comparable(post_signup(verified))).to eq(new_address)
    end

    it 'does not wait for the mail server' do
      allow(Onetime::Jobs::Publisher).to receive(:enqueue_email).and_call_original
      mail_server_answers = Queue.new
      sent                = Queue.new
      allow(Onetime::Mail::Mailer).to receive(:deliver) do |template, data, **options|
        mail_server_answers.pop(timeout: 5)
        sent << { template: template, data: data, options: options }
      end

      email = unique_email('slow-mail')
      @created_emails << email
      response = post_signup(email)
      expect_signup_success(response, 'Sign-up while the mail server is slow')
      expect(sent).to be_empty

      mail_server_answers << true
      mail = sent.pop(timeout: 5)
      expect(mail).not_to be_nil, 'the verification email was never sent'
      expect(mail[:template]).to eq(:welcome)
      expect(mail[:data][:email_address]).to eq(email)
      expect(mail[:options][:locale]).to eq('en')

      # The link in the email carries the secret of this sign-up. The message
      # can travel as JSON through the queue, so it has the identifier.
      secret_id = Onetime::Customer.find_by_email(email).reset_secret.value
      queued    = JSON.parse(mail[:data].to_json, symbolize_names: true)
      expect(Onetime::Mail::Templates::Welcome.new(queued).verification_url).to end_with("/secret/#{secret_id}")
    end

    it 'tells the operator when the email could not be sent' do
      allow(Onetime::Jobs::Publisher).to receive(:enqueue_email).and_call_original
      allow(Onetime::Mail::Mailer).to receive(:deliver)
        .and_raise(Onetime::Mail::DeliveryError.new('SMTP unreachable', transient: true))
      logged = Queue.new
      allow(Onetime::Jobs::Publisher.logger).to receive(:error) { |message, **details| logged << [message, details] }

      email = unique_email('failed-mail')
      @created_emails << email
      expect_signup_success(post_signup(email), 'Sign-up while the mail server is down')

      message, details = logged.pop(timeout: 5)
      expect(message).to eq('Fallback email delivery failed')
      expect(details).to include(
        template: :welcome, recipient: OT::Utils.obscure_email(email), error: 'SMTP unreachable',
      )
      expect(details[:hint]).to include('bin/ots customers verify')
    end
  end

  # ---------------------------------------------------------------------------
  # Resend cooldown (PR #3955 review, Greptile P1): the resend branch is
  # unauthenticated, so without a throttle repeated duplicate signups spam the
  # mailbox AND rotate reset_secret on every request, invalidating the link the
  # victim was just sent. Onetime::Security::VerificationResendCooldown gates
  # the branch with SET NX EX on verification_resend:cooldown:{objid}. The
  # skip must be SILENT — response identical to the resend case — because any
  # observable difference is an account-existence oracle.
  # ---------------------------------------------------------------------------
  it 'silently skips the resend inside the cooldown window, with an identical response, and resends after expiry' do
    email = unique_email('cooldown')
    @created_emails << email

    expect_signup_success(post_signup(email), 'Initial signup')
    cust = Onetime::Customer.find_by_email(email)
    expect(cust).not_to be_nil
    cooldown_key = "verification_resend:cooldown:#{cust.objid}"

    # First duplicate: claims the cooldown slot and resends.
    first_dup = post_signup(email)
    expect_signup_success(first_dup, 'First duplicate signup')
    expect(@deliveries.size).to eq(2),
      "first duplicate must resend, deliveries: #{@deliveries.inspect}"
    expect(Onetime::Customer.dbclient.exists(cooldown_key)).to eq(1),
      'first resend must set the cooldown key'
    ttl = Onetime::Customer.dbclient.ttl(cooldown_key)
    expect(ttl).to be_between(1, Onetime::Security::VerificationResendCooldown::VERIFICATION_RESEND_COOLDOWN)
    cust.refresh!
    secret_after_first_dup = cust.reset_secret.value

    # Second duplicate inside the window: NO delivery, NO secret rotation —
    # and a response byte-identical to the resend case (enumeration safety).
    second_dup = post_signup(email)
    expect_signup_success(second_dup, 'Second duplicate signup (throttled)')
    expect(second_dup.status).to eq(first_dup.status)
    expect(second_dup.body).to eq(first_dup.body),
      'throttled and unthrottled duplicate signups must return identical bodies'
    expect(@deliveries.size).to eq(2),
      "duplicate signup inside the cooldown must NOT deliver again, deliveries: #{@deliveries.inspect}"
    cust.refresh!
    expect(cust.reset_secret.value).to eq(secret_after_first_dup),
      'throttled duplicate must not rotate the verification secret'

    # Simulate cooldown expiry by deleting the key: the next duplicate
    # resends again.
    Onetime::Customer.dbclient.del(cooldown_key)
    expect_signup_success(post_signup(email), 'Duplicate signup after cooldown expiry')
    expect(@deliveries.size).to eq(3),
      "post-expiry duplicate must resend, deliveries: #{@deliveries.inspect}"
    cust.refresh!
    expect(cust.reset_secret.value).not_to eq(secret_after_first_dup),
      'post-expiry resend must bind a fresh verification secret'
  end

  # ---------------------------------------------------------------------------
  # A customer hash that is gone while customer:email_index still names it
  # (0.27.0 gave unverified records a key TTL, and the index has none) must
  # not hold the address: Customer.create! raised Familia::RecordExistsError
  # for it, which no handler maps, so every later sign-up answered 500.
  # ---------------------------------------------------------------------------
  context 'when the email index entry outlives its customer record' do
    before do
      # Customer.create! leaves an entry alone while its objid is younger
      # than this, since that is what a sign-up still being written looks
      # like. The record here is seconds old.
      stub_const('Onetime::Customer::STALE_EMAIL_INDEX_GRACE', 0)
    end

    it 'creates a new account and sends its verification email' do
      email = unique_email('expired')
      @created_emails << email

      expect_signup_success(post_signup(email), 'Initial signup')
      expired = Onetime::Customer.find_by_email(email)
      expect(expired).not_to be_nil

      # What the key TTL leaves behind: no hash, and the index entry.
      Onetime::Customer.dbclient.del(expired.dbkey)
      expect(Onetime::Customer.find_by_email(email)).to be_nil
      expect(Onetime::Customer.email_exists?(email)).to be(true)

      second = post_signup(email)
      expect_signup_success(second, 'Sign-up after the record expired')

      recreated = Onetime::Customer.find_by_email(email)
      expect(recreated).not_to be_nil
      expect(recreated.objid).not_to eq(expired.objid)
      expect(recreated.verified?).to be(false)
      expect(@deliveries).to eq([{ template: :welcome, email: email }] * 2)
    end
  end

  # ---------------------------------------------------------------------------
  # The per-address window (Onetime::Security::VerificationEmailWindow): one
  # verification email per address per window, whichever path asks. The
  # examples above stub it open; these run it for real. A held-back send
  # mints no verification secret and answers like any other sign-up.
  # ---------------------------------------------------------------------------
  context 'with the per-address window enforced' do
    before do
      allow(Onetime::Security::VerificationEmailWindow).to receive(:claim?).and_call_original
    end

    after do
      Array(@created_emails).each { |email| Onetime::Security::VerificationEmailWindow.reset!(email) }
    end

    it 'sends nothing and mints no secret for a new sign-up whose address already used its window' do
      email = unique_email('window-new')
      @created_emails << email
      # Another path already mailed this address inside the window.
      expect(Onetime::Security::VerificationEmailWindow.claim?(email)).to be(true)
      expect(Onetime::Receipt).not_to receive(:spawn_pair)

      response = post_signup(email)

      expect_signup_success(response, 'Sign-up inside the address window')
      cust = Onetime::Customer.find_by_email(email)
      expect(cust).not_to be_nil
      expect(cust.verified?).to be(false)
      expect(@deliveries).to be_empty
      expect(cust.reset_secret.value).to be_nil
    end

    it 'sends no second email for a duplicate sign-up inside the window even when the resend cooldown is free' do
      email = unique_email('window-dup')
      @created_emails << email

      first = post_signup(email)
      expect_signup_success(first, 'Initial signup')
      cust = Onetime::Customer.find_by_email(email)
      secret_before = cust.reset_secret.value
      expect(secret_before).not_to be_nil
      expect(@deliveries).to eq([{ template: :welcome, email: email }])

      # No cooldown key yet: the cooldown claim succeeds, so only the
      # address window stands between this duplicate and a second email.
      expect(Onetime::Customer.dbclient.exists("verification_resend:cooldown:#{cust.objid}")).to eq(0)
      second = post_signup(email)

      expect_signup_success(second, 'Duplicate signup inside the address window')
      expect(second.body).to eq(first.body)
      expect(@deliveries.size).to eq(1),
        "a duplicate inside the window must not send again, deliveries: #{@deliveries.inspect}"
      cust.refresh!
      expect(cust.reset_secret.value).to eq(secret_before)
    end
  end

  # ---------------------------------------------------------------------------
  # An account nobody verifies is removed once its period has passed
  # (Customer::Features::UnverifiedExpiration, run by
  # Auth::Operations::Customers::ExpireUnverified). The address is then free:
  # it can sign up again, gets a new verification email, and the new link
  # verifies the new account.
  # ---------------------------------------------------------------------------
  context 'after the unverified account expired' do
    before { require 'auth/operations/customers/expire_unverified' }

    # Put the account's deadline in the past and run the scheduled removal,
    # for this account alone: the lane datastore can have due accounts of
    # other examples (review finding G05-V2-3).
    def expire(customer)
      Onetime::Customer.schedule_unverified_expiration(customer.objid, Familia.now.to_i - 60)
      allow(Onetime::Customer).to receive(:unverified_expirations_due).and_wrap_original do |original, now:, **|
        original.call(now: now, limit: 10_000) & [customer.objid]
      end
      result = Auth::Operations::Customers::ExpireUnverified.new(dry_run: false).call
      result.results.first
    end

    # Follow a verification link the way the SPA does.
    def follow_link(secret)
      clear_cookies
      header 'Content-Type', nil
      header 'Accept', 'application/json'
      get '/'
      token = last_response.headers['X-CSRF-Token']
      header 'Content-Type', 'application/json'
      header 'X-CSRF-Token', token
      post "/api/v3/guest/secret/#{secret}/reveal", JSON.generate(continue: true)
      expect(last_response.status).to eq(200), "reveal: #{last_response.status} #{last_response.body}"
    end

    it 'lets the address sign up again and verify with the new link' do
      email = unique_email('expired-then-back')
      @created_emails << email

      expect_signup_success(post_signup(email), 'Initial signup')
      first      = Onetime::Customer.find_by_email(email)
      old_secret = first.reset_secret.value
      expect(first.unverified_expiration_at).not_to be_nil

      expect(expire(first)).to include(status: :expired)
      expect(Onetime::Customer.find_by_email(email)).to be_nil
      expect(Onetime::Customer.email_exists?(email)).to be(false)

      second = post_signup(email)
      expect_signup_success(second, 'Sign-up after the account expired')
      renewed = Onetime::Customer.find_by_email(email)
      expect(renewed).not_to be_nil
      expect(renewed.objid).not_to eq(first.objid)
      expect(renewed.verified?).to be(false)
      expect(renewed.unverified_expiration_at).not_to be_nil
      expect(@deliveries).to eq([{ template: :welcome, email: email }] * 2)
      new_secret = renewed.reset_secret.value
      expect(new_secret).not_to be_nil
      expect(new_secret).not_to eq(old_secret)

      follow_link(new_secret)

      renewed.refresh!
      expect(renewed.verified?).to be(true)
      expect(renewed.unverified_expiration_at).to be_nil
    end

    # The removal reads the verified flag, then deletes the workspace and
    # revokes sessions before it deletes the record. The owner can follow
    # the link in between (review finding G04-V1-1), so the stored flag is
    # read again before each of those steps.
    it 'keeps an account whose link is followed while the removal is under way' do
      email = unique_email('verified-mid-removal')
      @created_emails << email

      expect_signup_success(post_signup(email), 'Initial signup')
      customer = Onetime::Customer.find_by_email(email)
      secret   = customer.reset_secret.value
      expect(secret).not_to be_nil

      allow(Onetime::Operations::Sessions::RevokeAllForCustomer).to receive(:new).and_wrap_original do |original, **options|
        follow_link(secret)
        original.call(**options)
      end

      expect(expire(customer)).to include(status: :verified)

      kept = Onetime::Customer.find_by_email(email)
      expect(kept).not_to be_nil
      expect(kept.objid).to eq(customer.objid)
      expect(kept.verified?).to be(true)
      expect(kept.closing?).to be(false)
      expect(kept.unverified_expiration_at).to be_nil
    end

    # The record is the whole account here, so the last read of the flag and
    # the deletion have to be one step (review finding G04-V1-4). The closure
    # marker is written after the last separate read.
    it 'keeps an account whose link is followed after the last check before the deletion', :aggregate_failures do
      email = unique_email('verified-last-moment')
      @created_emails << email

      expect_signup_success(post_signup(email), 'Initial signup')
      customer = Onetime::Customer.find_by_email(email)
      secret   = customer.reset_secret.value

      allow_any_instance_of(Onetime::Customer).to receive(:mark_closure_started!) # rubocop:disable RSpec/AnyInstance
        .and_wrap_original do |original, *args, **options|
          follow_link(secret)
          original.call(*args, **options)
        end

      expect(expire(customer)).to include(status: :verified)

      kept = Onetime::Customer.find_by_email(email)
      expect(kept&.objid).to eq(customer.objid)
      expect(kept&.verified?).to be(true)
      expect(Onetime::Customer.find_by_extid(customer.extid)&.objid).to eq(customer.objid)
      expect(kept&.closing?).to be(false)
      expect(customer.unverified_expiration_at).to be_nil
    end
  end

  # ---------------------------------------------------------------------------
  # Autoverify on: the SPA follows next_action to /signin instead of
  # /check-email, so 'sign_in' must be both true (the account is verified and
  # no email goes out) and the same for a new and an existing login. The
  # config is swapped in-process and restored after each example, the same
  # way spec/integration/simple/create_account_rate_limit_spec.rb does it.
  # ---------------------------------------------------------------------------
  context 'with autoverify on' do
    before do
      @saved_conf = YAML.load(YAML.dump(OT.conf))
      new_conf    = YAML.load(YAML.dump(OT.conf))

      new_conf['site']['authentication']['autoverify'] = true
      OT.send(:conf=, new_conf)
    end

    after do
      OT.send(:conf=, @saved_conf) if @saved_conf
    end

    it 'answers next_action sign_in for a new and an existing login alike' do
      email = unique_email('autoverify')
      @created_emails << email

      first = post_signup(email)
      expect_signup_success(first, 'Initial signup', next_action: 'sign_in')

      cust = Onetime::Customer.find_by_email(email)
      expect(cust).not_to be_nil
      expect(cust.verified?).to be(true)
      expect(@deliveries).to be_empty

      second = post_signup(email)
      expect_signup_success(second, 'Duplicate signup for the autoverified account', next_action: 'sign_in')
      expect(second.body).to eq(first.body),
        'new and existing logins must return identical bodies'
    end
  end
end
