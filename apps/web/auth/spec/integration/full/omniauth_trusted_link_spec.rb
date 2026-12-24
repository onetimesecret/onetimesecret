# apps/web/auth/spec/integration/full/omniauth_trusted_link_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Integration (full mode)
# =============================================================================
#
# Issue: #3836 / #3840 Phase 1 — opt-in, per-provider, boot-guarded
#        "trusted IdP email-linking" escape hatch.
#
# WHY THIS FILE EXISTS (PR #3844 review gap #2729 / S4):
#   The decision-boundary examples in
#   apps/web/auth/spec/config/hooks/omniauth_spec.rb are a REIMPLEMENTATION of
#   the gate order in _account_from_omniauth — they do NOT drive the production
#   hook, so a refactor of hooks/omniauth.rb could silently break the trusted
#   auto-link path without failing a test. This file closes that gap by driving
#   the REAL Rodauth omniauth callback through the Rack stack and asserting the
#   persisted side effects (the account_identities row, the redirect, the audit
#   event) that only the production machinery produces.
#
# WHAT IT LOCKS IN (production code: apps/web/auth/config/hooks/omniauth.rb):
#   1. PLATFORM path + trust flag ON + existing account located by email
#        -> account_from_omniauth returns the existing account, rodauth-omniauth
#           persists the (provider, uid) account_identities row bound to that
#           account (the auto-link), and the :omniauth_email_linked_trusted_provider
#           warn audit event fires. No refusal redirect.
#   2. PLATFORM path + trust flag OFF (H-3 refusal, unchanged)
#        -> redirect to /signin?auth_error=account_exists_link_required, NO
#           identity row created, :omniauth_link_refused_existing_account fires.
#   3. TENANT path (session[:validated_omniauth_domain_id] present) + trust ON
#        -> STILL refuses; the trust flag must never affect the multi-tenant
#           surface. Redirect to tenant_sso_link_unavailable, no row created.
#   4. PLATFORM path + trust flag ON + the IdP's email_verified claim (#4688,
#      RISK-2026-08-14-M01)
#        -> an explicit false, or a claim that could not be read, skips the
#           auto-link (no row, :omniauth_trusted_link_held fires); an explicit
#           true or an absent claim still links as in scenario 1.
#   5. A Customer record for the address and NO accounts row
#        -> the same rule as an account with a row: refused on the tenant
#           surface always, and on the platform unless scenario 4 would link.
#           Nothing is created, :omniauth_blocked_customer_without_account fires.
#
# HOW IT DIFFERS FROM omniauth_spec.rb: that file asserts the *decision* in
# isolation (pure logic); this file asserts the *effects* end-to-end through
# the gem's _handle_omniauth_callback. Both are kept — the unit boundary is
# fast and exhaustive on casing/edge inputs; this integration layer is the
# regression guard for the wiring.
#
# HARNESS NOTES:
#   - trust_email_for_linking?(provider) is stubbed per-example (the flag itself
#     is owned/tested elsewhere — auth_config.rb + omniauth_spec boundary). This
#     spec is about the HOOK's behavior GIVEN the flag, not the flag's plumbing.
#   - An existing account is seeded directly into the accounts table with
#     status_id = STATUS_VERIFIED (2) so _account_from_login locates it (the
#     lookup filters status IN (unverified, verified) when verify_account is on)
#     and open_account? short-circuits the gem's verify branch. A linked Customer
#     is created so after_login's SyncSession resolves cleanly.
#   - Platform path: POST the callback directly with enable_platform_fallback
#     (validated_omniauth_domain_id stays nil). Tenant path: initiate + callback
#     from a registered custom-domain host (OAuthFlowHelper) so the tenant hook
#     sets validated_omniauth_domain_id before account_from_omniauth runs.
#
# REQUIREMENTS:
# - Valkey running on port 2163: pnpm run test:database:start
# - AUTHENTICATION_MODE=full, AUTH_DATABASE_URL (SQLite in-memory; rake sets it)
#
# RUN:
#   bundle exec rake spec:integration:full \
#     SPEC=apps/web/auth/spec/integration/full/omniauth_trusted_link_spec.rb
#
#   # Standalone (rake supplies these; set them yourself for a bare rspec run):
#   RACK_ENV=test AUTHENTICATION_MODE=full AUTH_DATABASE_URL=sqlite::memory: \
#     ORGS_SSO_ENABLED=true LANG=en_US.UTF-8 \
#     bundle exec rspec apps/web/auth/spec/integration/full/omniauth_trusted_link_spec.rb \
#     --tag '~postgres_database'
# =============================================================================

require_relative '../../spec_helper'
require_relative '../../support/oauth_flow_helper'

