# apps/web/auth/spec/integration/full/sso_link_confirm_mailbox_proof_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration (full mode)
# =============================================================================
#
# Issue: #3840 Phase 4 — MAILBOX-PROOF linking for PASSWORDLESS SSO accounts.
#        An UNAUTHENTICATED SSO sign-in whose IdP email matches an EXISTING
#        PASSWORDLESS account on the PLATFORM surface can no longer be helped by
#        Phase 3's password interstitial (there is no password to challenge).
#        Phase 4 instead mints a single-use Onetime::SsoLinkVerification, EMAILS
#        the token to the account's ON-FILE address, and redirects the browser
#        TOKEN-LESSLY to /signin?auth_notice=link_verification_sent. Clicking the
#        emailed link opens the SPA confirm page, which:
#          GET  /auth/sso-link-confirm/:token -> { provider, email } (display only,
#               NEVER consumes)
#          POST /auth/sso-link-confirm { token } -> atomic single-use consume ->
#               re-verify ownership + watermark -> MFA gate ->
#               Auth::Operations::BindSsoIdentity -> rodauth.login('sso_link_confirm')
#
#        INVARIANT: email may LOCATE an account; only a demonstrated credential may
#        BIND. Here the credential is MAILBOX CONTROL — the token travels ONLY via
#        the emailed link, NEVER in the callback redirect, so completing an SSO
#        round-trip that merely asserts the victim's email discloses nothing that
#        lets a caller self-consume the token.
#
# WHAT IT LOCKS IN (production code, ALL uncommitted working-tree at time of
#   writing — see the concurrent-writer note in the run report):
#     config/hooks/omniauth.rb (the `elsif platform_surface` mailbox branch),
#     routes/sso_link_confirm.rb, operations/confirm_sso_link.rb,
#     operations/bind_sso_identity.rb, models/sso_link_verification.rb.
#
#   1. passwordless PLATFORM callback -> TOKEN-LESS link_verification_sent redirect
#      AND an email enqueued to the on-file address; GET display is non-consuming;
#      POST binds (provider,issuer,uid), logs in (after_login), fires
#      :sso_link_verification_confirmed.
#   2. GET is non-consuming: GET twice, POST still succeeds.
#   3. single-use: second POST -> 401 link_expired.
#   4. TTL/expiry: gone token -> GET 404 / POST 401 link_expired.
#   5. same browser session: GET and POST from any other session -> 409
#      link_other_browser, nothing bound, nobody signed in, token kept.
#   6. conflict: (provider,issuer,uid) owned by ANOTHER account -> 409 link_conflict,
#      no rebind.
#   7. watermark invalidation: a credential change after issuance -> 409
#      link_invalidated.
#   8. refusal fail-closed: tenant surface, a delivery failure, OR an unresolvable
#      Customer -> account_exists_link_required and NO usable token remains.
#      "Delivery failure" covers the NON-RAISING shapes too — the mail layer
#      dispatching nothing, a suppressed recipient, EMAILER_MODE=disabled — because
#      each of those returns normally and would otherwise be reported as "sent".
#      "Unresolvable Customer" is the issuance/confirm SYMMETRY case: confirm rejects
#      that state (:unreadable -> 409), so issuing would mail a permanently
#      unredeemable link.
#   9. rate limiting: a locked client (per-IP subject on the canonical
#      LoginRateLimiter) -> 429 confirm_rate_limited BEFORE the token is consumed;
#      a lone guessed token stays a plain 401.
#  10. MFA-deferred: pending second factor -> mfa_required, identity NOT bound
#      (PENDING — needs an AUTH_MFA_ENABLED boot; see the example).
#
# REQUIREMENTS:
# - Valkey running on port 2163: pnpm run test:database:start
# - AUTHENTICATION_MODE=full, AUTH_DATABASE_URL (SQLite in-memory; rake sets it)
#
# RUN:
#   RACK_ENV=test AUTHENTICATION_MODE=full AUTH_DATABASE_URL=sqlite::memory: \
#     ORGS_SSO_ENABLED=true LANG=en_US.UTF-8 \
#     bundle exec rspec \
#     apps/web/auth/spec/integration/full/sso_link_confirm_mailbox_proof_spec.rb \
#     --tag '~postgres_database'
# =============================================================================

require_relative '../../spec_helper'
require_relative '../../support/oauth_flow_helper'
require_relative '../../support/sso_link_flow_helper'

