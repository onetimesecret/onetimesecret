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
    def seed_customer_without_account(role: 'customer', verified: true)
      customer = Onetime::Customer.create!(
        email: email, role: role, verified: verified, verified_by: verified ? 'email' : nil,
      )
      customer.update_passphrase(AuthTestConstants::TEST_PASSWORD)
      customer.regenerate_apitoken
      org                     = Onetime::Organization.create!("No Row #{SecureRandom.hex(4)}", customer, email)
      customer.default_org_id = org.objid
      customer.save

      expect(accounts.where(external_id: customer.extid).count).to eq(0), 'Precondition: no accounts row'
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

      # Trust links the record without vouching for it: the customer stays
      # unverified, as EnsureCustomerForAccount leaves an existing record.
      it 'adopts an unverified customer with trust on, and leaves it unverified' do
        stub_trust_for('oidc', true)
        customer = seed_customer_without_account(verified: false)
        sign_in_on_platform
        expect_adopted(customer)
        expect(Onetime::Customer.load(customer.objid).account_verified?).to be(false)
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

    # The neighbours of the rule: none of these is a record without a row.
    context 'when it does not apply' do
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
  end
end