RSpec.describe 'OmniAuth trusted-provider email linking (#3836 Phase 1)', type: :integration do
  include Rack::Test::Methods

  before(:all) do
    # Mirror the proven boot in omniauth_domain_restriction_spec.rb: force a
    # clean reboot so provider registration runs against this suite's WebMock
    # stubs + ENV, and assert the auth app actually mounted (a silent empty
    # registry would turn every callback into a 404 → skip).
    require 'onetime'
    require 'onetime/application/registry'
    require 'onetime/auth_config'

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
  # Helpers
  # ==========================================================================

  # Force the trust flag decision for a given route without touching the
  # auth_config plumbing (owned by another agent / tested separately). Any other
  # provider falls through to the real implementation.
  def stub_trust_for(route, enabled)
    allow(Onetime.auth_config).to receive(:trust_email_for_linking?).and_call_original
    allow(Onetime.auth_config).to receive(:trust_email_for_linking?)
      .with(route).and_return(enabled)
  end

  # seed_existing_account — the pre-existing VERIFIED account (accounts row +
  # linked Customer) that _account_from_login locates by normalized email —
  # comes from support/account_seed_helper.rb.
  #
  # setup_mock_auth/teardown_mock_auth — the OmniAuth test-mode mock for a
  # successful IdP assertion of `email`/`uid` — come from
  # support/omniauth_test_helper.rb.

  # Register an OIDC mock whose email_verified claim is `claim` in both info
  # and raw_info, or omitted from both when `claim` is :absent.
  def mock_auth_with_claim(email:, uid:, claim:)
    info     = { email: email, name: 'Claim User' }
    raw_info = { sub: uid, email: email }
    unless claim == :absent
      info     = info.merge(email_verified: claim)
      raw_info = raw_info.merge(email_verified: claim)
    end

    enable_omniauth_test_mode
    OmniAuth.config.mock_auth[:oidc] = OmniAuth::AuthHash.new({
      provider: 'oidc',
      uid: uid,
      info: info,
      extra: { raw_info: raw_info },
    })
  end

  # ==========================================================================
  # Scenario 1 — PLATFORM path + trust flag ON -> auto-link
  # ==========================================================================

  # setup_mock_auth sends email_verified: true in both info and raw_info, so
  # this is also the explicit-true case for scenario 4.
  describe 'platform path, trust flag ON' do
    before { enable_platform_fallback }

    it 'links the IdP identity to the existing account and fires the trusted warn event' do
      email = "trusted-#{SecureRandom.hex(6)}@company.example.com"
      uid   = "sub-#{SecureRandom.hex(8)}"
      account_id = seed_existing_account(email)

      stub_trust_for('oidc', true)
      allow(Auth::Logging).to receive(:log_auth_event).and_call_original

      setup_mock_auth(email: email, uid: uid)
      begin
        post '/auth/sso/oidc/callback'

        if last_response.status == 404
          skip 'OmniAuth route not registered (OIDC discovery not available at boot)'
        end

        # It must NOT have taken the H-3 refusal path.
        expect(last_response.location.to_s).not_to include('account_exists_link_required'),
          "Trusted platform link should auto-link, not refuse. Location: #{last_response.location.inspect}"
        expect(last_response.status).to eq(302),
          "Expected a post-login redirect, got #{last_response.status}: #{last_response.body}"

        # The auto-link: exactly one (provider, uid) identity row, bound to the
        # pre-existing account. This row is created ONLY by the gem's
        # create_omniauth_identity, which runs ONLY because the production hook
        # returned the located account (`next existing`).
        rows = identities.where(provider: 'oidc', uid: uid).all
        expect(rows.size).to eq(1),
          "Expected exactly one linked identity row, got #{rows.size}: #{rows.inspect}"
        expect(rows.first[:account_id]).to eq(account_id),
          'Linked identity must bind to the pre-existing account (the auto-link)'

        # The distinctive warn audit event for the trusted-link branch.
        expect(Auth::Logging).to have_received(:log_auth_event)
          .with(:omniauth_email_linked_trusted_provider, hash_including(provider: 'oidc'))
        # And it must NOT have logged the refusal event.
        expect(Auth::Logging).not_to have_received(:log_auth_event)
          .with(:omniauth_link_refused_existing_account, anything)
      ensure
        teardown_mock_auth
      end
    end
  end

  # ==========================================================================
  # Scenario 2 — PLATFORM path + trust flag OFF -> no trusted-provider auto-link
  # ==========================================================================
  #
  # This test's property is the TRUST gate: with trust off, the trusted-provider
  # auto-link branch is skipped and no identity row is created. The post-skip
  # redirect is incidental — a passwordless account now takes the Phase 4 mailbox
  # path (link_verification_sent, asserted in sso_link_confirm_mailbox_proof_spec.rb)
  # rather than the old H-3 refusal — so it is not pinned here.

  describe 'platform path, trust flag OFF' do
    before { enable_platform_fallback }

    it 'refuses to auto-link and creates no identity row when trust is off' do
      email = "refuse-#{SecureRandom.hex(6)}@company.example.com"
      uid   = "sub-#{SecureRandom.hex(8)}"
      seed_existing_account(email)

      stub_trust_for('oidc', false)
      allow(Auth::Logging).to receive(:log_auth_event).and_call_original

      setup_mock_auth(email: email, uid: uid)
      begin
        post '/auth/sso/oidc/callback'

        if last_response.status == 404
          skip 'OmniAuth route not registered (OIDC discovery not available at boot)'
        end

        # A 302 redirect is issued; its target is incidental to the TRUST property
        # (a passwordless account now takes the Phase 4 mailbox path, asserted in
        # sso_link_confirm_mailbox_proof_spec.rb), so it is not pinned here.
        expect(last_response.status).to eq(302),
          "Expected a 302 redirect, got #{last_response.status}: #{last_response.body}"

        # No auto-link: the (provider, uid) row must not exist. The trusted-link
        # branch is skipped when trust is off, so the caller's IdP identity is never
        # auto-bound to the pre-existing account.
        expect(identities.where(provider: 'oidc', uid: uid).count).to eq(0),
          'Trust OFF must NOT create an account_identities row'

        # And the trusted-provider auto-link event never fires.
        expect(Auth::Logging).not_to have_received(:log_auth_event)
          .with(:omniauth_email_linked_trusted_provider, anything)
      ensure
        teardown_mock_auth
      end
    end
  end

  # ==========================================================================
  # Scenario 4 — PLATFORM path + trust flag ON + email_verified claim (#4688)
  # ==========================================================================
  #
  # The trust flag declares the IdP inside the trust boundary; it does not
  # override that same IdP saying, on this callback, that it did not verify the
  # address. An explicit false or an unreadable claim must skip the auto-link
  # and fall through to the existing-account branch, as if trust were off. Its
  # redirect target is incidental here for the same reason as scenario 2.
  # Absence of the claim is not a hold: providers that never emit it keep
  # linking.

  describe 'platform path, trust flag ON, email_verified claim' do
    before do
      enable_platform_fallback
      stub_trust_for('oidc', true)
      allow(Auth::Logging).to receive(:log_auth_event).and_call_original
    end

    after { teardown_mock_auth }

    def post_callback_or_skip
      post '/auth/sso/oidc/callback'
      return unless last_response.status == 404

      skip 'OmniAuth route not registered (OIDC discovery not available at boot)'
    end

    def expect_not_linked(uid, hold:)
      expect(last_response.status).to eq(302),
        "Expected a 302 redirect, got #{last_response.status}: #{last_response.body}"
      expect(identities.where(provider: 'oidc', uid: uid).count).to eq(0),
        'A held email_verified claim must NOT create an account_identities row'
      expect(Auth::Logging).not_to have_received(:log_auth_event)
        .with(:omniauth_email_linked_trusted_provider, anything)
      expect(Auth::Logging).to have_received(:log_auth_event)
        .with(:omniauth_trusted_link_held, hash_including(provider: 'oidc', hold: hold))
    end

    def expect_linked(uid, account_id)
      expect(last_response.status).to eq(302),
        "Expected a post-login redirect, got #{last_response.status}: #{last_response.body}"
      rows = identities.where(provider: 'oidc', uid: uid).all
      expect(rows.size).to eq(1),
        "Expected exactly one linked identity row, got #{rows.size}: #{rows.inspect}"
      expect(rows.first[:account_id]).to eq(account_id)
      expect(Auth::Logging).to have_received(:log_auth_event)
        .with(:omniauth_email_linked_trusted_provider, hash_including(provider: 'oidc'))
      expect(Auth::Logging).not_to have_received(:log_auth_event)
        .with(:omniauth_trusted_link_held, anything)
    end

    it 'does not auto-link when the IdP asserts email_verified: false' do
      email = "claim-false-#{SecureRandom.hex(6)}@company.example.com"
      uid   = "sub-#{SecureRandom.hex(8)}"
      seed_existing_account(email)

      mock_auth_with_claim(email: email, uid: uid, claim: false)
      post_callback_or_skip

      expect_not_linked(uid, hold: 'idp_unverified')
    end

    it 'does not auto-link when the IdP asserts email_verified: "false"' do
      email = "claim-false-str-#{SecureRandom.hex(6)}@company.example.com"
      uid   = "sub-#{SecureRandom.hex(8)}"
      seed_existing_account(email)

      mock_auth_with_claim(email: email, uid: uid, claim: 'false')
      post_callback_or_skip

      expect_not_linked(uid, hold: 'idp_unverified')
    end

    # A real unreadable claim needs an auth hash whose reads raise, which the
    # OmniAuth test-mode mock does not carry through the callback. The reader's
    # fail-closed rescue is covered at its own boundary in
    # omniauth_jit_verified_spec.rb; this pins the wiring for that hold value.
    it 'does not auto-link when the claim could not be read' do
      email = "claim-unreadable-#{SecureRandom.hex(6)}@company.example.com"
      uid   = "sub-#{SecureRandom.hex(8)}"
      seed_existing_account(email)

      allow(Auth::Config::Hooks::OmniAuth).to receive(:email_verification_hold)
        .and_return('claim_unreadable')

      mock_auth_with_claim(email: email, uid: uid, claim: true)
      post_callback_or_skip

      expect_not_linked(uid, hold: 'claim_unreadable')
    end

    # The GitLab confirmed_at check keys on the strategy class, so the hook
    # must pass the callback's strategy through.
    it 'passes the callback strategy to the hold check' do
      email = "claim-strategy-#{SecureRandom.hex(6)}@company.example.com"
      uid   = "sub-#{SecureRandom.hex(8)}"
      seed_existing_account(email)

      allow(Auth::Config::Hooks::OmniAuth).to receive(:email_verification_hold).and_call_original

      mock_auth_with_claim(email: email, uid: uid, claim: true)
      post_callback_or_skip

      expect(Auth::Config::Hooks::OmniAuth).to have_received(:email_verification_hold)
        .with(hash_including(strategy: kind_of(OmniAuth::Strategy)))
    end

    it 'still links when the IdP asserts email_verified: true' do
      email = "claim-true-#{SecureRandom.hex(6)}@company.example.com"
      uid   = "sub-#{SecureRandom.hex(8)}"
      account_id = seed_existing_account(email)

      mock_auth_with_claim(email: email, uid: uid, claim: true)
      post_callback_or_skip

      expect_linked(uid, account_id)
    end

    it 'still links when the IdP omits the email_verified claim' do
      email = "claim-absent-#{SecureRandom.hex(6)}@company.example.com"
      uid   = "sub-#{SecureRandom.hex(8)}"
      account_id = seed_existing_account(email)

      mock_auth_with_claim(email: email, uid: uid, claim: :absent)
      post_callback_or_skip

      expect_linked(uid, account_id)
    end

    # The provider that opened the account did not vouch for its address, and
    # nobody has proven it since. Whoever opened it need not be the person the
    # trusted provider names now, so the two are linked only after a sign-in to
    # the account.
    context 'when the address of the account was never proven' do
      let(:email) { unique_test_email('never-proven') }
      let(:first_uid) { "first-#{SecureRandom.hex(8)}" }
      let(:uid) { "sub-#{SecureRandom.hex(8)}" }
      let(:accounts) { auth_db[:accounts] }
      let(:row) { accounts.where(email: email).first }
      let(:customer) { Onetime::Customer.find_by_extid(row[:external_id]) }

      before { allow(Onetime::SsoLinkVerification).to receive(:issue).and_call_original }

      # Opens the account through a sign-in that says the address is unverified.
      def open_account
        mock_auth_with_claim(email: email, uid: first_uid, claim: false)
        header 'Host', canonical_host
        post_callback_or_skip
        clear_cookies
        expect(row[:status_id]).to eq(AuthTestConstants::STATUS_VERIFIED)
        expect(customer.verification_hold).to eq('idp_unverified')
      end

      def sign_in_through_trusted_provider
        clear_cookies
        clear_body_headers
        header 'Host', canonical_host
        mock_auth_with_claim(email: email, uid: uid, claim: true)
        post_callback_or_skip
      end

      def expect_sign_in_required
        expect_auth_error_redirect('account_exists_link_required')
        expect(identities.where(account_id: row[:id]).select_map(:uid)).to eq([first_uid])
        expect(Onetime::SsoLinkVerification).not_to have_received(:issue)
        expect(Auth::Logging).to have_received(:log_auth_event)
          .with(:omniauth_trusted_link_held, hash_including(provider: 'oidc', recorded_hold: 'idp_unverified'))
        expect(Auth::Logging).not_to have_received(:log_auth_event)
          .with(:omniauth_email_linked_trusted_provider, anything)
      end

      def set_password
        require 'argon2'
        hash = Argon2::Password.new(t_cost: 1, m_cost: 5, p_cost: 1).create(AuthTestConstants::TEST_PASSWORD)
        auth_db[:account_password_hashes].insert(id: row[:id], password_hash: hash)
      end

      def verify_as_operator
        op = Auth::Operations::Customers::SetVerification.new(
          customer: customer, verified: true, actor: 'cli', verified_by: 'cli_provision',
        )
        expect(op.call).to eq(:success)
      end

      it 'is not linked, and no link is mailed' do
        open_account
        sign_in_through_trusted_provider
        expect_sign_in_required
      end

      it 'is not linked when only the accounts row has the reason' do
        open_account
        customer.remove_field(:verification_hold)
        accounts.where(id: row[:id]).update(email_verification_hold: 'idp_unverified')
        sign_in_through_trusted_provider
        expect_sign_in_required
      end

      # 'sso' and the other weaker tags are no proof of the mailbox.
      it 'is not linked when the customer is verified without proof of the mailbox' do
        open_account
        customer.verified    = 'true'
        customer.verified_by = 'sso'
        customer.save
        sign_in_through_trusted_provider
        expect_sign_in_required
      end

      it 'is not linked when the proof is for another address' do
        open_account
        verify_as_operator
        accounts.where(id: row[:id]).update(email_verified_at: nil, email_verified_by: nil)
        customer.email = unique_test_email('elsewhere')
        customer.save
        sign_in_through_trusted_provider
        expect_sign_in_required
      end

      it 'offers the password step when the account has a password' do
        open_account
        set_password
        sign_in_through_trusted_provider

        expect(last_response.location.to_s).to match(%r{/link-sso/[^/]+\z})
        expect(identities.where(uid: uid).count).to eq(0)
      end

      it 'still signs in through the provider that opened it' do
        open_account
        mock_auth_with_claim(email: email, uid: first_uid, claim: false)
        post_callback_or_skip

        expect(last_response.location.to_s).not_to include('auth_error=')
        clear_body_headers
        header 'Host', canonical_host
        header 'Accept', 'application/json'
        get '/api/account/'
        expect(json_body['user_id']).to eq(customer.extid)
      end

      # The mailbox is what the owner of the address has, whoever opened the
      # account.
      it 'can be given a password through the mailbox, which the password step then takes' do
        open_account
        sent = []
        allow(Onetime::Jobs::Publisher).to receive(:enqueue_email_raw) { |mail, **| sent << mail }
        header 'Host', canonical_host
        csrf_json_post('/auth/reset-password-request', login: email)
        expect(sent.map { |mail| mail[:to] }.flatten).to eq([email])
        key = CGI.unescape(sent.first[:body].to_s[/reset-password\?key=(\S+)/, 1])

        clear_cookies
        csrf_json_post('/auth/reset-password', key: key, password: 'Chosen-By-Mailbox-Owner1!')
        expect(last_response.status).to eq(200), last_response.body

        sign_in_through_trusted_provider
        expect(last_response.location.to_s).to match(%r{/link-sso/[^/]+\z})
        expect(identities.where(uid: uid).count).to eq(0)
      end

      it 'is linked once an operator has verified it' do
        open_account
        verify_as_operator
        expect(customer.verification_hold).to eq('idp_unverified')
        sign_in_through_trusted_provider
        expect_linked(uid, row[:id])
      end

      it 'is linked when only the accounts row has the proof' do
        open_account
        accounts.where(id: row[:id]).update(email_verified_at: Time.now, email_verified_by: 'email')
        sign_in_through_trusted_provider
        expect_linked(uid, row[:id])
      end

      # An unverified row has its own answer, which asks for the reason too
      # (omniauth_verify_account? in features/omniauth.rb).
      it 'keeps the answer for an account that is unverified' do
        open_account
        accounts.where(id: row[:id]).update(status_id: AuthTestConstants::STATUS_UNVERIFIED)
        sign_in_through_trusted_provider

        expect_auth_error_redirect('account_unverified')
        expect(identities.where(uid: uid).count).to eq(0)
      end
    end
  end

  # ==========================================================================
  # Scenario 3 — TENANT path + trust flag ON -> STILL refuses
  # ==========================================================================
  #
  # The trust flag is scoped to the PLATFORM (env-configured) surface by
  # construction: the hook requires session[:validated_omniauth_domain_id] to be
  # nil. Here we initiate + call back from a registered custom-domain host so the
  # tenant hook sets that key BEFORE account_from_omniauth runs — the trusted
  # branch's guard fails and H-3 refusal applies even with trust ON. This is the
  # multi-tenant takeover guard: an operator's platform trust declaration must
  # not weaken any tenant's SSO surface.

  describe 'tenant path, trust flag ON (must still refuse)', :oauth_flow do
    include OAuthFlowHelper

    it 'refuses on the multi-tenant surface despite the trust flag' do
      run_id = "trust-tenant-#{SecureRandom.hex(4)}"
      host   = "secrets-#{run_id}.tenant.example.com"
      email  = "tenant-user-#{run_id}@tenant.example.com"
      uid    = "sub-#{SecureRandom.hex(8)}"

      # Registered tenant domain + SsoConfig so the tenant callback validates.
      setup_oauth_test_domain(host)
      # Pre-existing account that the tenant SSO email resolves to.
      seed_existing_account(email)

      # Trust ON platform-wide — it must have NO effect on the tenant surface.
      stub_trust_for('oidc', true)
      allow(Auth::Logging).to receive(:log_auth_event).and_call_original

      OmniAuth.config.test_mode = true
      OmniAuth.config.allowed_request_methods = %i[get post]
      OmniAuth.config.mock_auth[:oidc] = OmniAuth::AuthHash.new({
        provider: 'oidc',
        uid: uid,
        info: { email: email, name: 'Tenant User', email_verified: true },
        extra: { raw_info: { sub: uid, email: email, email_verified: true } },
      })

      begin
        # Phase 1: initiate from the tenant host so the tenant hook records
        # the domain context in session.
        header 'Host', host
        post '/auth/sso/oidc'

        if last_response.status == 404
          skip "OmniAuth route not registered for #{host} (OIDC discovery not available at boot)"
        end
        expect(last_response.status).to eq(302),
          "Tenant initiation should redirect, got #{last_response.status}: #{last_response.body}"

        # Phase 2: callback from the SAME host. before_omniauth_callback_route
        # validates and sets :validated_omniauth_domain_id, so the trust branch's
        # `session[:validated_omniauth_domain_id].nil?` guard is false.
        header 'Host', host
        post '/auth/sso/oidc/callback'

        expect(last_response.status).to eq(302),
          "Expected refusal redirect, got #{last_response.status}: #{last_response.body}"
        expect(last_response.location.to_s).to include('/signin?auth_error=tenant_sso_link_unavailable'),
          "Tenant surface must refuse regardless of trust flag. Location: #{last_response.location.inspect}"

        # No auto-link on the tenant surface.
        expect(identities.where(provider: 'oidc', uid: uid).count).to eq(0),
          'Tenant refusal must NOT create an account_identities row'

        # The refusal event fired; the trusted-link event did NOT.
        expect(Auth::Logging).to have_received(:log_auth_event)
          .with(:omniauth_link_refused_existing_account, hash_including(provider: 'oidc'))
        expect(Auth::Logging).not_to have_received(:log_auth_event)
          .with(:omniauth_email_linked_trusted_provider, anything)
      ensure
        teardown_mock_auth
      end
    end
  end

  # ==========================================================================
  # Scenario 5 — a Customer record for the address and no accounts row
  # ==========================================================================
  #
  # An install that moved from simple to full mode has such records until
  # `bin/ots customers sync-auth-accounts --run` creates the rows, and so do
  # the cases listed at before_create_account in hooks/account.rb. The lookup
  # in account_from_omniauth reads SQL only, so before_omniauth_create_account
  # applies the rule for them: a customer record counts as an account.

  describe 'customer record with no accounts row', :oauth_flow do
    include OAuthFlowHelper

    let(:email) { unique_test_email('no-row') }
    let(:uid) { "sub-#{SecureRandom.hex(8)}" }
    let(:tenant_host) { "secrets-#{SecureRandom.hex(6)}.tenant.example.com" }
    let(:accounts) { auth_db[:accounts] }

    before do
      stub_trust_for('oidc', false)
      allow(Auth::Logging).to receive(:log_auth_event).and_call_original
    end

    after do
      teardown_mock_auth
      Onetime::Customer.find_by_email(OT::Utils.normalize_email(email))&.destroy!
    end

    # A customer as simple mode leaves one: passphrase, API token and
    # organization in Redis, nothing in SQL.
    def seed_customer_without_account(role: 'customer', verified: true, verified_by: 'email', hold: nil)
      customer = Onetime::Customer.create!(
        email: email, role: role, verified: verified, verified_by: verified ? verified_by : nil,
      )
      customer.update_passphrase(AuthTestConstants::TEST_PASSWORD)
      customer.regenerate_apitoken
      org                     = Onetime::Organization.create!("No Row #{SecureRandom.hex(4)}", customer, email)
      customer.default_org_id = org.objid
      customer.verification_hold = hold if hold
      customer.save

      expect(accounts.where(external_id: customer.extid).count).to eq(0), 'Precondition: no accounts row'
      customer
    end

    # Seeds the customer just before the sign-in looks for its record.
    def seed_during_sign_in(**state)
      customer = nil
      allow_any_instance_of(Auth::Operations::EnsureCustomerForAccount).to receive(:call).and_wrap_original do |original|
        customer ||= seed_customer_without_account(role: 'colonel', **state)
        original.call
      end
      yield
      customer
    end

    def sign_in_on_platform(claim: true, claimed_email: email)
      mock_auth_with_claim(email: claimed_email, uid: uid, claim: claim)
      header 'Host', canonical_host
      post '/auth/sso/oidc/callback'
      skip 'OmniAuth route not registered (OIDC discovery not available at boot)' if last_response.status == 404
    end

    def sign_in_on_tenant(claim: true, host: tenant_host)
      mock_auth_with_claim(email: email, uid: uid, claim: claim)
      header 'Host', host
      post '/auth/sso/oidc'
      skip "OmniAuth route not registered for #{host} (OIDC discovery not available at boot)" if last_response.status == 404
      expect(last_response.status).to eq(302), "Initiation should redirect, got #{last_response.status}"

      header 'Host', host
      post '/auth/sso/oidc/callback'
    end

    # GET /api/account/ in the session the callback left behind.
    def account_api_response(host)
      clear_body_headers
      header 'Host', host
      header 'Accept', 'application/json'
      get '/api/account/'
      last_response
    end

    # The whole refusal: the code, nothing written in SQL, nobody signed in,
    # and the operator line. The line names the record, never the address.
    def expect_refused(code, customer, surface:, host:)
      default_org_id = customer.default_org_id

      expect_auth_error_redirect(code)
      expect(accounts.where(email: email).count).to eq(0)
      expect(accounts.where(external_id: customer.extid).count).to eq(0)
      expect(identities.where(uid: uid).count).to eq(0)
      expect(account_api_response(host).status).to eq(401)
      expect(Onetime::Customer.load(customer.objid).default_org_id).to eq(default_org_id)

      expect(Auth::Logging).to have_received(:log_auth_event).with(
        :omniauth_blocked_customer_without_account,
        hash_including(
          level: :warn,
          email: OT::Utils.obscure_email(email),
          external_id: customer.extid,
          provider: 'oidc',
          surface: surface,
          diagnostic_hint: a_string_including(
            'AUTHENTICATION_MODE=full',
            'bin/ots customers diagnose <external_id>',
            'bin/ots customers sync-auth-accounts --run',
          ),
        ),
      )
      expect(Auth::Logging).not_to have_received(:log_auth_event)
        .with(anything, hash_including(diagnostic_hint: a_string_including(email)))
      expect(Auth::Logging).not_to have_received(:log_auth_event)
        .with(:omniauth_email_linked_trusted_provider, anything)
    end

    def expect_refused_on_platform(customer)
      expect_refused('account_needs_administrator', customer, surface: 'platform', host: canonical_host)
    end

    def expect_refused_on_tenant(customer, tenant)
      expect_refused('tenant_sso_link_unavailable', customer, surface: 'tenant', host: tenant_host)
      expect(tenant[:org].member?(customer)).to be(false)

      outcome = Onetime::CustomDomain::SsoSigninOutcome.find_by_domain_id(tenant[:domain].identifier)
      expect(outcome.to_api_h).to include(
        result: 'failed', failure_stage: 'account', failure_code: 'tenant_sso_link_unavailable',
      )
    end

    def expect_adopted(customer)
      expect(last_response.status).to eq(302)
      expect(last_response.location.to_s).not_to include('auth_error=')
      row = accounts.where(email: email).first
      expect(row[:external_id]).to eq(customer.extid)
      expect(identities.where(uid: uid).select_map(:account_id)).to eq([row[:id]])
      expect(Auth::Logging).to have_received(:log_auth_event)
        .with(:omniauth_email_linked_trusted_provider, hash_including(provider: 'oidc'))
      expect(Auth::Logging).not_to have_received(:log_auth_event)
        .with(:omniauth_blocked_customer_without_account, anything)
    end

    def expect_new_customer
      expect(last_response.status).to eq(302)
      expect(last_response.location.to_s).not_to include('auth_error=')
      customer = Onetime::Customer.find_by_email(email)
      expect(accounts.where(email: email).select_map(:external_id)).to eq([customer.extid])
      expect(identities.where(uid: uid).count).to eq(1)
      expect(account_api_response(last_request.host).status).to eq(200)
      expect(json_body['user_id']).to eq(customer.extid)
      expect(Auth::Logging).not_to have_received(:log_auth_event)
        .with(:omniauth_blocked_customer_without_account, anything)
      customer
    end

    context 'on the platform surface' do
      [false, :absent, true].each do |claim|
        it "refuses with trust off and email_verified #{claim}" do
          customer = seed_customer_without_account
          sign_in_on_platform(claim: claim)
          expect_refused_on_platform(customer)
        end
      end

      it 'refuses with trust on when the IdP asserts email_verified: false' do
        stub_trust_for('oidc', true)
        customer = seed_customer_without_account
        sign_in_on_platform(claim: false)
        expect_refused_on_platform(customer)
        expect(Auth::Logging).to have_received(:log_auth_event)
          .with(:omniauth_trusted_link_held, hash_including(provider: 'oidc', hold: 'idp_unverified'))
      end

      [:absent, true].each do |claim|
        it "adopts the record with trust on and email_verified #{claim}" do
          stub_trust_for('oidc', true)
          customer = seed_customer_without_account
          sign_in_on_platform(claim: claim)
          expect_adopted(customer)
          expect(account_api_response(canonical_host).status).to eq(200)
          expect(json_body['user_id']).to eq(customer.extid)
        end
      end

      it 'refuses when the address arrives in another case' do
        customer = seed_customer_without_account
        sign_in_on_platform(claimed_email: email.sub('no-row', 'No-Row'))
        expect_refused_on_platform(customer)
      end

      context 'when the address has an accented letter' do
        let(:email) { unique_test_email("no-row-\u00e9") }

        # One character in the record, a letter and an accent in the claim.
        it 'refuses when it arrives in the other Unicode form' do
          customer = seed_customer_without_account
          sign_in_on_platform(claimed_email: email.unicode_normalize(:nfd))
          expect_refused_on_platform(customer)
        end
      end

      it 'refuses for a colonel' do
        customer = seed_customer_without_account(role: 'colonel')
        sign_in_on_platform
        expect_refused_on_platform(customer)
      end

      it 'refuses for an unverified customer' do
        customer = seed_customer_without_account(verified: false)
        sign_in_on_platform
        expect_refused_on_platform(customer)
      end

      # As an SSO sign-in that verifies an existing accounts row does. 'sso' is
      # the provider's word and no proof of the mailbox.
      it 'adopts an unverified customer with trust on, and marks it verified by sso', :aggregate_failures do
        stub_trust_for('oidc', true)
        customer = seed_customer_without_account(verified: false)
        Onetime::Customer.schedule_unverified_expiration(customer.objid, Familia.now.to_i + 3600)
        sign_in_on_platform
        expect_adopted(customer)
        expect(Onetime::Customer.load(customer.objid)).to have_attributes(
          account_verified?: true, mailbox_verified?: false, verified_by: 'sso', unverified_expiration_at: nil,
        )
      end

      # The new row is written verified, so no later sign-in opens it. The rule
      # is the one for an unverified row: see 'an SSO sign-in that verifies the
      # account' in full_mfa/create_account_unverified_duplicate_spec.rb.
      context 'when the address of the customer was not verified before the link' do
        let(:customer) { seed_customer_without_account(verified: false) }

        before { stub_trust_for('oidc', true) }

        def password_sign_in
          clear_cookies
          header 'Host', canonical_host
          csrf_json_post('/auth/login', login: email, password: AuthTestConstants::TEST_PASSWORD)
          last_response.status
        end

        def request_email_change
          secret              = Onetime::Secret.create!(owner_id: customer.objid)
          secret.verification = 'true'
          secret.kind         = 'email_change'
          secret.custid       = customer.objid
          secret.ciphertext   = unique_test_email('requested')
          secret.save
          customer.pending_email_change = secret.identifier
          secret.identifier
        end

        def expect_credentials_removed(api_key)
          stored = Onetime::Customer.load(customer.objid)
          expect(stored.has_passphrase?).to be(false)
          expect(stored.apitoken?(api_key)).to be(false)
          expect(stored.pending_email_change.value).to be_nil
        end

        it 'removes the password, the API key and a requested email change it had', :aggregate_failures do
          api_key = customer.apitoken
          token   = request_email_change

          sign_in_on_platform

          expect_adopted(customer)
          expect(account_api_response(canonical_host).status).to eq(200)
          expect(json_body['user_id']).to eq(customer.extid)
          expect_credentials_removed(api_key)
          expect(Onetime::Secret.find_by_identifier(token)).to be_nil
          expect(password_sign_in).to eq(401)
        end

        it 'removes them from a record that is written after the check', :aggregate_failures do
          written = seed_during_sign_in(verified: false) { sign_in_on_platform }

          expect_adopted(written)
          stored = Onetime::Customer.load(written.objid)
          expect(stored.has_passphrase?).to be(false)
          expect(stored.apitoken?(written.apitoken)).to be(false)
        end

        it 'links nothing when they cannot be removed, keeps the record, and works on a retry', :aggregate_failures do
          api_key = customer.apitoken
          before  = [customer.role, customer.default_org_id, customer.participations.to_a.sort]
          broken  = true
          allow(Auth::Operations::DiscardUnprovenApiKey).to receive(:call).and_wrap_original do |original, **options|
            raise Redis::CannotConnectError if broken

            original.call(**options)
          end

          sign_in_on_platform

          expect(last_response.status).to eq(500)
          expect(accounts.where(email: email).count).to eq(0)
          expect(identities.where(uid: uid).count).to eq(0)
          expect(account_api_response(canonical_host).status).to eq(401)
          stored = Onetime::Customer.find_by_email(email)
          expect(stored&.extid).to eq(customer.extid)
          expect([stored.role, stored.default_org_id, stored.participations.to_a.sort]).to eq(before)
          expect(Onetime::Organization.load(customer.default_org_id).member?(customer)).to be(true)
          expect(stored.apitoken?(api_key)).to be(true)

          broken = false
          clear_cookies
          sign_in_on_platform
          expect(accounts.where(email: email).select_map(:external_id)).to eq([customer.extid])
          expect(account_api_response(canonical_host).status).to eq(200)
          expect_credentials_removed(api_key)
        end
      end

      %w[email autoverify].each do |verified_by|
        it "keeps the password and the API key of a customer verified by #{verified_by}", :aggregate_failures do
          stub_trust_for('oidc', true)
          customer = seed_customer_without_account(verified_by: verified_by)
          sign_in_on_platform
          expect_adopted(customer)

          stored = Onetime::Customer.load(customer.objid)
          expect(stored.passphrase?(AuthTestConstants::TEST_PASSWORD)).to be(true)
          expect(stored.apitoken?(customer.apitoken)).to be(true)
        end
      end

      # The same rule as for an accounts row: see 'when the address of the
      # account was never proven'.
      it 'refuses with trust on when the address of the customer was never proven' do
        stub_trust_for('oidc', true)
        customer = seed_customer_without_account(verified: false, hold: 'idp_unverified')
        sign_in_on_platform
        expect_refused_on_platform(customer)
      end

      # A stale entry of the email index (email_index_mismatch in the doctor)
      # leads from this address to a customer that has another one. The
      # provider vouches for this address only.
      it 'refuses with trust on when a stale index entry leads to a customer with another address' do
        stub_trust_for('oidc', true)
        customer       = seed_customer_without_account
        customer.email = unique_test_email('elsewhere')
        customer.save
        Onetime::Customer.email_index[email] = customer.objid

        sign_in_on_platform
        expect_refused_on_platform(customer)
      ensure
        Onetime::Customer.email_index.remove_field(email)
      end

      it 'adopts the record with trust on when the address was proven later' do
        stub_trust_for('oidc', true)
        customer = seed_customer_without_account(verified: true, hold: 'idp_unverified')
        sign_in_on_platform
        expect_adopted(customer)
      end

      context 'when the customer is suspended' do
        let!(:customer) do
          seed_customer_without_account.tap do |record|
            record.suspended    = true
            record.suspended_at = Familia.now.to_i
            record.save
          end
        end

        it 'refuses with trust off' do
          sign_in_on_platform
          expect_refused_on_platform(customer)
        end

        # As for a suspended customer with a row: the callback completes and
        # the session check refuses the customer.
        it 'gives no access with trust on' do
          stub_trust_for('oidc', true)
          sign_in_on_platform
          expect(account_api_response(canonical_host).status).to eq(401)
        end
      end

      # The closure check comes first and answers account_closing; see
      # omniauth_interrupted_closure_spec.rb for the rest of that behaviour.
      it 'does not adopt a record being closed, even with trust on' do
        stub_trust_for('oidc', true)
        customer = seed_customer_without_account
        customer.mark_closure_started!(at: Familia.now.to_i - 60)
        sign_in_on_platform
        expect_auth_error_redirect('account_closing')
        expect(accounts.where(email: email).count).to eq(0)
        expect(identities.where(uid: uid).count).to eq(0)
      end

      # A closed row does not count as an account for the login lookup, so the
      # customer behind it is found by this check.
      it 'refuses when the only accounts row for the customer is closed' do
        customer  = seed_customer_without_account
        closed_id = accounts.insert(
          email: email, status_id: Auth::AccountStatuses::CLOSED, external_id: customer.extid,
        )

        sign_in_on_platform

        expect_auth_error_redirect('account_needs_administrator')
        expect(accounts.where(email: email).select_map(:id)).to eq([closed_id])
        expect(identities.where(uid: uid).count).to eq(0)
        expect(account_api_response(canonical_host).status).to eq(401)
      end

      it 'refuses when the accounts row for the customer has another address' do
        customer = seed_customer_without_account
        other_id = accounts.insert(
          email: unique_test_email('drift'),
          status_id: AuthTestConstants::STATUS_VERIFIED,
          external_id: customer.extid,
        )

        sign_in_on_platform

        expect_auth_error_redirect('account_needs_administrator')
        expect(accounts.where(email: email).count).to eq(0)
        expect(identities.where(account_id: other_id).count).to eq(0)
        expect(account_api_response(canonical_host).status).to eq(401)
      end
    end

    context 'on the tenant surface' do
      let!(:tenant) { setup_oauth_test_domain(tenant_host) }

      [false, :absent, true].each do |claim|
        it "refuses with email_verified #{claim}" do
          customer = seed_customer_without_account
          sign_in_on_tenant(claim: claim)
          expect_refused_on_tenant(customer, tenant)
        end
      end

      it 'refuses with trust on' do
        stub_trust_for('oidc', true)
        customer = seed_customer_without_account
        sign_in_on_tenant
        expect_refused_on_tenant(customer, tenant)
      end

      it 'refuses for a colonel' do
        customer = seed_customer_without_account(role: 'colonel')
        sign_in_on_tenant
        expect_refused_on_tenant(customer, tenant)
      end

      it 'refuses for an unverified customer' do
        customer = seed_customer_without_account(verified: false)
        sign_in_on_tenant
        expect_refused_on_tenant(customer, tenant)
      end

      context 'with the proven email domain rule on' do
        before do
          tenant[:sso_config].require_verified_email_domain = 'true'
          tenant[:sso_config].save
        end

        # The rule runs first and says less: the address is outside the
        # proven domains, whether or not it belongs to a customer.
        it 'answers domain_not_allowed for an address outside the proven domains' do
          customer = seed_customer_without_account
          sign_in_on_tenant
          expect_auth_error_redirect('domain_not_allowed')
          expect(accounts.where(external_id: customer.extid).count).to eq(0)
          expect(identities.where(uid: uid).count).to eq(0)
        end

        context 'when the address is inside the proven domain' do
          let(:email) { "no-row-#{SecureRandom.hex(6)}@#{tenant_host}" }

          it 'refuses as an existing account' do
            customer = seed_customer_without_account
            sign_in_on_tenant
            expect_refused_on_tenant(customer, tenant)
          end
        end
      end
    end

    # Another first SSO sign-in with the address has written the record and not
    # its accounts row yet, or was rolled back and is about to remove it. A
    # retry finds the account or an unused address, so nobody has to call an
    # administrator. The refusal is the same: nothing is linked or written.
    context 'when the record was created by an SSO sign-in moments ago' do
      def seed_first_sign_in(age: 1, origin: 'sso_jit')
        customer                     = seed_customer_without_account
        customer.provisioning_origin = origin
        customer.created             = Familia.now.to_f - age
        customer.save
        customer
      end

      def expect_try_again(customer)
        expect_auth_error_redirect('sso_failed')
        expect(accounts.where(email: email).count).to eq(0)
        expect(identities.where(uid: uid).count).to eq(0)
        expect(account_api_response(canonical_host).status).to eq(401)
        expect(Auth::Logging).to have_received(:log_auth_event).with(
          :omniauth_blocked_concurrent_first_sign_in,
          hash_including(level: :info, external_id: customer.extid, provider: 'oidc'),
        )
        expect(Auth::Logging).not_to have_received(:log_auth_event)
          .with(:omniauth_blocked_customer_without_account, anything)
      end

      it 'refuses on the platform and says to try again' do
        customer = seed_first_sign_in
        sign_in_on_platform
        expect_try_again(customer)
      end

      it 'refuses the same way when the provider is trusted and withholds verification' do
        stub_trust_for('oidc', true)
        customer = seed_first_sign_in
        sign_in_on_platform(claim: false)
        expect_try_again(customer)
      end

      it 'needs the administrator when the record is older than that' do
        customer = seed_first_sign_in(age: 61)
        sign_in_on_platform
        expect_refused_on_platform(customer)
      end

      it 'needs the administrator when the record comes from a sign-up of another kind' do
        customer = seed_first_sign_in(origin: 'canonical_signup')
        sign_in_on_platform
        expect_refused_on_platform(customer)
      end

      it 'keeps the answer on a tenant' do
        tenant   = setup_oauth_test_domain(tenant_host)
        customer = seed_first_sign_in
        sign_in_on_tenant
        expect_refused_on_tenant(customer, tenant)
      end
    end

    # The neighbours of the rule: none of these is a record without a row.
    context 'when it does not apply' do
      it 'creates an account on the platform when no customer has the address' do
        sign_in_on_platform
        expect_new_customer
      end

      it 'creates an account on a tenant when no customer has the address' do
        setup_oauth_test_domain(tenant_host)
        sign_in_on_tenant
        expect_new_customer
      end

      it 'creates an account when the customer with the address was deleted' do
        deleted = seed_customer_without_account
        deleted.destroy!
        sign_in_on_platform
        expect(expect_new_customer.extid).not_to eq(deleted.extid)
      end

      # An entry whose record is gone. Its objid is a day old, past
      # Customer::STALE_EMAIL_INDEX_GRACE, so create! releases it.
      it 'creates an account when only an email index entry is left of the customer' do
        millis = ((Familia.now.to_f - 86_400) * 1000).to_i.to_s(16).rjust(12, '0')
        gone   = SecureRandom.uuid_v7.sub(/\A\h{8}-\h{4}/, "#{millis[0, 8]}-#{millis[8, 4]}")
        Onetime::Customer.email_index[email] = gone
        expect(Onetime::Customer.email_exists?(email)).to be(true)

        sign_in_on_platform
        expect(expect_new_customer.objid).not_to eq(gone)
      end

      it 'keeps the answer for a customer with a row, on each surface' do
        customer = seed_customer_without_account
        accounts.insert(email: email, status_id: AuthTestConstants::STATUS_VERIFIED, external_id: customer.extid)

        sign_in_on_platform
        expect(last_response.location.to_s).to match(%r{/link-sso/[^/]+\z})

        setup_oauth_test_domain(tenant_host)
        clear_cookies
        sign_in_on_tenant
        expect_auth_error_redirect('tenant_sso_link_unavailable')

        expect(identities.where(uid: uid).count).to eq(0)
        expect(Auth::Logging).not_to have_received(:log_auth_event)
          .with(:omniauth_blocked_customer_without_account, anything)
      end

      # The remedy the log line names. The sweep is limited to this customer:
      # the test Redis is shared, and it would create a row for every record.
      it 'sends the customer to the password step once sync-auth-accounts has run' do
        require 'onetime/cli'
        require 'onetime/cli/customers/sync_auth_accounts_command'

        customer = seed_customer_without_account
        sign_in_on_platform
        expect_refused_on_platform(customer)

        command = Onetime::CLI::SyncAuthAccountsCommand.new
        allow(command).to receive(:boot_application!)
        allow(Onetime::Customer).to receive(:instances)
          .and_return(instance_double(Familia::SortedSet, all: [customer.objid]))
        expect { command.call(run: true) }.to output(/Created:\s+1$/).to_stdout
        allow(Onetime::Customer).to receive(:instances).and_call_original

        expect(accounts.where(email: email).select_map(:external_id)).to eq([customer.extid])

        clear_cookies
        sign_in_on_platform
        expect(last_response.location.to_s).to match(%r{/link-sso/[^/]+\z})
        expect(identities.where(uid: uid).count).to eq(0)
      end
    end

    # An accounts row that names no customer record: its external_id is empty,
    # or the record it names is gone. A sign-in by another method may find the
    # record at the row's address and link it (Auth::Operations::SyncSession).
    # An SSO sign-in may not, whether it reaches the row by its identity or by
    # the address.
    context 'when an accounts row has the address and names no customer record' do
      let(:unlinked_ids) do
        { 'no external_id' => nil, 'an empty external_id' => '', 'the external_id of a record that is gone' => :gone }
      end

      # Takes the customer record away from the row a first sign-in made.
      def unlink_row(external_id)
        row   = accounts.where(email: email).first
        owner = Onetime::Customer.find_by_extid(row[:external_id])
        owner.organization_instances.to_a.each(&:destroy!)
        owner.destroy!
        external_id = row[:external_id] if external_id == :gone
        accounts.where(id: row[:id]).update(external_id: external_id)
        clear_cookies
        row[:id]
      end

      # The refusal: nothing changed on the row, its identities or the
      # record, nobody signed in, and the operator line names both sides.
      def expect_row_refused(code, customer, account_id, surface:)
        row        = accounts.where(id: account_id).first
        bound      = identities.where(account_id: account_id).select_order_map(:uid)
        credential = [customer.passphrase, customer.apitoken, customer.default_org_id]

        yield

        expect_auth_error_redirect(code)
        expect(accounts.where(id: account_id).first).to eq(row)
        expect(identities.where(account_id: account_id).select_order_map(:uid)).to eq(bound)
        kept = Onetime::Customer.load(customer.objid)
        expect([kept.passphrase, kept.apitoken, kept.default_org_id]).to eq(credential)
        expect(account_api_response(last_request.host).status).to eq(401)

        expect(Auth::Logging).to have_received(:log_auth_event).with(
          :omniauth_blocked_customer_without_account,
          hash_including(
            level: :warn,
            email: OT::Utils.obscure_email(email),
            external_id: customer.extid,
            account_id: account_id,
            provider: 'oidc',
            surface: surface,
            diagnostic_hint: a_string_including(
              'AUTHENTICATION_MODE=full',
              'bin/ots customers diagnose <external_id>',
              'external_identities',
              'bin/ots customers sync-auth-accounts --link-account <account_id> --run',
            ),
          ),
        ).once
        expect(Auth::Logging).not_to have_received(:log_auth_event)
          .with(anything, hash_including(diagnostic_hint: a_string_including(email)))
        expect(Auth::Logging).not_to have_received(:log_auth_event)
          .with(:omniauth_email_linked_trusted_provider, anything)
      end

      def expect_signed_in_as(customer)
        expect(last_response.location.to_s).not_to include('auth_error=')
        expect(account_api_response(canonical_host).status).to eq(200)
        expect(json_body['user_id']).to eq(customer.extid)
      end

      # The sweep is limited to this customer, as above.
      def sync_auth_accounts_for(customer, printing:, **options)
        require 'onetime/cli'
        require 'onetime/cli/customers/sync_auth_accounts_command'

        command = Onetime::CLI::SyncAuthAccountsCommand.new
        allow(command).to receive(:boot_application!)
        allow(Onetime::Customer).to receive(:instances)
          .and_return(instance_double(Familia::SortedSet, all: [customer.objid]))
        expect { command.call(run: true, **options) }.to output(printing).to_stdout
        allow(Onetime::Customer).to receive(:instances).and_call_original
      end

      ['no external_id', 'an empty external_id', 'the external_id of a record that is gone'].each do |label|
        it "refuses the row's own identity on the platform with #{label}" do
          sign_in_on_platform
          account_id = unlink_row(unlinked_ids.fetch(label))
          customer   = seed_customer_without_account(role: 'colonel')

          expect_row_refused('account_needs_administrator', customer, account_id, surface: 'platform') do
            sign_in_on_platform
          end
        end

        it "refuses the row's own identity on a tenant with #{label}" do
          tenant = setup_oauth_test_domain(tenant_host)
          sign_in_on_tenant
          account_id = unlink_row(unlinked_ids.fetch(label))
          customer   = seed_customer_without_account

          expect_row_refused('tenant_sso_link_unavailable', customer, account_id, surface: 'tenant') do
            sign_in_on_tenant
          end
          expect(tenant[:org].member?(customer)).to be(false)
          outcome = Onetime::CustomDomain::SsoSigninOutcome.find_by_domain_id(tenant[:domain].identifier)
          expect(outcome.to_api_h).to include(result: 'failed', failure_code: 'tenant_sso_link_unavailable')
        end

        it "refuses a trusted provider that finds the row by its address with #{label}" do
          stub_trust_for('oidc', true)
          customer   = seed_customer_without_account
          named      = unlinked_ids.fetch(label)
          named      = 'ur0000000000000000000000000' if named == :gone
          account_id = accounts.insert(
            email: email, status_id: AuthTestConstants::STATUS_VERIFIED, external_id: named,
          )

          expect_row_refused('account_needs_administrator', customer, account_id, surface: 'platform') do
            sign_in_on_platform
          end
        end
      end

      # Without the provider's word for the address trust does not apply, so the
      # answer is the one for any other account: here the password step, for the
      # password on the customer record.
      it 'answers a trusted provider that withholds verification as with trust off' do
        stub_trust_for('oidc', true)
        seed_customer_without_account
        account_id = accounts.insert(email: email, status_id: AuthTestConstants::STATUS_VERIFIED, external_id: nil)

        sign_in_on_platform(claim: false)

        expect(last_response.location.to_s).to match(%r{/link-sso/[^/]+\z})
        expect(identities.where(account_id: account_id).count).to eq(0)
        expect(accounts.where(id: account_id).get(:external_id)).to be_nil
      end

      it "refuses the row's own identity with trust on" do
        stub_trust_for('oidc', true)
        sign_in_on_platform
        account_id = unlink_row(nil)
        customer   = seed_customer_without_account

        expect_row_refused('account_needs_administrator', customer, account_id, surface: 'platform') do
          sign_in_on_platform
        end
      end

      it 'refuses when the row has the address in another case' do
        sign_in_on_platform
        account_id = unlink_row(nil)
        accounts.where(id: account_id).update(email: email.upcase)
        customer   = seed_customer_without_account

        expect_row_refused('account_needs_administrator', customer, account_id, surface: 'platform') do
          sign_in_on_platform
        end
      end

      it 'refuses before it looks at whether the row is verified' do
        sign_in_on_platform
        account_id = unlink_row(nil)
        accounts.where(id: account_id).update(status_id: AuthTestConstants::STATUS_UNVERIFIED)
        customer   = seed_customer_without_account

        expect_row_refused('account_needs_administrator', customer, account_id, surface: 'platform') do
          sign_in_on_platform
        end
      end

      # The recovery of an account whose record was lost: nobody else has the
      # address, so the sign-in makes a new record.
      ['no external_id', 'the external_id of a record that is gone'].each do |label|
        it "makes a new record with #{label} when no customer has the address" do
          sign_in_on_platform
          account_id = unlink_row(unlinked_ids.fetch(label))

          sign_in_on_platform

          customer = expect_new_customer
          expect(customer.provisioning_origin).to eq('login_recovery')
          expect(accounts.where(id: account_id).get(:external_id)).to eq(customer.extid)
        end
      end

      it 'signs in to no record that takes the address after the check' do
        sign_in_on_platform
        account_id = unlink_row(nil)
        customer   = nil
        allow(Auth::Operations::SyncSession).to receive(:call).and_wrap_original do |original, **options|
          customer = seed_customer_without_account(role: 'colonel')
          original.call(**options)
        end

        sign_in_on_platform

        expect(account_api_response(canonical_host).status).to eq(401)
        expect(accounts.where(id: account_id).get(:external_id)).to be_nil
        expect(accounts.where(external_id: customer.extid).count).to eq(0)
      end

      # The person proves the password of the account, so the link is repaired.
      it 'still links the row for a password sign-in' do
        customer   = seed_customer_without_account
        account_id = accounts.insert(email: email, status_id: AuthTestConstants::STATUS_VERIFIED, external_id: nil)

        header 'Host', canonical_host
        csrf_json_post('/auth/login', login: email, password: AuthTestConstants::TEST_PASSWORD)

        expect(last_response.status).to eq(200), last_response.body
        expect_signed_in_as(customer)
        expect(accounts.where(id: account_id).get(:external_id)).to eq(customer.extid)
      end

      # What the operator decides with the command in the log line. The sweep
      # leaves the row alone, because it has an SSO identity.
      it 'signs in to the record once an operator has linked the row to it' do
        sign_in_on_platform
        account_id = unlink_row(nil)
        customer   = seed_customer_without_account
        sync_auth_accounts_for(customer, printing: /Skipped \(review\):\s+1\n\s+Linked:\s+0$/)
        expect(accounts.where(id: account_id).get(:external_id)).to be_nil

        sync_auth_accounts_for(customer, link_account: account_id.to_s, printing: /Linked account #{account_id} /)
        expect(accounts.where(id: account_id).get(:external_id)).to eq(customer.extid)

        sign_in_on_platform

        expect_signed_in_as(customer)
      end
    end

    # before_omniauth_create_account found no record, and there is one by the
    # time the new account is linked: another request wrote it in between.
    context 'when the record is written after the check' do
      it 'refuses on the platform' do
        customer = seed_during_sign_in { sign_in_on_platform }
        expect_refused_on_platform(customer)
      end

      it 'refuses on a tenant' do
        tenant   = setup_oauth_test_domain(tenant_host)
        customer = seed_during_sign_in { sign_in_on_tenant }
        expect_refused_on_tenant(customer, tenant)
      end

      it 'refuses with trust on when the IdP asserts email_verified: false' do
        stub_trust_for('oidc', true)
        customer = seed_during_sign_in { sign_in_on_platform(claim: false) }
        expect_refused_on_platform(customer)
      end

      it 'refuses with trust on when the address of the customer was never proven' do
        stub_trust_for('oidc', true)
        customer = seed_during_sign_in(verified: false, hold: 'idp_unverified') { sign_in_on_platform }
        expect_refused_on_platform(customer)
      end

      it 'adopts the record with trust on' do
        stub_trust_for('oidc', true)
        customer = seed_during_sign_in { sign_in_on_platform }
        expect_adopted(customer)
      end
    end

    # EnsureCustomerForAccount writes the provider's reason for leaving an
    # address unverified (email_verification_hold) on a customer record it
    # creates, and ignores it for one that is there. A sign-in that has such a
    # reason never links a record that is there, so the reason is not lost.
    context 'when the provider withholds verification' do
      before { stub_trust_for('oidc', true) }

      Onetime::Customer::VERIFICATION_HOLDS.each_key do |hold|
        context "with #{hold}" do
          before { allow(Auth::Config::Hooks::OmniAuth).to receive(:email_verification_hold).and_return(hold) }

          it 'does not link a record that is there before the sign-in' do
            customer = seed_customer_without_account
            sign_in_on_platform
            expect_refused_on_platform(customer)
          end

          it 'does not link a record that is written after the check' do
            customer = seed_during_sign_in { sign_in_on_platform }
            expect_refused_on_platform(customer)
          end

          it 'records the reason on the record it creates' do
            sign_in_on_platform
            expect(expect_new_customer.verification_hold).to eq(hold)
          end
        end
      end
    end

    # A new account is kept only together with its customer record.
    context 'when the sign-in ends up with no customer record' do
      def expect_rolled_back
        expect_auth_error_redirect('sso_failed')
        expect(accounts.where(email: email).count).to eq(0)
        expect(identities.where(uid: uid).count).to eq(0)
      end

      # The block runs once, just before the record is created.
      def before_first_create
        done = false
        allow(Onetime::Customer).to receive(:create!).and_wrap_original do |original, *args, **kwargs, &block|
          unless done
            done = true
            yield
          end
          original.call(*args, **kwargs, &block)
        end
      end

      it 'creates nothing on the platform, and the retry signs the person in' do
        before_first_create { raise Redis::CannotConnectError, 'redis down' }

        sign_in_on_platform
        expect_rolled_back
        expect(account_api_response(canonical_host).status).to eq(401)

        clear_cookies
        sign_in_on_platform
        expect_new_customer
      end

      it 'creates nothing on a tenant, records the failure, and the retry signs the person in' do
        tenant = setup_oauth_test_domain(tenant_host)
        before_first_create { raise Redis::CannotConnectError, 'redis down' }

        sign_in_on_tenant
        expect_rolled_back
        outcome = Onetime::CustomDomain::SsoSigninOutcome.find_by_domain_id(tenant[:domain].identifier)
        expect(outcome.to_api_h).to include(result: 'failed', failure_stage: 'account', failure_code: 'sso_failed')

        clear_cookies
        sign_in_on_tenant
        expect(tenant[:org].member?(expect_new_customer)).to be(true)
      end

      it 'does not sign in to a record that took the address first' do
        customer = nil
        before_first_create { customer = seed_customer_without_account }

        sign_in_on_platform

        expect_rolled_back
        expect(accounts.where(external_id: customer.extid).count).to eq(0)
        expect(account_api_response(canonical_host).status).to eq(401)
      end

      it 'does not sign in to a record that is being closed by then' do
        customer = nil
        allow_any_instance_of(Auth::Operations::EnsureCustomerForAccount).to receive(:call).and_wrap_original do |original|
          customer ||= seed_customer_without_account.tap(&:mark_closure_started!)
          original.call
        end

        sign_in_on_platform

        expect_rolled_back
        expect(accounts.where(external_id: customer.extid).count).to eq(0)
        expect(account_api_response(canonical_host).status).to eq(401)
      end
    end

    # The accounts row, the customer record and the identity are written in
    # that order, and only the two SQL rows are undone by a rollback. A record
    # left behind would be one with no accounts row, and the next sign-in would
    # be refused. So the sign-in that created it removes it
    # (Auth::Operations::UndoCustomerCreation).
    context 'when the first sign-in is rolled back' do
      let(:created) { [] }

      before do
        allow(Onetime::Customer).to receive(:create!).and_wrap_original do |original, *args, **kwargs, &block|
          original.call(*args, **kwargs, &block).tap { |customer| created << customer }
        end
      end

      steps = {
        'the identity insert' => ['Auth::Config', :create_omniauth_identity],
        'the link to the accounts row' => ['Auth::Operations::EnsureCustomerForAccount', :link_to_rodauth_account],
      }

      # Fails the next run of a step with a statement the database rejects. On
      # PostgreSQL that also ends the transaction, which a plain Ruby error
      # would not. The block runs just before.
      def fail_once(step)
        owner, method = step
        failed        = false
        allow_any_instance_of(Object.const_get(owner)).to receive(method).and_wrap_original do |original, *args|
          unless failed
            failed = true
            yield if block_given?
            auth_db[:no_such_table].insert(id: 1)
          end
          original.call(*args)
        end
      end

      # An error in the callback is a server error. A customer record that could
      # not be linked is answered by the hook, which sends the person back.
      def expect_failed(label)
        if label == 'the identity insert'
          expect(last_response.status).to eq(500)
        else
          expect_auth_error_redirect('sso_failed')
        end
      end

      def expect_nothing_left(customer)
        expect(accounts.where(email: email).count).to eq(0)
        expect(identities.where(uid: uid).count).to eq(0)
        expect(Onetime::Customer.load(customer.objid)).to be_nil
        expect(Onetime::Customer.email_exists?(email)).to be(false)
        expect(Onetime::Customer.instances.member?(customer.objid)).to be(false)
        expect(customer.unverified_expiration_at).to be_nil
      end

      # What makes a customer who they are.
      def kept_of(customer)
        [customer.extid, customer.passphrase, customer.apitoken, customer.role, customer.default_org_id,
         customer.participations.to_a.sort]
      end

      # Customers::Purge is audited through a prepended module, which
      # any_instance cannot stub.
      def around_purge
        allow(Auth::Operations::Customers::Purge).to receive(:new).and_wrap_original do |original, **options|
          original.call(**options).tap do |purge|
            allow(purge).to receive(:call).and_wrap_original { |call| yield call }
          end
        end
      end

      def expect_not_removed_event(customer, **fields)
        expect(Auth::Logging).to have_received(:log_auth_event).with(
          :omniauth_created_customer_not_removed,
          hash_including(
            level: :error,
            external_id: customer.extid,
            diagnostic_hint: a_string_including('bin/ots customers sync-auth-accounts --run'),
            **fields,
          ),
        )
      end

      steps.each do |label, step|
        it "leaves nothing on the platform when #{label} fails, and the retry signs the person in" do
          workspaces = []
          allow(Onetime::Organization).to receive(:create!).and_wrap_original do |original, *args, **kwargs|
            original.call(*args, **kwargs).tap { |org| workspaces << org }
          end
          fail_once(step) do
            Onetime::Customer.schedule_unverified_expiration(
              Onetime::Customer.find_by_email(email).objid, Familia.now.to_i + 3600
            )
          end

          sign_in_on_platform

          expect_failed(label)
          expect_nothing_left(created.first)
          expect(workspaces.select { |org| Onetime::Organization.load(org.objid) }).to be_empty
          expect(account_api_response(canonical_host).status).to eq(401)

          clear_cookies
          sign_in_on_platform
          expect(expect_new_customer.extid).not_to eq(created.first.extid)
        end

        it "leaves nothing on a tenant when #{label} fails, and the retry signs the person in" do
          tenant = setup_oauth_test_domain(tenant_host)
          fail_once(step)

          sign_in_on_tenant

          expect_failed(label)
          expect_nothing_left(created.first)
          expect(tenant[:org].member?(created.first)).to be(false)
          expect(Onetime::OrganizationMembership.find_by_org_customer(tenant[:org].objid, created.first.objid)).to be_nil
          expect(account_api_response(tenant_host).status).to eq(401)

          clear_cookies
          sign_in_on_tenant
          expect(tenant[:org].member?(expect_new_customer)).to be(true)
        end

        it "keeps a customer that was there before when #{label} fails" do
          stub_trust_for('oidc', true)
          customer = seed_customer_without_account
          fail_once(step)

          sign_in_on_platform

          expect_failed(label)
          expect(accounts.where(email: email).count).to eq(0)
          expect(created).to eq([customer])
          expect(kept_of(Onetime::Customer.find_by_email(email))).to eq(kept_of(customer))
          expect(Onetime::Organization.load(customer.default_org_id).member?(customer)).to be(true)
        end

        # A rollback does not undo a write to Redis.
        it "leaves an unverified customer that was there before unverified when #{label} fails", :aggregate_failures do
          stub_trust_for('oidc', true)
          customer = seed_customer_without_account(verified: false)
          fail_once(step)

          sign_in_on_platform

          expect_failed(label)
          expect(accounts.where(email: email).count).to eq(0)
          expect(Onetime::Customer.load(customer.objid)).to have_attributes(account_verified?: false)
        end
      end

      # The hook redirects when the customer is in no organization after the
      # join. A redirect commits, unless the hook asks for the rollback.
      it 'leaves nothing on a tenant when the customer could not join, and the retry signs the person in' do
        tenant = setup_oauth_test_domain(tenant_host)
        failed = false
        allow(Onetime::OrganizationMembership).to receive(:ensure_membership).and_wrap_original do |original, *args, **options|
          unless failed
            failed = true
            raise Redis::CannotConnectError, 'redis down'
          end
          original.call(*args, **options)
        end

        sign_in_on_tenant

        expect_auth_error_redirect('org_join_failed')
        expect_nothing_left(created.first)
        expect(tenant[:org].member?(created.first)).to be(false)
        expect(account_api_response(tenant_host).status).to eq(401)
        outcome = Onetime::CustomDomain::SsoSigninOutcome.find_by_domain_id(tenant[:domain].identifier)
        expect(outcome.to_api_h).to include(result: 'failed', failure_stage: 'account', failure_code: 'org_join_failed')
        expect(Auth::Logging).to have_received(:log_auth_event)
          .with(:omniauth_created_customer_removed, hash_including(external_id: created.first.extid))

        clear_cookies
        sign_in_on_tenant
        expect(tenant[:org].member?(expect_new_customer)).to be(true)
      end

      # Joining the organization uses up a pending invitation, which was there
      # before the sign-in and says which role the person gets.
      it 'puts back the invitation the sign-in used, and the retry joins with its role' do
        org        = setup_oauth_test_domain(tenant_host)[:org]
        inviter    = Onetime::Customer.load(org.owner_id)
        invitation = Onetime::OrganizationMembership.load(
          Onetime::OrganizationMembership.create_invitation!(
            organization: org, email: email, inviter: inviter, role: 'admin',
          ).objid,
        )
        terms      = ->(record) { [record.role, record.invited_by, record.invited_at, record.invited_email, record.resend_count] }
        fail_once(steps.fetch('the identity insert')) do
          expect(Onetime::OrganizationMembership.find_by_token(invitation.token)).to be_nil
        end

        sign_in_on_tenant

        expect_nothing_left(created.first)
        put_back = Onetime::OrganizationMembership.find_by_token(invitation.token)
        expect(put_back&.pending?).to be(true)
        expect(terms.call(put_back)).to eq(terms.call(invitation))
        expect(org.list_pending_invitations.map(&:objid)).to eq([invitation.objid])

        clear_cookies
        sign_in_on_tenant
        membership = Onetime::OrganizationMembership.find_by_org_customer(org.objid, expect_new_customer.objid)
        expect([membership.role, membership.invited_by]).to eq(['admin', inviter.objid])
        expect(org.list_pending_invitations).to be_empty
      end

      # The invitation belongs to the organization and to the person invited.
      # What they do about it while the sign-in runs stays as it is.
      context 'when the invitation changes while the sign-in runs' do
        let(:org) { setup_oauth_test_domain(tenant_host)[:org] }
        let(:inviter) { Onetime::Customer.load(org.owner_id) }
        let!(:invitation) { invite(role: 'admin') }

        def invite(role:)
          Onetime::OrganizationMembership.create_invitation!(
            organization: org, email: email, inviter: inviter, role: role,
          )
        end

        # Another request's copy of the invitation.
        def loaded_again
          Onetime::OrganizationMembership.load(invitation.objid)
        end

        def expect_not_put_back(pending: [])
          expect_nothing_left(created.first)
          expect(Onetime::OrganizationMembership.find_by_token(invitation.token)).to be_nil
          expect(Onetime::OrganizationMembership.token_lookup[invitation.token]).to be_nil
          expect(org.list_pending_invitations.map(&:objid)).to eq(pending.map(&:objid))
          expect(Auth::Logging).to have_received(:log_auth_event).with(
            :omniauth_created_customer_removed,
            hash_including(external_id: created.first.extid, invitation: 'not_put_back', organization_id: org.extid),
          )
        end

        {
          'withdrawn' => :revoke!.to_proc,
          'declined' => :decline!.to_proc,
          'found to be expired' => lambda { |record|
            record.invited_at = Familia.now.to_f - (Onetime::OrganizationMembership::INVITATION_TTL_SECONDS + 60)
            record.save
          },
        }.each do |label, change|
          it "does not put back an invitation that is #{label} before the join" do
            allow_any_instance_of(Auth::Operations::UndoCustomerCreation)
              .to receive(:keep_invitation).and_wrap_original do |original, kept|
                original.call(kept)
                change.call(loaded_again)
              end
            fail_once(steps.fetch('the identity insert'))

            sign_in_on_tenant

            expect_not_put_back
          end
        end

        it 'does not put back an invitation withdrawn using a copy read before the join' do
          withdrawing = loaded_again
          fail_once(steps.fetch('the identity insert')) do
            expect(loaded_again).to be_nil
            withdrawing.revoke!
          end

          sign_in_on_tenant

          expect_not_put_back
          expect(loaded_again).to be_nil
        end

        it 'does not put back an invitation that is declined by a request that read it before the join' do
          declining = loaded_again
          fail_once(steps.fetch('the identity insert')) { declining.decline! }

          sign_in_on_tenant

          expect_not_put_back
          expect(loaded_again.status).to eq('declined')
        end

        it 'does not put back an invitation when there is a new one for the address' do
          newer = nil
          fail_once(steps.fetch('the identity insert')) { newer = invite(role: 'member') }

          sign_in_on_tenant

          expect_not_put_back(pending: [newer])
        end

        # Race the final check and the transaction on a separate connection.
        def during_restore(step, &change)
          request = Thread.current
          looks   = 0
          moment  = Queue.new
          other   = nil
          allow(Onetime::OrganizationMembership).to receive(:find_pending_by_email).and_wrap_original do |original, *args|
            original.call(*args).tap do
              next unless other && Thread.current == request

              looks += 1
              next unless looks == 2

              moment << true
              other.join
            end
          end
          fail_once(step) do
            # Another connection has to write it. A thread started later would
            # inherit the one the undo works with (Onetime.with_pinned_dbclient).
            # rubocop:disable-next ThreadSafety/NewThread -- see above
            other = Thread.new { moment.pop(timeout: 15) && change.call }
          end

          sign_in_on_tenant

          [other.value, looks]
        end

        it 'does not put back an invitation when a new one for the address comes in at that moment' do
          newer, looks = during_restore(steps.fetch('the identity insert')) { invite(role: 'member') }
          expect_not_put_back(pending: [newer])
          expect(looks).to be > 2
        end

        it 'does not put back an invitation withdrawn after the last check' do
          withdrawing = loaded_again
          _, looks = during_restore(steps.fetch('the identity insert')) { withdrawing.revoke! }

          expect(looks).to eq(2)
          expect_not_put_back
          expect(loaded_again).to be_nil
        end
      end

      it 'keeps a record that another request changed after it was created, and logs it' do
        fail_once(steps.fetch('the identity insert')) do
          other      = Onetime::Customer.find_by_email(email)
          other.role = 'support'
          other.save
        end

        sign_in_on_platform

        expect(last_response.status).to eq(500)
        expect(Onetime::Customer.load(created.first.objid).role).to eq('support')
        expect_not_removed_event(created.first, reason: 'record_changed')
      end

      it 'keeps a record that joined an organization after it was created' do
        owner = Onetime::Customer.create!(email: unique_test_email('owner'))
        org   = Onetime::Organization.create!("Other #{SecureRandom.hex(4)}", owner)
        fail_once(steps.fetch('the identity insert')) do
          org.add_members_instance(Onetime::Customer.find_by_email(email), through_attrs: { role: 'member' })
        end

        sign_in_on_platform

        record = created.find { |customer| customer.email == email }
        expect(org.member?(Onetime::Customer.load(record.objid))).to be(true)
        expect_not_removed_event(record, reason: 'record_changed')
      end

      it 'keeps a record when its address leads to another record by then' do
        other = Onetime::Customer.create!(email: unique_test_email('other'))
        fail_once(steps.fetch('the identity insert')) { Onetime::Customer.email_index[email] = other.objid }

        sign_in_on_platform

        record = created.find { |customer| customer.email == email }
        expect(Onetime::Customer.load(record.objid)).not_to be_nil
        expect(Onetime::Customer.email_index[email]).to eq(other.objid)
        expect_not_removed_event(record, reason: 'record_changed')
      end

      it 'logs the record when it is still there after the removal' do
        fail_once(steps.fetch('the identity insert'))
        around_purge { instance_double(Auth::Operations::Customers::Purge::Result, status: :success, stage: nil, blockers: []) }

        sign_in_on_platform

        expect_not_removed_event(created.first, reason: 'purge_incomplete')
      end

      # Customer.create! writes the record and then saves it once more.
      it 'removes a record whose creation fails after it was written, and the retry signs the person in' do
        written = nil
        allow(Onetime::Customer).to receive(:create!).and_wrap_original do |original, *args, **kwargs, &block|
          next original.call(*args, **kwargs, &block) if written

          original.call(*args, **kwargs) do |record|
            block&.call(record)
            written = record
            raise Redis::CannotConnectError, 'redis down'
          end
        end

        sign_in_on_platform

        expect_auth_error_redirect('sso_failed')
        expect_nothing_left(written)

        clear_cookies
        sign_in_on_platform
        expect(expect_new_customer.extid).not_to eq(written.extid)
      end

      # Between the rollback and the undo the address is free in SQL. A row at
      # another address counts too: the purge would delete it with the record.
      { 'with the same address' => nil, 'with another address' => 'drift' }.each do |label, other_prefix|
        it "keeps a record that an accounts row #{label} names by then" do
          row_email = other_prefix ? unique_test_email(other_prefix) : email
          fail_once(steps.fetch('the identity insert'))
          allow_any_instance_of(Auth::Operations::UndoCustomerCreation).to receive(:call).and_wrap_original do |original|
            accounts.insert(
              email: row_email, status_id: AuthTestConstants::STATUS_VERIFIED, external_id: created.first.extid,
            )
            original.call
          end

          sign_in_on_platform

          expect(last_response.status).to eq(500)
          expect(Onetime::Customer.load(created.first.objid)).not_to be_nil
          expect(accounts.where(email: row_email).select_map(:external_id)).to eq([created.first.extid])
          expect(Auth::Logging).to have_received(:log_auth_event)
            .with(:omniauth_created_customer_linked_elsewhere, hash_including(external_id: created.first.extid))
        end
      end

      it 'logs the record when it cannot be removed, and answers as before' do
        fail_once(steps.fetch('the identity insert'))
        around_purge { raise Redis::CannotConnectError, 'redis down' }

        sign_in_on_platform

        expect(last_response.status).to eq(500)
        expect(accounts.where(email: email).count).to eq(0)
        expect(Onetime::Customer.load(created.first.objid)).not_to be_nil
        expect_not_removed_event(created.first, error_class: 'Redis::CannotConnectError')
      end

      # Two first sign-ins for one address. The second one waits for the first
      # one's accounts row and goes on when that is rolled back. SQLite has one
      # writer at a time, so its second sign-in starts after the undo or before
      # the record exists.
      context 'with a second sign-in for the same address under way' do
        before { skip 'needs two concurrent writers' unless auth_db.database_type == :postgres }

        # The second person's callback, from a browser of its own.
        def start_second_sign_in(second_uid)
          mock_auth_with_claim(email: email, uid: second_uid, claim: true)
          browser = Rack::Test::Session.new(Rack::MockSession.new(app))
          browser.header 'Host', canonical_host
          # rubocop:disable-next ThreadSafety/NewThread -- the second connection is the subject
          Thread.new do
            browser.post '/auth/sso/oidc/callback'
            browser.last_response
          end
        end

        # Returns once another connection waits for a lock this one has.
        def wait_until_another_connection_waits
          waiting = 'SELECT count(*) FROM pg_locks WHERE NOT granted AND pg_backend_pid() = ANY(pg_blocking_pids(pid))'
          Timeout.timeout(15) { sleep 0.02 until auth_db.fetch(waiting).single_value.positive? }
        end

        def expect_second_signed_in(response, second_uid)
          expect(response.status).to eq(302)
          expect(response.location.to_s).not_to include('auth_error=')
          row = accounts.where(email: email).first
          expect(identities.where(uid: second_uid).select_map(:account_id)).to eq([row[:id]])
          customer = Onetime::Customer.find_by_email(email)
          expect(customer&.extid).to eq(row[:external_id])
          expect(customer.organization_instances.count).to eq(1)
          customer
        end

        # It is past its check when the first one creates the record, and finds
        # that record once the first one is rolled back and before it is removed.
        # The record can already be a member of the first one's organization, so
        # the second one is refused, and its retry gets a record of its own.
        it 'refuses the second one when it finds the record of the first one, and its retry works' do
          second_uid = "sub-#{SecureRandom.hex(8)}"
          second     = nil
          found      = Queue.new
          allow_any_instance_of(Auth::Operations::EnsureCustomerForAccount).to receive(:call).and_wrap_original do |original|
            if second.nil?
              second = start_second_sign_in(second_uid)
              wait_until_another_connection_waits
              original.call
            elsif Thread.current == second
              original.call.tap do |customer|
                found << customer.extid
                wait_until_another_connection_waits
              end
            else
              original.call
            end
          end
          # The first one starts to remove its record when the second one has it.
          allow_any_instance_of(Auth::Operations::UndoCustomerCreation).to receive(:call).and_wrap_original do |original|
            expect(found.pop(timeout: 15)).to eq(created.first.extid) unless Thread.current == second
            original.call
          end
          fail_once(steps.fetch('the identity insert'))

          sign_in_on_platform

          expect(last_response.status).to eq(500)
          expect(second.value.location.to_s).to include('auth_error=sso_failed')
          expect(accounts.where(email: email).count).to eq(0)
          expect(identities.where(uid: [uid, second_uid]).count).to eq(0)
          expect(Onetime::Customer.load(created.first.objid)).to be_nil
          expect(Auth::Logging).to have_received(:log_auth_event)
            .with(:omniauth_created_customer_removed, hash_including(external_id: created.first.extid))

          expect_second_signed_in(start_second_sign_in(second_uid).value, second_uid)
        end

        # It comes while the record is being removed: it waits, and gets one of
        # its own.
        it 'gives the second one its own record when the first one is already removed' do
          second_uid = "sub-#{SecureRandom.hex(8)}"
          second     = nil
          fail_once(steps.fetch('the identity insert'))
          around_purge do |purge|
            purge.call.tap do
              second = start_second_sign_in(second_uid)
              wait_until_another_connection_waits
            end
          end

          sign_in_on_platform

          expect(last_response.status).to eq(500)
          customer = expect_second_signed_in(second.value, second_uid)
          expect(customer.extid).not_to eq(created.first.extid)
          expect(Onetime::Customer.load(created.first.objid)).to be_nil
          expect(Auth::Logging).to have_received(:log_auth_event)
            .with(:omniauth_created_customer_removed, hash_including(external_id: created.first.extid))
        end
      end
    end
  end
end