RSpec.describe 'SSO mailbox-proof link confirm (#3840 Phase 4)', type: :integration do
  include Rack::Test::Methods
  include SsoLinkFlowHelper

  before(:all) do
    require 'onetime'
    require 'onetime/application/registry'
    require 'onetime/auth_config'
    # The delivery examples stub Onetime::Mail / Mailer directly; the hook only
    # requires the mail stack lazily, so make sure the constants exist first.
    require 'onetime/mail'

    Onetime.auth_config.reload! if Onetime.respond_to?(:auth_config) && Onetime.auth_config.respond_to?(:reload!)
    Onetime::Application::Registry.reset! if Onetime::Application::Registry.respond_to?(:reset!)

    Onetime.boot!(:test, force: true)

    Onetime::Application::Registry.prepare_application_registry

    mounts = Onetime::Application::Registry.mount_mappings.keys
    raise "Auth app not mounted post-boot: #{mounts.inspect}" unless mounts.any? { |m| m.include?('/auth') }
  end

  # Registered custom-domain hosts must classify :custom, which only happens
  # with the domains axis ON and a PARSEABLE canonical host installed. Both
  # used to be inherited from the ambient DOMAINS_ENABLED of whatever shell
  # ran the suite; declaring it here makes the file green in either.
  #
  # Declared AFTER the forced reboot above on purpose: `boot!(:test, force: true)`
  # reloads OT.conf and rebuilds Onetime::Runtime.features, which is exactly
  # what this context overrides.
  include_context 'domains enabled'

  let(:identities) { auth_db[:account_identities] }

  # ==========================================================================
  # Helpers (mirror omniauth_signin_interstitial_spec.rb / omniauth_connect_link_spec.rb)
  # ==========================================================================

  # Seed a VERIFIED account WITHOUT a password (a PASSWORDLESS / SSO-only account —
  # the Phase 4 subject). Also seeds the paired Customer so the watermark probe
  # (Customer#last_password_update, via load_by_extid_or_email) resolves.
  def seed_passwordless_account(email)
    normalized = OT::Utils.normalize_email(email)
    customer   = Onetime::Customer.new(email: normalized)
    customer.save
    auth_db[:accounts].insert(
      email: normalized,
      status_id: AuthTestConstants::STATUS_VERIFIED,
      external_id: customer.extid,
    )
  end

  # Seed a VERIFIED PASSWORDLESS account whose paired Customer CANNOT be resolved:
  # the row carries an external_id no Customer holds, and no Customer exists at the
  # address either — so Customer.load_by_extid_or_email (the identifier logic BOTH
  # the issuance hook and ConfirmSsoLink#watermark_state use) returns nil.
  #
  # This is the terminal state of the field case the issuance gate exists for: in
  # production `accounts.email` is citext (case-insensitive compare, case-PRESERVING
  # storage) while the Customer email index is a case-SENSITIVE Redis hash, so a
  # legacy mixed-case row that migrations/007_normalize_customer_emails.rb skipped
  # probes the index and misses. That exact shape cannot be staged in this harness
  # (SQLite compares TEXT case-sensitively, so the account itself would not be
  # located), and a dangling external_id reaches the same nil through the same call —
  # which is all the gate keys on.
  def seed_account_without_customer(email)
    auth_db[:accounts].insert(
      email: OT::Utils.normalize_email(email),
      status_id: AuthTestConstants::STATUS_VERIFIED,
      external_id: "cust-missing-#{SecureRandom.hex(8)}",
    )
  end

  # setup_mock_auth/teardown_mock_auth (support/omniauth_test_helper.rb) and
  # clear_body_headers/fetch_csrf_token (support/auth_request_helper.rb) are
  # shared.
  #
  # The verification answers only in the session it was minted for, so
  # mint_verification mints it for the current test browser.

  # Stub the templated publisher and CAPTURE every enqueue_email call. Returns the
  # capture buffer. Returning true means the message was QUEUED — the only outcome
  # the hook accepts as "delivered" without delivering inline itself — so the flow
  # takes the link_verification_sent redirect. (Unstubbed, the hook would render +
  # deliver a real email in this harness; deterministic capture is cleaner and is
  # how reset_password_request_enumeration_spec.rb isolates delivery.)
  def capture_link_emails
    captured = []
    allow(Onetime::Jobs::Publisher).to receive(:enqueue_email) do |template, data, **opts|
      captured << { template: template, data: data, opts: opts }
      true
    end
    captured
  end

  # The token is delivered ONLY through the emailed confirm_url (never the redirect),
  # so extract it from the captured email payload — mirroring what the user's inbox
  # would receive.
  def token_from_confirm_url(url)
    url.to_s.split('/sso-link-confirm/').last.to_s.split(/[?#]/).first
  end

  # Advance the account's credential watermark the way a password set/reset/change
  # would (UpdatePasswordMetadata stamps Customer#last_password_update). The op's
  # watermark_advanced? re-reads exactly this value.
  def advance_password_watermark(email, to: Time.now.to_i)
    cust = Onetime::Customer.find_by_email(OT::Utils.normalize_email(email))
    cust.last_password_update = to
    cust.save
    cust
  end

  # Trust off -> an existing account reaches the H-3 / mint branch rather than being
  # auto-linked by email. Platform fallback on -> a non-tenant callback stays on the
  # platform surface.
  before do
    enable_platform_fallback
    allow(Onetime.auth_config).to receive(:trust_email_for_linking?).and_return(false)
  end

  # ==========================================================================
  # (1) HAPPY PATH — full round trip through the REAL callback + REAL DB.
  # ==========================================================================

  describe 'happy path (passwordless platform account)' do
    it 'emails a token-less redirect, GET displays without consuming, POST binds and logs in' do
      email      = "mp-ok-#{SecureRandom.hex(6)}@company.example.com"
      uid        = "sub-#{SecureRandom.hex(8)}"
      account_id = seed_passwordless_account(email)
      normalized = OT::Utils.normalize_email(email)

      captured = capture_link_emails
      allow(Auth::Logging).to receive(:log_auth_event).and_call_original

      begin
        # -- Issuance ---------------------------------------------------------
        response = sso_callback(email: email, uid: uid)
        skip 'OmniAuth route not registered (OIDC discovery not available at boot)' if response.status == 404

        expect(response.status).to eq(302)
        # TOKEN-LESS informational redirect (the mailbox-proof property).
        expect(response.location.to_s).to include('/signin?auth_notice=link_verification_sent'),
          "Passwordless platform account must divert to the mailbox notice. Location: #{response.location.inspect}"
        expect(response.location.to_s).not_to include('account_exists_link_required')

        # Exactly one link email, to the ON-FILE address, carrying the token in the
        # confirm_url (and NOWHERE in the redirect).
        expect(captured.size).to eq(1), "Expected one link email, got: #{captured.inspect}"
        mail = captured.first
        expect(mail[:template]).to eq(:sso_link_verification)
        # :none, NOT :sync — the hook refuses a fallback whose outcome it cannot
        # read (Publisher discards the sync delivery's boolean), so a `true` here
        # can only mean genuinely QUEUED. It delivers inline itself otherwise.
        expect(mail[:opts][:fallback]).to eq(:none)
        expect(mail[:data][:email_address]).to eq(normalized)
        expect(mail[:data][:provider].to_s).to eq('oidc')

        token = token_from_confirm_url(mail[:data][:confirm_url])
        expect(token).not_to be_empty
        expect(response.location.to_s).not_to include(token),
          'The token must NEVER ride the callback redirect — only the email.'

        expect(Auth::Logging).to have_received(:log_auth_event)
          .with(:sso_link_verification_issued, hash_including(provider: 'oidc', account_id: account_id))

        # -- GET display (non-consuming) -------------------------------------
        ctx = get_confirm(token)
        expect(ctx.status).to eq(200)
        body = JSON.parse(ctx.body)
        expect(body['provider']).to eq('oidc')
        expect(body['email']).to eq(normalized)
        # Never surface the account id, uid, issuer, session digest, or watermark.
        %w[account_id uid issuer sid session_digest password_watermark].each do |leak|
          expect(body).not_to have_key(leak)
        end

        # -- POST confirm -> bind + login ------------------------------------
        result = post_confirm(token: token)
        expect(result.status).to eq(200),
          "Expected a Rodauth login response, got #{result.status}: #{result.body}"
        expect(JSON.parse(result.body)).to have_key('success')

        # The bind: exactly one (provider, uid) row, on the located account.
        rows = identities.where(provider: 'oidc', uid: uid).all
        expect(rows.size).to eq(1), "Expected one bound row, got #{rows.inspect}"
        expect(rows.first[:account_id]).to eq(account_id)
        expect(rows.first[:issuer]).not_to be_nil

        # after_login ran: a 200 { success } is only THROWN by rodauth.login, which
        # runs login_session + after_login (Redis session blob via SyncSession,
        # active_sessions) before emitting login_response. Corroborate with the
        # confirmed audit and the consumed single-use token. (The op logs the token's
        # STRING account_id here, vs the hook's Integer one on :issued — an incidental
        # type difference, so match on provider only.)
        expect(Auth::Logging).to have_received(:log_auth_event)
          .with(:sso_link_verification_confirmed, hash_including(provider: 'oidc'))
        expect(Onetime::SsoLinkVerification.load(token)).to be_nil
      ensure
        teardown_mock_auth
      end
    end
  end

  # ==========================================================================
  # (2) GET IS NON-CONSUMING — GET twice, POST still succeeds.
  # ==========================================================================

  describe 'GET /auth/sso-link-confirm/:token is non-consuming' do
    it 'returns the display context on repeated GETs and leaves the token usable for POST' do
      email      = "mp-get-#{SecureRandom.hex(6)}@company.example.com"
      uid        = "sub-#{SecureRandom.hex(8)}"
      account_id = seed_passwordless_account(email)

      verification = mint_verification(email: email, uid: uid, account_id: account_id)

      2.times do
        ctx = get_confirm(verification.token)
        expect(ctx.status).to eq(200)
        expect(JSON.parse(ctx.body)['email']).to eq(OT::Utils.normalize_email(email))
      end

      # The token survived both GETs — the POST still consumes + binds.
      result = post_confirm(token: verification.token)
      expect(result.status).to eq(200), "Expected success after non-consuming GETs, got #{result.status}: #{result.body}"
      expect(identities.where(provider: 'oidc', uid: uid).count).to eq(1)
    end
  end

  # ==========================================================================
  # (3) SINGLE-USE — second POST is refused.
  # ==========================================================================

  describe 'single-use token consumption' do
    it 'refuses a second POST reusing an already-consumed token (401 link_expired)' do
      email      = "mp-once-#{SecureRandom.hex(6)}@company.example.com"
      uid        = "sub-#{SecureRandom.hex(8)}"
      account_id = seed_passwordless_account(email)

      verification = mint_verification(email: email, uid: uid, account_id: account_id)

      first = post_confirm(token: verification.token)
      expect(first.status).to eq(200), "First confirm should succeed, got #{first.status}: #{first.body}"

      second = post_confirm(token: verification.token)
      expect(second.status).to eq(401)
      expect(JSON.parse(second.body)['error_code']).to eq('link_expired')

      # And no duplicate bind resulted from the retry.
      expect(identities.where(provider: 'oidc', uid: uid).count).to eq(1)
    end
  end

  # ==========================================================================
  # (4) TTL / EXPIRY — a gone token refuses on both verbs.
  # ==========================================================================
  #
  # Familia expiration deletes the Redis key when the TTL lapses, so simulating
  # expiry by deleting the key exercises the SAME load-nil path the real timeout
  # produces (matches how the Phase 3 spec drives "unknown token").

  describe 'expired / missing token' do
    it 'GET returns 404 link_expired and POST returns 401 link_expired' do
      email      = "mp-ttl-#{SecureRandom.hex(6)}@company.example.com"
      uid        = "sub-#{SecureRandom.hex(8)}"
      account_id = seed_passwordless_account(email)

      verification = mint_verification(email: email, uid: uid, account_id: account_id)
      verification.delete! # simulate the TTL lapse (key gone)

      ctx = get_confirm(verification.token)
      expect(ctx.status).to eq(404)
      expect(JSON.parse(ctx.body)['error_code']).to eq('link_expired')

      result = post_confirm(token: verification.token)
      expect(result.status).to eq(401)
      expect(JSON.parse(result.body)['error_code']).to eq('link_expired')

      expect(identities.where(provider: 'oidc', uid: uid).count).to eq(0)
    end
  end

  # ==========================================================================
  # (5) SAME BROWSER SESSION — any other session is refused.
  # ==========================================================================
  #
  # The mail goes to the account's owner whoever made the SSO sign-in, so the
  # mailbox does not prove the SSO identity. Only the browser that made the
  # round-trip may finish the link. Each browser is a Rack::Test session with
  # its own cookie jar (`with_session`).

  describe 'binding to the browser session that made the SSO sign-in' do
    let(:email) { "mp-bound-#{SecureRandom.hex(6)}@company.example.com" }
    let(:uid) { "sub-#{SecureRandom.hex(8)}" }

    def account_signed_in?
      clear_body_headers
      header 'Accept', 'application/json'
      get '/api/account/'
      last_response.status == 200
    end

    def expect_other_browser(result)
      expect(result.status).to eq(409), "another session was answered: #{result.status} #{result.body}"
      expect(JSON.parse(result.body)['error_code']).to eq('link_other_browser')
      expect(result.body).not_to include(email)
    end

    it 'refuses the owner in another browser, and still serves the browser that signed in', :aggregate_failures do
      account_id = seed_passwordless_account(email)
      captured   = capture_link_emails
      allow(Auth::Logging).to receive(:log_auth_event).and_call_original

      begin
        response = sso_callback(email: email, uid: uid)
        skip 'OmniAuth route not registered' if response.status == 404
        token = token_from_confirm_url(captured.first[:data][:confirm_url])

        with_session(:account_owner) do
          expect_other_browser(get_confirm(token))
          expect_other_browser(post_confirm(token: token))
          expect(account_signed_in?).to be(false)
        end

        expect(identities.where(uid: uid).count).to eq(0)
        expect(identities.where(account_id: account_id).count).to eq(0)
        expect(Auth::Logging).to have_received(:log_auth_event)
          .with(:sso_link_verification_other_session, hash_including(level: :warn, account_id: account_id.to_s))
          .twice

        expect(get_confirm(token).status).to eq(200)
        result = post_confirm(token: token)
        expect(result.status).to eq(200), "the first browser was refused: #{result.status} #{result.body}"
        expect(identities.where(provider: 'oidc', uid: uid).get(:account_id)).to eq(account_id)
      ensure
        teardown_mock_auth
      end
    end

    it 'refuses a browser that has no session' do
      token = mint_verification(email: email, uid: uid, account_id: seed_passwordless_account(email)).token

      with_session(:no_cookie) { expect_other_browser(get_confirm(token)) }
      expect(get_confirm(token).status).to eq(200)
    end

    it 'does not count attempts from another browser as guesses' do
      token = mint_verification(email: email, uid: uid, account_id: seed_passwordless_account(email)).token

      with_session(:other_browser) do
        (Onetime::Security::LoginRateLimiter::GLOBAL_MAX_ATTEMPTS + 1).times do
          expect_other_browser(post_confirm(token: token))
        end
      end
      expect(post_confirm(token: token).status).to eq(200)
    end
  end

  # ==========================================================================
  # (6) CONFLICT — the identity is already owned by a DIFFERENT account.
  # ==========================================================================
  #
  # The bind primitive verifies the pre-existing (provider, issuer, uid) row belongs
  # to the account we are confirming. A row owned by ANOTHER account is a conflict
  # (409 link_conflict), never a silent idempotent success onto someone else's
  # identity. Defence-in-depth: the mint only happens when no row exists, so this
  # models a row appearing between issuance and confirm.

  describe 'identity already owned by another account (link_conflict)' do
    it 'refuses with 409 link_conflict and binds nothing onto the confirming account' do
      email_a   = "mp-owner-a-#{SecureRandom.hex(6)}@company.example.com"
      email_b   = "mp-owner-b-#{SecureRandom.hex(6)}@company.example.com"
      uid       = "sub-#{SecureRandom.hex(8)}"
      issuer    = 'https://issuer.example.com'
      account_a = seed_passwordless_account(email_a)
      account_b = seed_passwordless_account(email_b)

      # Account B already owns this exact (provider, issuer, uid).
      identities.insert(account_id: account_b, provider: 'oidc', issuer: issuer, uid: uid)

      # The verification snapshots account A (which email_a re-locates, so the
      # ownership re-check passes and execution reaches BindSsoIdentity).
      verification = mint_verification(email: email_a, uid: uid, account_id: account_a, issuer: issuer)
      result       = post_confirm(token: verification.token)

      expect(result.status).to eq(409), "Expected link_conflict, got #{result.status}: #{result.body}"
      expect(JSON.parse(result.body)['error_code']).to eq('link_conflict')

      # Still exactly one row — owned by B — and nothing bound onto A.
      rows = identities.where(provider: 'oidc', uid: uid).all
      expect(rows.size).to eq(1)
      expect(rows.first[:account_id]).to eq(account_b)
      expect(identities.where(account_id: account_a).count).to eq(0)
    end
  end

  # ==========================================================================
  # (6b) ACCOUNT NOT OPEN — an unverified account is not linked or signed in.
  # ==========================================================================
  #
  # The confirmation signs the person in, so it asks what /auth/login asks: is
  # the account open. The status is read when the link is used, because it can
  # change after the mail was sent. account_from_login does not ask: it returns
  # unverified accounts too.

  describe 'account that is not open' do
    let(:email) { "mp-status-#{SecureRandom.hex(6)}@company.example.com" }
    let(:uid) { "sub-#{SecureRandom.hex(8)}" }
    let(:accounts) { auth_db[:accounts] }

    before { allow(Auth::Logging).to receive(:log_auth_event).and_call_original }
    after { teardown_mock_auth }

    def seed_account_with_status(status_id)
      seed_passwordless_account(email).tap { |id| accounts.where(id: id).update(status_id: status_id) }
    end

    def expect_nothing_bound_and_nobody_signed_in(account_id, status_id)
      expect(identities.where(uid: uid).count).to eq(0)
      expect(accounts.where(id: account_id).get(:status_id)).to eq(status_id)
      clear_body_headers
      header 'Accept', 'application/json'
      get '/api/account/'
      expect(last_response.status).to eq(401)
    end

    it 'refuses an unverified account the way /auth/login does, and binds nothing' do
      account_id   = seed_account_with_status(AuthTestConstants::STATUS_UNVERIFIED)
      verification = mint_verification(email: email, uid: uid, account_id: account_id)

      result = post_confirm(token: verification.token)

      expect(result.status).to eq(403), "Expected a refusal, got #{result.status}: #{result.body}"
      body = JSON.parse(result.body)
      expect(body).to include('error_code' => 'account_unverified')
      expect_nothing_bound_and_nobody_signed_in(account_id, AuthTestConstants::STATUS_UNVERIFIED)
      expect(Onetime::SsoLinkVerification.load(verification.token)).to be_nil
      expect(Auth::Logging).to have_received(:log_auth_event)
        .with(:sso_link_verification_account_unverified, hash_including(level: :warn, provider: 'oidc'))

      login = csrf_json_post('/auth/login', login: email, password: 'anything')
      expect(login.status).to eq(result.status)
      expect(JSON.parse(login.body).slice('code', 'code_scope')).to eq(body.slice('code', 'code_scope'))
      expect(body).to include('code' => 'account_unverified', 'code_scope' => 'credential')
    end

    it 'refuses an account that was un-verified after the mail was sent' do
      account_id = seed_passwordless_account(email)
      captured   = capture_link_emails
      response   = sso_callback(email: email, uid: uid)
      skip 'OmniAuth route not registered' if response.status == 404
      token      = token_from_confirm_url(captured.first[:data][:confirm_url])
      accounts.where(id: account_id).update(status_id: AuthTestConstants::STATUS_UNVERIFIED)

      result = post_confirm(token: token)

      expect(result.status).to eq(403)
      expect(JSON.parse(result.body)['error_code']).to eq('account_unverified')
      expect_nothing_bound_and_nobody_signed_in(account_id, AuthTestConstants::STATUS_UNVERIFIED)
    end

    it 'keeps link_expired for a closed account, and binds nothing' do
      account_id   = seed_account_with_status(Auth::AccountStatuses::CLOSED)
      verification = mint_verification(email: email, uid: uid, account_id: account_id)

      result = post_confirm(token: verification.token)

      expect(result.status).to eq(401)
      expect(JSON.parse(result.body)['error_code']).to eq('link_expired')
      expect_nothing_bound_and_nobody_signed_in(account_id, Auth::AccountStatuses::CLOSED)
    end

    # The link would be refused, so none is sent. The browser is told the same
    # as for a verified account: the answer must not show the status.
    it 'sends no link to an unverified account, and answers as for a verified one' do
      captured = capture_link_emails
      allow(Onetime::SsoLinkVerification).to receive(:issue).and_call_original
      seed_account_with_status(AuthTestConstants::STATUS_UNVERIFIED)

      response = sso_callback(email: email, uid: uid)
      skip 'OmniAuth route not registered' if response.status == 404
      unverified = [response.status, response.location]

      expect(captured).to be_empty
      expect(Onetime::SsoLinkVerification).not_to have_received(:issue)
      expect(Auth::Logging).to have_received(:log_auth_event)
        .with(:sso_link_verification_withheld_unverified, hash_including(provider: 'oidc'))

      other = "mp-status-ok-#{SecureRandom.hex(6)}@company.example.com"
      seed_passwordless_account(other)
      clear_cookies
      response = sso_callback(email: other, uid: "sub-#{SecureRandom.hex(8)}")
      expect(captured.size).to eq(1)
      expect(unverified).to eq([response.status, response.location])
    end

    # Where no mail can be sent, a verified account is refused at once.
    it 'refuses an unverified account like a verified one when mail delivery is disabled' do
      allow(Onetime::Mail::Mailer).to receive(:determine_provider).and_return('disabled')
      seed_account_with_status(AuthTestConstants::STATUS_UNVERIFIED)

      response = sso_callback(email: email, uid: uid)
      skip 'OmniAuth route not registered' if response.status == 404

      expect(response.status).to eq(302)
      expect(response.location.to_s).to include('/signin?auth_error=account_exists_link_required')
    end
  end

  # ==========================================================================
  # (7) WATERMARK INVALIDATION — a credential change voids the token.
  # ==========================================================================
  #
  # The token snapshots Customer#last_password_update at issuance. Any credential
  # change (password set/reset/change stamps the watermark via UpdatePasswordMetadata)
  # between issuance and confirm must invalidate it (409 link_invalidated).

  describe 'credential-change invalidation (link_invalidated)' do
    it 'refuses with 409 link_invalidated when the password watermark advanced after issuance' do
      email      = "mp-wm-#{SecureRandom.hex(6)}@company.example.com"
      uid        = "sub-#{SecureRandom.hex(8)}"
      account_id = seed_passwordless_account(email)

      # Snapshot watermark == 0 (freshly seeded passwordless customer), then advance
      # it AFTER issuance — modelling a credential change during the email round-trip.
      verification = mint_verification(email: email, uid: uid, account_id: account_id, password_watermark: 0)
      advance_password_watermark(email, to: Time.now.to_i)

      result = post_confirm(token: verification.token)

      expect(result.status).to eq(409), "Expected link_invalidated, got #{result.status}: #{result.body}"
      expect(JSON.parse(result.body)['error_code']).to eq('link_invalidated')

      # Nothing bound; and the single-use token was consumed up front (no oracle).
      expect(identities.where(provider: 'oidc', uid: uid).count).to eq(0)
      expect(Onetime::SsoLinkVerification.load(verification.token)).to be_nil
    end
  end

  # ==========================================================================
  # (8) REFUSAL FAIL-CLOSED — no usable token when linking cannot proceed.
  # ==========================================================================

  describe 'refusal is fail-closed' do
    # Drive the passwordless platform callback under a delivery condition that must
    # NOT be reported as "sent", and assert the whole fail-closed contract: the H-3
    # refusal, NO link_verification_sent notice, no :issued audit, an audited send
    # failure, and NO live token left behind. The block installs the condition (the
    # normalized on-file address is yielded for per-address stubs) AFTER the account
    # is seeded but BEFORE the callback runs.
    def expect_fail_closed_delivery(label)
      email      = "mp-#{label}-#{SecureRandom.hex(6)}@company.example.com"
      uid        = "sub-#{SecureRandom.hex(8)}"
      normalized = OT::Utils.normalize_email(email)
      seed_passwordless_account(email)

      allow(Auth::Logging).to receive(:log_auth_event).and_call_original

      # Capture the exact token that was minted so we can prove it no longer resolves.
      minted = nil
      allow(Onetime::SsoLinkVerification).to receive(:issue).and_wrap_original do |orig, **kw|
        minted = orig.call(**kw)
        minted
      end

      yield normalized

      begin
        response = sso_callback(email: email, uid: uid)
        skip 'OmniAuth route not registered' if response.status == 404

        expect(response.status).to eq(302)
        expect(response.location.to_s).to include('/signin?auth_error=account_exists_link_required'),
          "Undelivered mail must fall through to the H-3 refusal. Location: #{response.location.inspect}"
        expect(response.location.to_s).not_to include('link_verification_sent')

        # The send failure was audited, the "check your inbox" audit was NOT, and the
        # just-minted token was deleted.
        expect(Auth::Logging).to have_received(:log_auth_event)
          .with(:sso_link_verification_send_FAILED, hash_including(provider: 'oidc'))
        expect(Auth::Logging).not_to have_received(:log_auth_event)
          .with(:sso_link_verification_issued, anything)
        expect(minted).not_to be_nil
        expect(Onetime::SsoLinkVerification.load(minted.token)).to be_nil,
          'An undelivered link must not leave a live, un-notified token behind.'
      ensure
        teardown_mock_auth
      end
    end

    # -- (8a) delivery RAISES --------------------------------------------------
    #
    # If the link email cannot be delivered, the just-issued token is consumed and
    # the callback falls through to the UNCHANGED H-3 refusal — never leaving a live
    # token whose recipient inbox got no mail.
    it 'consumes the token and keeps the H-3 refusal when email delivery raises' do
      expect_fail_closed_delivery('fail') do
        allow(Onetime::Jobs::Publisher).to receive(:enqueue_email).and_raise(StandardError.new('smtp unreachable'))
      end
    end

    # -- (8b) delivery RETURNS without sending ---------------------------------
    #
    # The dangerous shape: nothing raises. Publisher reports "not queued" (jobs
    # disabled / RabbitMQ down) and the inline delivery returns nil because the mail
    # layer dispatched nothing (Delivery::Base#deliver returns nil for a suppressed
    # recipient, Delivery::Disabled always does). A returned nil is NOT a send, so it
    # must fail closed exactly like the raise — this is what the pre-fix code got
    # wrong, unconditionally claiming success from a normal return.
    it 'consumes the token and refuses when the mail layer returns without dispatching anything' do
      expect_fail_closed_delivery('nodispatch') do
        allow(Onetime::Jobs::Publisher).to receive(:enqueue_email).and_return(false)
        allow(Onetime::Mail).to receive(:deliver).and_return(nil)
      end
    end

    # -- (8c) suppressed recipient ---------------------------------------------
    #
    # A suppressed address is skipped silently by every send — including the QUEUED
    # one, which could never report back to the callback. Probed up front, so nothing
    # is queued and the user is never told to check an inbox that gets nothing.
    it 'refuses without queuing anything when the on-file address is suppressed' do
      expect_fail_closed_delivery('suppressed') do |normalized|
        allow(Onetime::EmailSuppression).to receive(:suppressed?).and_call_original
        allow(Onetime::EmailSuppression).to receive(:suppressed?).with(normalized).and_return(true)
        # Would have claimed success had the hook queued it anyway.
        allow(Onetime::Jobs::Publisher).to receive(:enqueue_email).and_return(true)
      end

      expect(Onetime::Jobs::Publisher).not_to have_received(:enqueue_email)
    end

    # -- (8d) delivery disabled install-wide -----------------------------------
    #
    # EMAILER_MODE=disabled/none makes every delivery a silent no-op
    # (Delivery::Disabled), on the queued path too. Mailbox proof is impossible on
    # such an install, so the branch must refuse rather than mint a token nobody can
    # ever receive.
    it 'refuses without queuing anything when email delivery is disabled install-wide' do
      expect_fail_closed_delivery('disabled') do
        allow(Onetime::Mail::Mailer).to receive(:determine_provider).and_return('disabled')
        allow(Onetime::Jobs::Publisher).to receive(:enqueue_email).and_return(true)
      end

      expect(Onetime::Jobs::Publisher).not_to have_received(:enqueue_email)
    end

    # -- demo mail policy ------------------------------------------------------
    #
    # In demo mode mail goes only to listed domains. The delivery check refuses the
    # message in the worker, which skips it, so the callback had already told the user
    # to check an inbox that gets nothing (review finding G12-V1-4).
    describe 'demo mail policy' do
      def allow_mail_domains(domains)
        allow(Onetime).to receive(:demo_mode).and_return(
          Onetime::DemoMode.from_env('DEMO_MODE' => 'true', 'MAIL_ALLOWED_DOMAINS' => domains),
        )
      end

      it 'refuses without queuing anything when the on-file address is not on a listed domain' do
        expect_fail_closed_delivery('demo') do
          allow_mail_domains('demo.example.com')
          allow(Onetime::Jobs::Publisher).to receive(:enqueue_email).and_return(true)
        end

        expect(Onetime::Jobs::Publisher).not_to have_received(:enqueue_email)
      end

      it 'still queues the link for an address on a listed domain' do
        email = "mp-demo-ok-#{SecureRandom.hex(6)}@company.example.com"
        seed_passwordless_account(email)
        allow_mail_domains('company.example.com')
        captured = capture_link_emails

        begin
          response = sso_callback(email: email, uid: "sub-#{SecureRandom.hex(8)}")
          skip 'OmniAuth route not registered' if response.status == 404

          expect(response.location.to_s).to include('/signin?auth_notice=link_verification_sent')
          expect(captured.map { |mail| mail[:data][:email_address] }).to eq([OT::Utils.normalize_email(email)])
        ensure
          teardown_mock_auth
        end
      end
    end

    # -- (8e) tenant surface --------------------------------------------------
    #
    # A passwordless account reached via a TENANT callback must NEVER be offered
    # mailbox linking: a tenant admin controls their IdP and could otherwise trigger
    # link emails to arbitrary platform addresses. The `elsif platform_surface` guard
    # makes tenant callbacks fall through to the H-3 refusal — no verification minted,
    # no email, no :sso_link_verification_issued.
    describe 'tenant-surface callback (surface isolation)', :oauth_flow do
      include OAuthFlowHelper

      it 'refuses (H-3) and mints NO verification on the tenant surface' do
        run_id = "mp-tenant-#{SecureRandom.hex(4)}"
        host   = "secrets-#{run_id}.tenant.example.com"
        email  = "victim-#{run_id}@company.example.com"
        uid    = "sub-#{SecureRandom.hex(8)}"

        seed_passwordless_account(email)
        setup_oauth_test_domain(host)

        allow(Auth::Logging).to receive(:log_auth_event).and_call_original
        allow(Onetime::SsoLinkVerification).to receive(:issue).and_call_original
        allow(Onetime::Jobs::Publisher).to receive(:enqueue_email).and_call_original
        setup_mock_auth(email: email, uid: uid)

        begin
          clear_body_headers
          header 'Host', host
          post '/auth/sso/oidc'
          skip "OmniAuth route not registered for #{host}" if last_response.status == 404
          expect(last_response.status).to eq(302)

          clear_body_headers
          header 'Host', host
          post '/auth/sso/oidc/callback'

          expect(last_response.status).to eq(302)
          expect(last_response.location.to_s).to include('/signin?auth_error=tenant_sso_link_unavailable'),
            "Tenant callback for a passwordless account must keep the H-3 refusal. Location: #{last_response.location.inspect}"
          expect(last_response.location.to_s).not_to include('link_verification_sent')

          # No mailbox verification path was taken on the tenant surface.
          expect(Onetime::SsoLinkVerification).not_to have_received(:issue)
          expect(Onetime::Jobs::Publisher).not_to have_received(:enqueue_email)
          expect(Auth::Logging).not_to have_received(:log_auth_event)
            .with(:sso_link_verification_issued, anything)
          expect(Auth::Logging).to have_received(:log_auth_event)
            .with(:omniauth_link_refused_existing_account, hash_including(provider: 'oidc'))
          expect(identities.where(provider: 'oidc', uid: uid).count).to eq(0)
        ensure
          teardown_mock_auth
        end
      end
    end

    # -- (8f) unresolvable Customer -------------------------------------------
    #
    # ISSUANCE/CONFIRM SYMMETRY. ConfirmSsoLink#watermark_state fails SECURE on an
    # unresolvable Customer (nil -> :unreadable -> 409 link_error), and it re-derives
    # the identifier with the SAME external_id-first logic the hook used at issuance —
    # so a Customer that does not resolve at issuance will not resolve at confirm
    # either. Minting anyway would mail a link guaranteed to 409 on EVERY click,
    # permanently: this branch is passwordless-only, so the H-3 "sign in with your
    # existing method" recovery does not exist for these accounts. The hook therefore
    # gates issuance on the same resolution and falls through to the H-3 refusal — an
    # actionable message now, rather than an unredeemable email later.
    it 'refuses (H-3) and mints NO verification when the account Customer does not resolve' do
      email = "mp-nocust-#{SecureRandom.hex(6)}@company.example.com"
      uid   = "sub-#{SecureRandom.hex(8)}"
      seed_account_without_customer(email)

      allow(Auth::Logging).to receive(:log_auth_event).and_call_original
      allow(Onetime::SsoLinkVerification).to receive(:issue).and_call_original
      allow(Onetime::Jobs::Publisher).to receive(:enqueue_email).and_call_original
      allow(Onetime::Mail).to receive(:deliver).and_call_original

      begin
        response = sso_callback(email: email, uid: uid)
        skip 'OmniAuth route not registered' if response.status == 404

        expect(response.status).to eq(302)
        expect(response.location.to_s).to include('/signin?auth_error=account_exists_link_required'),
          "An unresolvable Customer must refuse at issuance. Location: #{response.location.inspect}"
        expect(response.location.to_s).not_to include('link_verification_sent')

        # Nothing minted, nothing mailed — on either delivery path.
        expect(Onetime::SsoLinkVerification).not_to have_received(:issue)
        expect(Onetime::Jobs::Publisher).not_to have_received(:enqueue_email)
        expect(Onetime::Mail).not_to have_received(:deliver)

        # Audited as the operator-actionable data problem it is, NOT as "sent".
        expect(Auth::Logging).to have_received(:log_auth_event)
          .with(:sso_link_verification_customer_unresolved, hash_including(provider: 'oidc'))
        expect(Auth::Logging).not_to have_received(:log_auth_event)
          .with(:sso_link_verification_issued, anything)
        expect(Auth::Logging).to have_received(:log_auth_event)
          .with(:omniauth_link_refused_existing_account, hash_including(provider: 'oidc'))

        expect(identities.where(provider: 'oidc', uid: uid).count).to eq(0)
      ensure
        teardown_mock_auth
      end
    end
  end

  # ==========================================================================
  # (9) POST /auth/sso-link-confirm is rate limited (PR #3900 review)
  # ==========================================================================
  #
  # Single-use caps attempts per TOKEN, but nothing bounded how many GUESSED
  # tokens one client could probe. The route runs the canonical
  # Onetime::Security::LoginRateLimiter keyed per CLIENT IP — the subject is
  # "sso-link-confirm:{ip}" on the limiter's GLOBAL tier, because a guessed
  # token resolves to no record and therefore carries no email to key on (the
  # interstitial's email+IP keying needs the challenge to resolve first).
  # A per-client key also cannot be poisoned into a cross-user lockout the way
  # a shared bucket could.

  describe 'POST /auth/sso-link-confirm rate limiting' do
    let(:rl_limiter) { Object.new.extend(Onetime::Security::LoginRateLimiter) }
    let(:rl_redis)   { Onetime::Customer.dbclient }

    # Clear every throttle key for this endpoint so the discovery below (and any
    # later example) starts from a clean slate.
    def clear_confirm_throttle_keys
      stale = rl_redis.keys('login:attempts:sso-link-confirm:*') +
              rl_redis.keys('login:locked:sso-link-confirm:*')
      rl_redis.del(*stale) unless stale.empty?
    end

    before { clear_confirm_throttle_keys }
    after  { clear_confirm_throttle_keys }

    it 'refuses with 429 confirm_rate_limited once the client is locked; a lone guess is a plain 401' do
      email      = "mp-rl-#{SecureRandom.hex(6)}@company.example.com"
      uid        = "sub-#{SecureRandom.hex(8)}"
      account_id = seed_passwordless_account(email)

      # A lone guessed token is a normal 401 — the limiter does NOT trip on the
      # first try (it records it toward the per-client counter).
      result = post_confirm(token: "guess-#{SecureRandom.hex(16)}")
      expect(result.status).to eq(401)
      expect(JSON.parse(result.body)['error_code']).to eq('link_expired')

      # DISCOVER the subject the route derived rather than assuming the client
      # IP: Otto's IPPrivacyMiddleware rewrites REMOTE_ADDR to a privacy-masked
      # address before the route reads request.ip, so a pinned REMOTE_ADDR is
      # NOT the key the route records under. The guess above must have recorded
      # exactly one per-client attempts key — which doubles as end-to-end proof
      # that unresolvable tokens are counted.
      keys = rl_redis.keys('login:attempts:sso-link-confirm:*')
      expect(keys.size).to eq(1),
        "Expected the guessed token to record one per-client attempts key, got #{keys.inspect}"
      subject_key = keys.first.delete_prefix('login:attempts:')

      # Lock the client's subject via the canonical limiter (no bespoke keys),
      # then a POST with a REAL token is refused BEFORE the op consumes it.
      Onetime::Security::LoginRateLimiter::GLOBAL_MAX_ATTEMPTS.times do
        rl_limiter.record_failed_login_attempt!(subject_key, nil)
      end

      verification = mint_verification(email: email, uid: uid, account_id: account_id)
      result       = post_confirm(token: verification.token)

      expect(result.status).to eq(429),
        "A locked client must be throttled, got #{result.status}: #{result.body}"
      body = JSON.parse(result.body)
      expect(body['error_code']).to eq('confirm_rate_limited')
      expect(body['retry_after']).to be_a(Integer)

      # Throttled BEFORE consumption: the single-use token survives, nothing bound.
      expect(Onetime::SsoLinkVerification.load(verification.token)).not_to be_nil
      expect(identities.where(provider: 'oidc', uid: uid).count).to eq(0)
    end
  end

  # ==========================================================================
  # (10) MFA-DEFERRED bind (covered in the AUTH_MFA_ENABLED lane).
  # ==========================================================================
  #
  # When the located account has a pending second factor the identity bind must be
  # DEFERRED (binding an MFA-exempt SSO path before 2FA would attach an MFA-bypassing
  # login): the op returns second_factor_pending, the route logs the user in via
  # rodauth.login('sso_link_confirm') which THROWS the SAME mfa_required body
  # POST /auth/login emits, and the (provider,issuer,uid) row stays UNLINKED this
  # round — but the authorized bind tuple is STASHED inside the login block
  # (DeferredSsoBind.defer, #3858) and COMPLETED by after_two_factor_authentication
  # once the OTP succeeds (#3877), exactly like the password interstitial. Without
  # that stash an MFA passwordless account would re-hit this flow on every SSO
  # sign-in and never link.
  #
  # Exercising this end-to-end needs the OTP feature loaded (AUTH_MFA_ENABLED) so
  # rodauth.respond_to?(:otp_auth_route) is true and after_login emits mfa_required.
  # THIS shared harness boots ONCE (before(:all)) with MFA disabled and cannot
  # toggle the Rodauth feature set per-example (Auth::Config is one-shot —
  # auth-config-one-shot.md), so the coverage lives elsewhere:
  #   - END-TO-END: integration/full_mfa/sso_link_confirm_mailbox_proof_mfa_spec.rb
  #     runs in its OWN process with AUTH_MFA_ENABLED=true via the full-mfa lane
  #     and locks
  #     in the full sequence — mfa_required + token consumed + NO row at the
  #     confirm step, then the bound row after the second factor (OTP AND recovery
  #     code) succeeds.
  #   - MECHANICS: spec/operations/deferred_sso_bind_spec.rb (session contract,
  #     single-use, account-bound, conflict passthrough).
  # No pending example here: the gap this placeholder kept visible is closed.
end
