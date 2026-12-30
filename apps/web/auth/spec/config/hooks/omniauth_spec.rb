# apps/web/auth/spec/config/hooks/omniauth_spec.rb
#
# frozen_string_literal: true

# =============================================================================
# TEST TYPE: Unit Tests for OmniAuth Account Lookup Hook
# =============================================================================
#
# WHAT THIS TESTS:
#   The _account_from_omniauth override that normalizes email for case-insensitive
#   account lookup. This is required because:
#     - SQLite (dev/test) uses case-sensitive string comparison
#     - Redis Customer records require exact email match
#     - IdPs may return emails with different casing than stored
#
# RUN:
#   source .env.test && pnpm run test:rspec apps/web/auth/spec/config/hooks/omniauth_spec.rb
#
# =============================================================================

# Minimal requires - these tests verify normalization logic only,
# no database or full app context needed
require 'rspec'

# Define the Auth::Config namespace so the hook file can load without a full
# app boot. Auth::Config MUST be a Rodauth::Auth subclass here, never a plain
# `module Config` or `class Config`: if this file is ever loaded in a process
# that also boots the real app, the application registry reopens
# `class Config < Rodauth::Auth`. A plain module/class fixes the constant to the
# wrong type, so the reopen raises a TypeError ("Config is not a class") and boot
# is marked permanently not-ready for every later spec in the process.
require 'rodauth'
module Auth; end
Auth.const_set(:Config, Class.new(Rodauth::Auth)) unless defined?(Auth::Config)
Auth::Config.const_set(:Hooks, Module.new) unless Auth::Config.const_defined?(:Hooks, false)

# Load the actual production module
require_relative '../../../config/hooks/omniauth'

RSpec.describe 'OmniAuth hooks' do
  describe '_account_from_omniauth email normalization' do
    # ==========================================================================
    # Email Normalization Logic Tests
    # ==========================================================================
    #
    # These tests verify the normalization logic used by _account_from_omniauth:
    #   normalized_email = omniauth_email.to_s.strip.downcase
    #   _account_from_login(normalized_email)
    #
    # The method normalizes the IdP-provided email before account lookup.

    # Simulates the email normalization logic from the _account_from_omniauth hook.
    # Canonical implementation: OT::Utils.normalize_email
    # Inlined here to test the specific chain the OmniAuth hook uses.
    def normalize_email(omniauth_email)
      omniauth_email.to_s.strip.unicode_normalize(:nfc).downcase(:fold)
    end

    describe 'email normalization behavior' do
      context 'with uppercase email from IdP' do
        it 'normalizes USER@EXAMPLE.COM to user@example.com' do
          expect(normalize_email('USER@EXAMPLE.COM')).to eq('user@example.com')
        end

        it 'normalizes ADMIN@COMPANY.ORG to admin@company.org' do
          expect(normalize_email('ADMIN@COMPANY.ORG')).to eq('admin@company.org')
        end
      end

      context 'with mixed case email from IdP' do
        it 'normalizes User@Example.COM to user@example.com' do
          expect(normalize_email('User@Example.COM')).to eq('user@example.com')
        end

        it 'normalizes JohnDoe@MyCompany.Com to johndoe@mycompany.com' do
          expect(normalize_email('JohnDoe@MyCompany.Com')).to eq('johndoe@mycompany.com')
        end
      end

      context 'with whitespace in email from IdP' do
        it 'trims leading spaces' do
          expect(normalize_email('  user@example.com')).to eq('user@example.com')
        end

        it 'trims trailing spaces' do
          expect(normalize_email('user@example.com  ')).to eq('user@example.com')
        end

        it 'trims both leading and trailing spaces' do
          expect(normalize_email('  user@example.com  ')).to eq('user@example.com')
        end

        it 'handles tabs at boundaries' do
          expect(normalize_email("\tuser@example.com\t")).to eq('user@example.com')
        end

        it 'handles newlines at boundaries' do
          expect(normalize_email("\nuser@example.com\n")).to eq('user@example.com')
        end
      end

      context 'with combined case and whitespace issues' do
        it 'normalizes "  USER@EXAMPLE.COM  " to "user@example.com"' do
          expect(normalize_email('  USER@EXAMPLE.COM  ')).to eq('user@example.com')
        end

        it 'normalizes "\t User@Example.COM \n" to "user@example.com"' do
          expect(normalize_email("\t User@Example.COM \n")).to eq('user@example.com')
        end
      end

      # ========================================================================
      # Unicode Email Normalization (Issue #2843)
      # ========================================================================
      # IdPs may return emails with international characters in various forms.
      # NFC normalization and :fold case folding ensure consistent matching.
      context 'with Unicode/international email addresses' do
        it 'normalizes Spanish ñ uppercase to lowercase' do
          expect(normalize_email('SEÑOR@EXAMPLE.COM')).to eq('señor@example.com')
        end

        it 'normalizes accented characters (É -> é)' do
          expect(normalize_email('CAFÉ@EXAMPLE.COM')).to eq('café@example.com')
        end

        it 'applies Unicode case folding for German sharp S (ẞ -> ss)' do
          # Per Unicode case folding rules, uppercase ẞ folds to "ss"
          expect(normalize_email('STRAẞE@EXAMPLE.COM')).to eq('strasse@example.com')
        end

        it 'normalizes Greek uppercase letters' do
          expect(normalize_email('ΕΛΛΗΝΙΚΆ@EXAMPLE.COM')).to eq('ελληνικά@example.com')
        end

        it 'normalizes Cyrillic uppercase letters' do
          expect(normalize_email('ПРИВЕТ@EXAMPLE.COM')).to eq('привет@example.com')
        end

        it 'applies NFC normalization (decomposed -> composed)' do
          # NFD: e + combining acute accent
          # NFC: single é codepoint
          nfd_email = "cafe\u0301@example.com"
          nfc_email = "caf\u00e9@example.com"
          expect(normalize_email(nfd_email)).to eq(nfc_email)
        end

        it 'handles combined Unicode case and whitespace' do
          expect(normalize_email('  SEÑOR@EXAMPLE.COM  ')).to eq('señor@example.com')
        end
      end
    end

    # ==========================================================================
    # Edge Case Handling Tests
    # ==========================================================================

    describe 'edge case handling' do
      context 'with nil omniauth_email' do
        it 'returns empty string (safe for lookup)' do
          result = normalize_email(nil)
          expect(result).to eq('')
        end

        it 'does not raise an error' do
          expect { normalize_email(nil) }.not_to raise_error
        end
      end

      context 'with empty string omniauth_email' do
        it 'returns empty string' do
          expect(normalize_email('')).to eq('')
        end
      end

      context 'with whitespace-only omniauth_email' do
        it 'returns empty string for spaces only' do
          expect(normalize_email('   ')).to eq('')
        end

        it 'returns empty string for tabs only' do
          expect(normalize_email("\t\t")).to eq('')
        end
      end

      context 'with non-string input' do
        it 'converts integer to string and normalizes' do
          # Edge case: unlikely but defensive
          expect(normalize_email(12345)).to eq('12345')
        end

        it 'converts symbol to string and normalizes' do
          expect(normalize_email(:test)).to eq('test')
        end
      end
    end

    # ==========================================================================
    # Account Lookup Simulation Tests
    # ==========================================================================
    #
    # These tests verify the complete flow: normalize email then find account.

    describe 'account lookup with normalized email' do
      # Simulates a simple account store keyed by lowercase email
      let(:accounts_store) do
        {
          'user@example.com' => { id: 1, email: 'user@example.com' },
          'admin@company.org' => { id: 2, email: 'admin@company.org' },
          'test@domain.io' => { id: 3, email: 'test@domain.io' },
        }
      end

      # Simulates _account_from_login behavior
      def find_account_by_email(normalized_email)
        accounts_store[normalized_email]
      end

      # Simulates the full _account_from_omniauth method AFTER the H-3 fix and the
      # #3840 Phase 3 sign-in interstitial.
      #
      # SECURITY (H-3): the production hook no longer returns an existing account
      # for auto-linking by email — that is the account-takeover vector. When an
      # existing account matches the normalized IdP email, the hook either:
      #   - (Phase 3) mints a single-use challenge and `redirect`s to the sign-in
      #     interstitial (/link-sso/:token) IFF the account HAS a password — the
      #     user proves ownership by re-entering it before any bind; or
      #   - (SSO-only, no password) logs, sets an error flash, and `redirect`s to
      #     account_exists_link_required.
      # Both HALT the callback (Roda throw :halt) so create_omniauth_identity never
      # links the caller's (provider, uid) by email. We can't redirect in this
      # pure-logic harness, so we model the halt as a marker carrying the redirect
      # target. Only a genuinely new email returns nil (JIT create).
      #
      # HONESTY: this is a REIMPLEMENTATION of the decision boundary — it does NOT
      # drive the production `_account_from_omniauth`. End-to-end coverage of the
      # interstitial + H-3 halt lives in
      # apps/web/auth/spec/integration/full/omniauth_signin_interstitial_spec.rb;
      # these unit assertions verify the intended decision logic only.
      #
      # `has_password:` models "does the located account have a password hash",
      # which the production hook derives from a direct password_hash_table lookup
      # (has_password? is unusable on the unauthenticated path). `tenant_domain_id:`
      # models session[:validated_omniauth_domain_id] — non-nil on a TENANT callback.
      # The interstitial is PLATFORM-only: on the tenant surface the mint branch's
      # platform-surface guard is skipped, so even a password account keeps the H-3
      # refusal (Finding 1 — closes the tenant-surface password-guessing oracle).
      def account_from_omniauth(omniauth_email, has_password: false, tenant_domain_id: nil)
        normalized_email = normalize_email(omniauth_email)
        existing         = find_account_by_email(normalized_email)
        platform_surface = tenant_domain_id.nil?

        if existing
          return { interstitial: true, redirect: '/link-sso/<token>' } if has_password && platform_surface

          # The two surfaces refuse with DIFFERENT codes: the platform copy points
          # at Connected Identities unconditionally; the tenant copy can only
          # offer it to users who can sign in on that host (authenticated
          # Connect, #3849) and otherwise routes to an org-owner invite.
          return { refused: true, redirect: '/signin?auth_error=tenant_sso_link_unavailable' } unless platform_surface

          return { refused: true, redirect: '/signin?auth_error=account_exists_link_required' }
        end

        nil
      end

      context 'with existing account (refuses SSO auto-link by email)' do
        # These assertions are the INVERSION of the pre-fix behavior, which
        # returned the existing account by email and let Rodauth link+login.

        it 'refuses when IdP returns uppercase email matching an existing account' do
          result = account_from_omniauth('USER@EXAMPLE.COM')
          expect(result).to include(refused: true)
          expect(result[:redirect]).to eq('/signin?auth_error=account_exists_link_required')
        end

        it 'refuses when IdP returns mixed case email matching an existing account' do
          result = account_from_omniauth('User@Example.COM')
          expect(result).to include(refused: true)
        end

        it 'refuses when IdP returns email with whitespace matching an existing account' do
          result = account_from_omniauth('  user@example.com  ')
          expect(result).to include(refused: true)
        end

        it 'refuses with combined case and whitespace issues' do
          result = account_from_omniauth('  ADMIN@COMPANY.ORG  ')
          expect(result).to include(refused: true)
        end

        it 'never returns the existing account record (no auto-link)' do
          result = account_from_omniauth('USER@EXAMPLE.COM')
          # Pre-fix this returned { id: 1, email: 'user@example.com' }.
          expect(result).not_to include(:id)
          expect(result).not_to include(:email)
        end
      end

      # ======================================================================
      # H-3 account-takeover path
      # ======================================================================
      #
      # Victim already holds a password account for victim@x.com. An attacker
      # controls an IdP that emits victim@x.com under a NEW (provider, uid) that
      # has never been linked. Pre-fix, the hook returned the victim's account,
      # Rodauth linked the attacker's identity and logged them in as the victim.
      # Post-fix, the hook refuses and redirects to account_exists_link_required.
      #
      # NOTE: the full "NO new account_identities row / NOT logged in" assertions
      # require a real Rodauth callback. That end-to-end coverage does NOT yet
      # exist — the production hook's redirect/halt path is currently unverified by
      # any full-mode integration spec (follow-up filed). The block below models the
      # decision boundary in isolation only; it does NOT exercise the real hook.
      context 'account takeover: SSO email matches a pre-existing password account' do
        let(:accounts_store) do
          { 'victim@x.com' => { id: 42, email: 'victim@x.com' } }
        end

        it 'refuses to auto-link and redirects to account_exists_link_required' do
          # Attacker's IdP returns the victim's email under a new identity.
          result = account_from_omniauth('victim@x.com')
          expect(result).to include(refused: true)
          expect(result[:redirect]).to eq('/signin?auth_error=account_exists_link_required')
        end

        it 'does not surface the victim account for linking' do
          result = account_from_omniauth('VICTIM@X.COM')
          expect(result).not_to include(id: 42)
        end
      end

      # ======================================================================
      # #3840 Phase 3 — password-holding account diverts to the interstitial
      # ======================================================================
      #
      # The decision split H-3 gained: an existing account that HAS a password is
      # not dead-ended. The hook mints a single-use challenge and redirects to the
      # sign-in interstitial, where the EXISTING password is verified before any
      # bind. An SSO-only account (no password) keeps the H-3 refusal. Either way
      # the located account is NEVER returned for auto-link-by-email.
      context 'existing account WITH a password (Phase 3 interstitial)' do
        it 'redirects to the sign-in interstitial instead of the H-3 refusal' do
          result = account_from_omniauth('user@example.com', has_password: true)
          expect(result).to include(interstitial: true)
          expect(result[:redirect]).to match(%r{^/link-sso/})
          expect(result).not_to include(refused: true)
        end

        it 'diverts regardless of IdP email casing (same normalization)' do
          result = account_from_omniauth('USER@EXAMPLE.COM', has_password: true)
          expect(result).to include(interstitial: true)
        end

        it 'still never surfaces the located account record (no auto-link)' do
          result = account_from_omniauth('user@example.com', has_password: true)
          expect(result).not_to include(:id)
          expect(result).not_to include(:email)
        end
      end

      context 'existing account WITHOUT a password (SSO-only keeps H-3)' do
        it 'refuses to the account_exists_link_required redirect' do
          result = account_from_omniauth('user@example.com', has_password: false)
          expect(result).to include(refused: true)
          expect(result[:redirect]).to eq('/signin?auth_error=account_exists_link_required')
          expect(result).not_to include(:interstitial)
        end
      end

      # Finding 1 (adversarial review): an unauthenticated TENANT callback whose
      # asserted email matches a PASSWORD-holding platform account must NOT get the
      # interstitial — the mint branch is platform-only, so it falls through to the
      # unchanged H-3 refusal. Without the guard this is a tenant-controlled,
      # un-lockable password-guessing oracle against arbitrary platform accounts.
      context 'existing password account on the TENANT surface (Finding 1: no interstitial)' do
        it 'keeps the H-3 refusal — the interstitial is platform-only' do
          result = account_from_omniauth('user@example.com', has_password: true, tenant_domain_id: 'domain-123')
          expect(result).to include(refused: true)
          expect(result[:redirect]).to eq('/signin?auth_error=tenant_sso_link_unavailable')
          expect(result).not_to include(:interstitial)
        end

        it 'still refuses an SSO-only account on the tenant surface' do
          result = account_from_omniauth('user@example.com', has_password: false, tenant_domain_id: 'domain-123')
          expect(result).to include(refused: true)
          expect(result).not_to include(:interstitial)
        end
      end

      context 'with non-existing account' do
        it 'returns nil for unknown email (allows account creation flow)' do
          account = account_from_omniauth('newuser@example.com')
          expect(account).to be_nil
        end

        it 'returns nil for unknown email with different casing' do
          account = account_from_omniauth('NEWUSER@EXAMPLE.COM')
          expect(account).to be_nil
        end
      end

      context 'with edge case inputs' do
        it 'returns nil for empty omniauth_email' do
          account = account_from_omniauth('')
          expect(account).to be_nil
        end

        it 'returns nil for nil omniauth_email' do
          account = account_from_omniauth(nil)
          expect(account).to be_nil
        end

        it 'does not crash with whitespace-only email' do
          expect { account_from_omniauth('   ') }.not_to raise_error
          expect(account_from_omniauth('   ')).to be_nil
        end
      end
    end

    # ==========================================================================
    # Security Consideration Tests
    # ==========================================================================

    describe 'security considerations' do
      it 'email comparison is case-insensitive (prevents duplicate accounts)' do
        # Without normalization, USER@example.com and user@example.com
        # would be treated as different accounts in case-sensitive stores
        email_from_idp = 'USER@EXAMPLE.COM'
        stored_email = 'user@example.com'

        normalized = normalize_email(email_from_idp)
        expect(normalized).to eq(stored_email)
      end

      it 'whitespace stripping prevents bypass via padding' do
        # Attacker might try to create account with padded email
        email_from_idp = '  user@example.com'
        stored_email = 'user@example.com'

        normalized = normalize_email(email_from_idp)
        expect(normalized).to eq(stored_email)
      end

      it 'preserves email structure (no mid-string modifications)' do
        # Normalization should only affect case and boundary whitespace
        email = 'user.name+tag@sub.domain.com'
        expect(normalize_email(email)).to eq('user.name+tag@sub.domain.com')
      end

      it 'preserves valid special characters in local part' do
        # RFC 5321 allows various characters in local part
        email = "user!#$%&'*+-/=?^_`{|}~@example.com"
        expect(normalize_email(email)).to eq("user!#$%&'*+-/=?^_`{|}~@example.com")
      end
    end
  end

  # ==========================================================================
  # #3836: trusted-provider email-linking escape hatch
  # ==========================================================================
  #
  # WHAT THIS TESTS:
  #   The decision boundary added to _account_from_omniauth: when the operator
  #   has declared a provider trusted (trust flag on) AND we are on the PLATFORM
  #   path (session[:validated_omniauth_domain_id] is nil — no tenant callback),
  #   an existing account located by email is RETURNED for auto-linking instead
  #   of being refused by H-3.
  #
  # HONESTY: like the H-3 block above, this is a REIMPLEMENTATION of the
  # decision boundary — it does NOT drive the production _account_from_omniauth
  # (which needs a real Rodauth callback + datastore). It mirrors the exact
  # gate order in the hook: existing && platform-path && trust-flag && no
  # email_verified hold -> link.
  # End-to-end coverage of the return/upsert path is a follow-up.
  describe '#3836 trusted-provider email linking (decision boundary)' do
    let(:accounts_store) do
      { 'user@example.com' => { id: 1, email: 'user@example.com' } }
    end

    def normalize_email(omniauth_email)
      omniauth_email.to_s.strip.unicode_normalize(:nfc).downcase(:fold)
    end

    def find_account_by_email(normalized_email)
      accounts_store[normalized_email]
    end

    # Mirrors the production gate order in _account_from_omniauth:
    #   1. trust-link (existing && platform path && trust flag on && no
    #      email_verified hold, #4688) -> account
    #   2. H-3 refusal (existing) -> refused/redirect
    #   3. new email -> nil (JIT create)
    #
    # `tenant_domain_id` models session[:validated_omniauth_domain_id]: nil on
    # the platform path, set on a tenant callback. `hold` models the return of
    # email_verification_hold: nil, 'idp_unverified' or 'claim_unreadable'.
    def account_from_omniauth(omniauth_email, trust_flag:, tenant_domain_id: nil, hold: nil)
      normalized_email = normalize_email(omniauth_email)
      existing         = find_account_by_email(normalized_email)

      if existing && tenant_domain_id.nil? && trust_flag && hold.nil?
        return { linked: true, account: existing }
      end

      if existing
        return { refused: true, redirect: '/signin?auth_error=tenant_sso_link_unavailable' } if tenant_domain_id
        return { refused: true, redirect: '/signin?auth_error=account_exists_link_required' }
      end

      nil
    end

    context 'trust flag ON, platform path, existing account' do
      it 'returns the located account for auto-linking (not a refusal)' do
        result = account_from_omniauth('user@example.com', trust_flag: true)
        expect(result).to include(linked: true)
        expect(result[:account]).to eq(id: 1, email: 'user@example.com')
      end

      it 'links regardless of IdP email casing (uses the same normalization)' do
        result = account_from_omniauth('USER@EXAMPLE.COM', trust_flag: true)
        expect(result).to include(linked: true)
      end
    end

    context 'trust flag ON, platform path, email_verified hold (#4688)' do
      it 'refuses on an explicit email_verified: false' do
        result = account_from_omniauth('user@example.com', trust_flag: true, hold: 'idp_unverified')
        expect(result).to include(refused: true)
        expect(result[:redirect]).to eq('/signin?auth_error=account_exists_link_required')
        expect(result).not_to include(:linked)
      end

      it 'refuses when the claim could not be read' do
        result = account_from_omniauth('user@example.com', trust_flag: true, hold: 'claim_unreadable')
        expect(result).to include(refused: true)
        expect(result).not_to include(:linked)
      end

      it 'still returns nil (JIT create) for a new email' do
        expect(account_from_omniauth('new@example.com', trust_flag: true, hold: 'idp_unverified')).to be_nil
      end
    end

    context 'trust flag ON, TENANT path (validated_omniauth_domain_id set)' do
      it 'still refuses — the flag never applies to the multi-tenant surface' do
        result = account_from_omniauth(
          'user@example.com', trust_flag: true, tenant_domain_id: 'dom_abc123'
        )
        expect(result).to include(refused: true)
        expect(result[:redirect]).to eq('/signin?auth_error=tenant_sso_link_unavailable')
        expect(result).not_to include(:linked)
      end
    end

    context 'trust flag OFF (unchanged H-3 behavior)' do
      it 'refuses on the platform path' do
        result = account_from_omniauth('user@example.com', trust_flag: false)
        expect(result).to include(refused: true)
        expect(result).not_to include(:linked)
      end

      it 'refuses on the tenant path' do
        result = account_from_omniauth(
          'user@example.com', trust_flag: false, tenant_domain_id: 'dom_abc123'
        )
        expect(result).to include(refused: true)
      end
    end

    context 'genuinely new email (JIT create), regardless of trust flag' do
      it 'returns nil when the trust flag is ON' do
        expect(account_from_omniauth('new@example.com', trust_flag: true)).to be_nil
      end

      it 'returns nil when the trust flag is OFF' do
        expect(account_from_omniauth('new@example.com', trust_flag: false)).to be_nil
      end
    end
  end

  # ==========================================================================
  # only_json? Override Tests
  # ==========================================================================
  #
  # The OmniAuth hook overrides only_json? to return false for OmniAuth routes.
  # This is required because OmniAuth uses browser redirects from IdPs, not JSON.

  describe 'only_json? override for OmniAuth routes' do
    let(:omniauth_prefix) { '/auth/sso' }

    # Simulates the only_json? override logic
    def only_json?(request_path:, omniauth_prefix:, default_json_mode: true)
      # The hook uses trailing slash to avoid matching unrelated paths.
      # Match /auth/sso/ prefix OR exact /auth/sso match.
      is_sso_route = request_path.start_with?("#{omniauth_prefix}/") || request_path == omniauth_prefix
      if is_sso_route
        false
      else
        default_json_mode
      end
    end

    context 'OmniAuth callback routes' do
      it 'returns false for /auth/sso/oidc/callback' do
        result = only_json?(
          request_path: '/auth/sso/oidc/callback',
          omniauth_prefix: omniauth_prefix,
        )
        expect(result).to be false
      end

      it 'returns false for /auth/sso/google/callback' do
        result = only_json?(
          request_path: '/auth/sso/google/callback',
          omniauth_prefix: omniauth_prefix,
        )
        expect(result).to be false
      end

      it 'returns false for /auth/sso/github/callback' do
        result = only_json?(
          request_path: '/auth/sso/github/callback',
          omniauth_prefix: omniauth_prefix,
        )
        expect(result).to be false
      end
    end

    context 'OmniAuth initiation routes' do
      it 'returns false for /auth/sso/oidc' do
        result = only_json?(
          request_path: '/auth/sso/oidc',
          omniauth_prefix: omniauth_prefix,
        )
        expect(result).to be false
      end
    end

    context 'non-OmniAuth routes' do
      it 'returns true for /auth/login when JSON mode is enabled' do
        result = only_json?(
          request_path: '/auth/login',
          omniauth_prefix: omniauth_prefix,
          default_json_mode: true,
        )
        expect(result).to be true
      end

      it 'returns true for /auth/signup when JSON mode is enabled' do
        result = only_json?(
          request_path: '/auth/signup',
          omniauth_prefix: omniauth_prefix,
          default_json_mode: true,
        )
        expect(result).to be true
      end

      it 'returns true for /auth/webauthn-login when JSON mode is enabled' do
        result = only_json?(
          request_path: '/auth/webauthn-login',
          omniauth_prefix: omniauth_prefix,
          default_json_mode: true,
        )
        expect(result).to be true
      end

      it 'returns false for /auth/login when JSON mode is disabled' do
        result = only_json?(
          request_path: '/auth/login',
          omniauth_prefix: omniauth_prefix,
          default_json_mode: false,
        )
        expect(result).to be false
      end
    end

    context 'edge cases' do
      it 'handles exact prefix match' do
        result = only_json?(
          request_path: '/auth/sso',
          omniauth_prefix: omniauth_prefix,
        )
        expect(result).to be false
      end

      it 'does not match partial prefix (auth/ss)' do
        result = only_json?(
          request_path: '/auth/ss',
          omniauth_prefix: omniauth_prefix,
          default_json_mode: true,
        )
        expect(result).to be true
      end

      it 'does not match different path with similar prefix' do
        result = only_json?(
          request_path: '/auth/sso-like/callback',
          omniauth_prefix: omniauth_prefix,
          default_json_mode: true,
        )
        # With trailing slash check, /auth/sso-like does NOT match /auth/sso/
        expect(result).to be true
      end
    end
  end

  # ==========================================================================
  # Domain Validation Tests (before_omniauth_create_account)
  # ==========================================================================
  #
  # Tests for the allowed_signup_domains enforcement in SSO signup flow.
  # See also: spec/unit/omniauth_domain_validation_spec.rb for deeper coverage.

  describe 'before_omniauth_create_account domain validation' do
    # Simulates the domain extraction and validation logic
    def extract_domain(email)
      email_str = email.to_s.strip.downcase
      parts = email_str.split('@')
      return nil if parts.length != 2 || parts.last.to_s.empty?

      parts.last
    end

    def domain_allowed?(email_domain, allowed_domains)
      return true if allowed_domains.nil? || allowed_domains.empty?

      normalized_domains = allowed_domains.compact.map(&:downcase)
      normalized_domains.include?(email_domain.to_s.downcase)
    end

    context 'email parsing for domain extraction' do
      it 'extracts domain from valid email' do
        expect(extract_domain('user@company.com')).to eq('company.com')
      end

      it 'normalizes case when extracting domain' do
        expect(extract_domain('User@COMPANY.COM')).to eq('company.com')
      end

      it 'strips whitespace before extraction' do
        expect(extract_domain('  user@company.com  ')).to eq('company.com')
      end

      it 'returns nil for email without @' do
        expect(extract_domain('usercompany.com')).to be_nil
      end

      it 'returns nil for email with empty domain' do
        expect(extract_domain('user@')).to be_nil
      end

      it 'returns nil for email with multiple @' do
        expect(extract_domain('user@foo@bar.com')).to be_nil
      end

      it 'returns nil for nil input' do
        expect(extract_domain(nil)).to be_nil
      end

      it 'returns nil for empty string' do
        expect(extract_domain('')).to be_nil
      end
    end

    context 'domain allowlist checking' do
      context 'with no restrictions (empty/nil config)' do
        it 'allows any domain when config is nil' do
          expect(domain_allowed?('random.com', nil)).to be true
        end

        it 'allows any domain when config is empty array' do
          expect(domain_allowed?('random.com', [])).to be true
        end
      end

      context 'with single domain restriction' do
        let(:allowed_domains) { ['company.com'] }

        it 'allows exact domain match' do
          expect(domain_allowed?('company.com', allowed_domains)).to be true
        end

        it 'allows case-insensitive match' do
          expect(domain_allowed?('COMPANY.COM', allowed_domains)).to be true
        end

        it 'rejects different domain' do
          expect(domain_allowed?('other.com', allowed_domains)).to be false
        end

        it 'rejects subdomain' do
          expect(domain_allowed?('sub.company.com', allowed_domains)).to be false
        end
      end

      context 'with multiple domain restrictions' do
        let(:allowed_domains) { ['company.com', 'subsidiary.com', 'partner.org'] }

        it 'allows first domain' do
          expect(domain_allowed?('company.com', allowed_domains)).to be true
        end

        it 'allows second domain' do
          expect(domain_allowed?('subsidiary.com', allowed_domains)).to be true
        end

        it 'allows third domain' do
          expect(domain_allowed?('partner.org', allowed_domains)).to be true
        end

        it 'rejects unlisted domain' do
          expect(domain_allowed?('attacker.com', allowed_domains)).to be false
        end
      end

      context 'with mixed case in allowed domains' do
        let(:allowed_domains) { ['COMPANY.com', 'Subsidiary.COM'] }

        it 'matches lowercase domain against mixed case config' do
          expect(domain_allowed?('company.com', allowed_domains)).to be true
        end

        it 'matches uppercase domain against mixed case config' do
          expect(domain_allowed?('SUBSIDIARY.COM', allowed_domains)).to be true
        end
      end

      context 'edge cases in allowed domains array' do
        it 'handles nil values in array' do
          allowed = ['company.com', nil, 'partner.com']
          expect(domain_allowed?('company.com', allowed)).to be true
          expect(domain_allowed?('partner.com', allowed)).to be true
        end
      end
    end

    context 'error responses' do
      it 'uses generic error message for domain rejection' do
        # The hook returns: "Your email domain is not authorized for SSO signup"
        # This is intentionally vague to avoid revealing allowed domains
        error_message = 'Your email domain is not authorized for SSO signup'

        expect(error_message).not_to include('company.com')
        expect(error_message).not_to match(/allowed|permitted|valid/i)
      end

      it 'uses specific error message for invalid email format' do
        error_message = 'Invalid email address from identity provider'

        expect(error_message).to include('Invalid')
        expect(error_message).to include('identity provider')
      end
    end
  end

  # ==========================================================================
  # Module Interface Tests
  # ==========================================================================

  describe 'Auth::Config::Hooks::OmniAuth module' do
    # Path: spec/config/hooks/ -> config/hooks/
    # Go up 3 levels (hooks -> config -> spec) then into config/hooks
    let(:omniauth_file) { File.expand_path('../../../config/hooks/omniauth.rb', __dir__) }

    it 'module file exists' do
      expect(File.exist?(omniauth_file)).to be true
    end

    it 'defines configure class method' do
      expect(Auth::Config::Hooks::OmniAuth).to respond_to(:configure)
    end

    it 'configure accepts one argument (auth object)' do
      expect(Auth::Config::Hooks::OmniAuth.method(:configure).arity).to eq(1)
    end

    # The failure hook logs the strategy gem's exception message, which is
    # built from provider responses an unauthenticated client can shape
    # (ruby-saml embeds the unsigned StatusMessage verbatim). One line,
    # bounded, valid encoding — and never empty, so the log field is stable.
    describe '.loggable_failure_message' do
      let(:hooks) { Auth::Config::Hooks::OmniAuth }

      it 'bounds the message' do
        expect(hooks.loggable_failure_message('A' * 10_000).length).to eq(hooks::FAILURE_MESSAGE_MAX)
      end

      it 'flattens newlines and control characters so a message cannot forge log lines' do
        expect(hooks.loggable_failure_message("bad\n[login_success] forged\r\n\tx")).to eq('bad [login_success] forged x')
      end

      it 'scrubs invalid encoding' do
        expect(hooks.loggable_failure_message("ok\xff".dup.force_encoding('UTF-8'))).to eq('ok?')
      end

      [nil, '', "  \n"].each do |blank|
        it "substitutes a fixed placeholder for #{blank.inspect}" do
          expect(hooks.loggable_failure_message(blank)).to eq('No error message')
        end
      end

      it 'passes an ordinary message through' do
        expect(hooks.loggable_failure_message('Invalid Audience')).to eq('Invalid Audience')
      end
    end
  end

  # ==========================================================================
  # after_omniauth_create_account operations
  # ==========================================================================
  #
  # Integration tests for EnsureCustomerForAccount and EnsureDefaultWorkspace operations
  # are in: spec/integration/omniauth_account_creation_spec.rb
  #
  # These operations are tested with real database/Redis operations to verify:
  # - Customer creation with correct attributes (email, role, verified)
  # - Account linking via external_id
  # - Organization creation with is_default flag
  # - Idempotency guarantees
  #

  # ==========================================================================
  # Issuer-scoped identity lookup (#3840 Phase 0 / #3838 item 5)
  # ==========================================================================
  #
  # Unlike the pure-logic REIMPLEMENTATIONS elsewhere in this file, this block
  # drives the SHIPPED production functions in
  # Auth::Config::Features::OmniAuth against an in-memory SQLite dataset (real
  # Sequel queries + a real UPDATE for the lazy upgrade). This is the item-5
  # cross-tenant takeover regression coverage.
  describe 'issuer-scoped identity lookup (Auth::Config::Features::OmniAuth)' do
    before(:all) do
      require 'sequel'
      # Drives real code; the feature file only pulls in OmniAuth strategy gems
      # at require time (no app boot, no DB connection).
      require_relative '../../../config/features/omniauth'
    end

    let(:feature) { Auth::Config::Features::OmniAuth }

    # Fresh in-memory schema mirroring migration 008 / create_omniauth_tables.
    let(:db) do
      d = Sequel.sqlite
      d.create_table(:account_identities) do
        primary_key :id, type: :Bignum
        Integer :account_id, null: false
        String :provider, null: false
        String :issuer, null: false, default: ''
        String :uid, null: false
        index %i[provider issuer uid], unique: true
      end
      d
    end
    let(:ds) { db[:account_identities] }
    let(:cols) { { id_col: :id, provider_col: :provider, uid_col: :uid, issuer_col: :issuer } }

    describe '.resolve_issuer' do
      it 'prefers the strategy option issuer (authoritative)' do
        result = feature.resolve_issuer(
          strategy_options: { issuer: 'https://idp-a.example' },
          provider: 'oidc', oidc_route_name: 'oidc', env_oidc_issuer: 'https://env.example',
        )
        expect(result).to eq('https://idp-a.example')
      end

      it 'falls back to ENV OIDC_ISSUER for a discovery (OIDC) strategy' do
        result = feature.resolve_issuer(
          strategy_options: { discovery: true },
          provider: 'oidc', oidc_route_name: 'oidc', env_oidc_issuer: 'https://env.example',
        )
        expect(result).to eq('https://env.example')
      end

      it 'falls back to ENV OIDC_ISSUER when provider matches the OIDC route name' do
        result = feature.resolve_issuer(
          strategy_options: nil,
          provider: 'oidc', oidc_route_name: 'oidc', env_oidc_issuer: 'https://env.example',
        )
        expect(result).to eq('https://env.example')
      end

      it 'returns the "" sentinel for non-OIDC providers (never nil)' do
        result = feature.resolve_issuer(
          strategy_options: {},
          provider: 'github', oidc_route_name: 'oidc', env_oidc_issuer: 'https://env.example',
        )
        expect(result).to eq('')
      end

      it 'returns the "" sentinel when no issuer is resolvable' do
        result = feature.resolve_issuer(
          strategy_options: { issuer: '' },
          provider: 'github', oidc_route_name: 'oidc', env_oidc_issuer: nil,
        )
        expect(result).to eq('')
      end

      # Entra ID exposes :tenant_id (not :issuer) in strategy options, so the
      # option branch misses; the validated `iss` claim from the id-token
      # (extra.raw_info) is the tenant-distinguishing issuer. Without this,
      # every Entra tenant collapses to '' (#3838 item 5 regression).
      it 'uses the token iss claim when the strategy exposes no issuer option (Entra)' do
        result = feature.resolve_issuer(
          strategy_options: { tenant_id: 'tenant-guid' },
          provider: 'entra', oidc_route_name: 'oidc', env_oidc_issuer: nil,
          token_issuer: 'https://login.microsoftonline.com/tenant-guid/v2.0',
        )
        expect(result).to eq('https://login.microsoftonline.com/tenant-guid/v2.0')
      end

      it 'distinguishes two Entra tenants by their token iss' do
        opts = { strategy_options: { tenant_id: 'x' }, provider: 'entra',
                 oidc_route_name: 'oidc', env_oidc_issuer: nil }
        a = feature.resolve_issuer(**opts, token_issuer: 'https://login.microsoftonline.com/aaa/v2.0')
        b = feature.resolve_issuer(**opts, token_issuer: 'https://login.microsoftonline.com/bbb/v2.0')
        expect(a).not_to eq(b)
      end

      it 'prefers the strategy option issuer over the token iss' do
        result = feature.resolve_issuer(
          strategy_options: { issuer: 'https://discovery.example' },
          provider: 'oidc', oidc_route_name: 'oidc', env_oidc_issuer: nil,
          token_issuer: 'https://token.example',
        )
        expect(result).to eq('https://discovery.example')
      end

      it 'ignores a blank token iss and falls through to the sentinel' do
        result = feature.resolve_issuer(
          strategy_options: { tenant_id: 'x' },
          provider: 'entra', oidc_route_name: 'oidc', env_oidc_issuer: nil,
          token_issuer: '',
        )
        expect(result).to eq('')
      end

      # ----------------------------------------------------------------
      # SAML (#4450): decided first and alone. `issuer` is ruby-saml's alias
      # for OUR SP EntityID, raw_info keys are IdP-chosen attribute names, and
      # the '' sentinel is ACCEPTED on the platform surface — so for a SAML
      # strategy none of the ordinary sources may be consulted.
      # ----------------------------------------------------------------
      context 'with a SAML strategy' do
        let(:hostile) do
          {
            strategy_options: { issuer: 'https://ots.example.com/auth/sso/saml/metadata', discovery: true },
            provider: 'oidc', oidc_route_name: 'oidc', env_oidc_issuer: 'https://env.example',
            token_issuer: 'https://attacker-named-attribute.example',
            saml_strategy: true,
          }
        end

        it 'returns the validated IdP EntityID and nothing else' do
          result = feature.resolve_issuer(**hostile, saml_issuer: 'https://idp.example.com/saml/metadata')
          expect(result).to eq('https://idp.example.com/saml/metadata')
        end

        it 'returns it byte-for-byte (URN EntityIDs, no normalization)' do
          expect(feature.resolve_issuer(**hostile, saml_issuer: 'urn:Example:IdP')).to eq('urn:Example:IdP')
        end

        # A SAML EntityID is an unauthenticated name a tenant admin asserts
        # alongside their own certificate, so a tenant identity is keyed on
        # the EntityID scoped to the domain that pinned the certificate —
        # never on the bare EntityID a platform row (or another tenant's)
        # would share. See Onetime::SsoProvider::Saml.tenant_issuer.
        context 'on a tenant callback (saml_scope_domain_id present)' do
          it 'scopes the EntityID to the validated domain' do
            result = feature.resolve_issuer(
              **hostile, saml_issuer: 'https://idp.example.com/saml/metadata', saml_scope_domain_id: 'cd_abc123',
            )
            expect(result).to eq('cd_abc123|https://idp.example.com/saml/metadata')
            expect(result).to eq(
              Onetime::SsoProvider::Saml.tenant_issuer('cd_abc123', 'https://idp.example.com/saml/metadata'),
            )
          end

          it 'adds the ownership generation once the domain has changed organization' do
            args = { **hostile, saml_issuer: 'urn:Example:IdP', saml_scope_domain_id: 'cd_1' }

            expect(feature.resolve_issuer(**args, saml_scope_generation: 0)).to eq('cd_1|urn:Example:IdP')
            expect(feature.resolve_issuer(**args, saml_scope_generation: 2)).to eq('cd_1~2|urn:Example:IdP')
          end

          it 'keeps the EntityID half byte-for-byte' do
            expect(feature.resolve_issuer(**hostile, saml_issuer: ' urn:Example:IdP', saml_scope_domain_id: 'cd_1'))
              .to eq('cd_1| urn:Example:IdP')
          end

          it 'never equals the platform key for the same EntityID' do
            platform = feature.resolve_issuer(**hostile, saml_issuer: 'https://idp.example.com/saml/metadata')
            tenant   = feature.resolve_issuer(
              **hostile, saml_issuer: 'https://idp.example.com/saml/metadata', saml_scope_domain_id: 'cd_1',
            )
            expect(tenant).not_to eq(platform)
          end

          it 'still raises for a blank EntityID' do
            expect { feature.resolve_issuer(**hostile, saml_issuer: '', saml_scope_domain_id: 'cd_1') }
              .to raise_error(feature::SamlIssuerUnresolved)
          end
        end

        [nil, '', '  '].each do |blank|
          it "keys on the bare EntityID when the scope is #{blank.inspect} (platform surface)" do
            expect(feature.resolve_issuer(**hostile, saml_issuer: 'urn:idp', saml_scope_domain_id: blank))
              .to eq('urn:idp')
          end
        end

        [nil, '', "  \t"].each do |blank|
          it "raises instead of falling through when the EntityID is #{blank.inspect}" do
            expect { feature.resolve_issuer(**hostile, saml_issuer: blank) }
              .to raise_error(feature::SamlIssuerUnresolved)
          end
        end

        it 'never yields the sentinel, even with every other source empty' do
          expect do
            feature.resolve_issuer(
              strategy_options: {}, provider: 'saml', oidc_route_name: 'oidc', env_oidc_issuer: nil,
              saml_strategy: true, saml_issuer: nil,
            )
          end.to raise_error(feature::SamlIssuerUnresolved)
        end
      end

      it 'ignores saml_issuer for a non-SAML strategy' do
        result = feature.resolve_issuer(
          strategy_options: {}, provider: 'github', oidc_route_name: 'oidc', env_oidc_issuer: nil,
          saml_strategy: false, saml_issuer: 'https://idp.example.com/saml/metadata',
        )
        expect(result).to eq('')
      end
    end

    describe '.platform_path?' do
      it 'is true when no validated tenant domain is present' do
        expect(feature.platform_path?(nil)).to be true
        expect(feature.platform_path?('')).to be true
      end

      it 'is false on a tenant callback (validated domain present)' do
        expect(feature.platform_path?('domain-123')).to be false
      end
    end

    describe '.lookup_identity' do
      # ITEM-5 REGRESSION: two IdPs (issuers) assert the same sub under the same
      # strategy name. Under the old (provider, uid) key the second collided
      # with the first → takeover. With (provider, issuer, uid) they are two
      # distinct rows and the lookup discriminates by issuer.
      context 'same (provider, uid) with different issuer (item-5)' do
        before do
          ds.insert(account_id: 10, provider: 'oidc', issuer: 'https://idp-a', uid: 'sub-shared')
          ds.insert(account_id: 20, provider: 'oidc', issuer: 'https://idp-b', uid: 'sub-shared')
        end

        it 'stores them as two distinct rows (composite unique permits)' do
          expect(ds.count).to eq(2)
        end

        it 'rejects a true duplicate (provider, issuer, uid)' do
          expect do
            ds.insert(account_id: 99, provider: 'oidc', issuer: 'https://idp-a', uid: 'sub-shared')
          end.to raise_error(Sequel::UniqueConstraintViolation)
        end

        it 'resolves issuer-A to account 10 and issuer-B to account 20 (no cross-bind)' do
          a = feature.lookup_identity(ds: ds, **cols, provider: 'oidc', uid: 'sub-shared',
                                                      resolved_issuer: 'https://idp-a', platform_path: false)
          b = feature.lookup_identity(ds: ds, **cols, provider: 'oidc', uid: 'sub-shared',
                                                      resolved_issuer: 'https://idp-b', platform_path: false)
          expect(a[:account_id]).to eq(10)
          expect(b[:account_id]).to eq(20)
          expect(a[:account_id]).not_to eq(b[:account_id])
        end
      end

      context 'platform grace + lazy upgrade' do
        before { ds.insert(account_id: 30, provider: 'oidc', issuer: '', uid: 'legacy-sub') }

        it 'matches the legacy "" row and upgrades its issuer in the DB' do
          result = feature.lookup_identity(ds: ds, **cols, provider: 'oidc', uid: 'legacy-sub',
                                                           resolved_issuer: 'https://real-idp', platform_path: true)
          expect(result[:account_id]).to eq(30)
          expect(result[:issuer]).to eq('https://real-idp')
          expect(ds.first(account_id: 30)[:issuer]).to eq('https://real-idp')
        end
      end

      context 'tenant path: issuer-exact only (no grace)' do
        before { ds.insert(account_id: 40, provider: 'oidc', issuer: '', uid: 'legacy-sub-2') }

        it 'does NOT match the legacy "" row and leaves it untouched' do
          result = feature.lookup_identity(ds: ds, **cols, provider: 'oidc', uid: 'legacy-sub-2',
                                                           resolved_issuer: 'https://tenant-idp', platform_path: false)
          expect(result).to be_nil
          expect(ds.first(account_id: 40)[:issuer]).to eq('')
        end
      end

      context 'sentinel issuer (non-OIDC) with a legacy "" row on the platform path' do
        before { ds.insert(account_id: 50, provider: 'github', issuer: '', uid: 'gh-1') }

        it 'matches via the exact query without a pointless "" -> "" upgrade' do
          result = feature.lookup_identity(ds: ds, **cols, provider: 'github', uid: 'gh-1',
                                                           resolved_issuer: '', platform_path: true)
          expect(result[:account_id]).to eq(50)
          expect(ds.first(account_id: 50)[:issuer]).to eq('')
        end
      end

      # SECURITY (#4450): SAML never wrote a sentinel row (resolve_issuer
      # raises rather than return '' for it), so a legacy '' row under the
      # SAML route is another protocol's — the `sub` that route name served
      # before SAML_ROUTE_NAME was pointed at it. Gracing it would let an
      # IdP-asserted NameID equal to that old `sub` sign in as, and rebind,
      # that account. The platform path is the ONLY place the grace runs, so
      # it is the path that must refuse SAML. Mirrors the backfill CLI's
      # refusal of saml domains (backfill_issuer_command.rb).
      context 'SAML strategy with a legacy "" row on the platform path' do
        let(:entity_id) { 'https://idp.example.com/saml/metadata' }

        before { ds.insert(account_id: 60, provider: 'saml', issuer: '', uid: 'old-oidc-sub') }

        it 'does NOT grace the row and leaves it untouched' do
          result = feature.lookup_identity(ds: ds, **cols, provider: 'saml', uid: 'old-oidc-sub',
                                                           resolved_issuer: entity_id, platform_path: true,
                                                           saml_strategy: true)
          expect(result).to be_nil
          expect(ds.first(account_id: 60)[:issuer]).to eq('')
        end

        it 'still resolves an exact (provider, EntityID, uid) row' do
          ds.insert(account_id: 61, provider: 'saml', issuer: entity_id, uid: 'old-oidc-sub')

          result = feature.lookup_identity(ds: ds, **cols, provider: 'saml', uid: 'old-oidc-sub',
                                                           resolved_issuer: entity_id, platform_path: true,
                                                           saml_strategy: true)
          expect(result[:account_id]).to eq(61)
          expect(ds.first(account_id: 60)[:issuer]).to eq('')
        end

        # The same row IS graced for the protocol that wrote it: the gate is
        # the strategy class, not the route name.
        it 'is graced by a non-SAML strategy on the same route name' do
          result = feature.lookup_identity(ds: ds, **cols, provider: 'saml', uid: 'old-oidc-sub',
                                                           resolved_issuer: 'https://old-oidc-idp', platform_path: true,
                                                           saml_strategy: false)
          expect(result[:account_id]).to eq(60)
          expect(ds.first(account_id: 60)[:issuer]).to eq('https://old-oidc-idp')
        end
      end
    end

    # ======================================================================
    # The Rodauth wiring, without a Rodauth: configure_issuer_scoped_identities
    # is handed a recorder that installs the auth-class helpers and the three
    # DSL blocks onto a bare host class. What runs is the SHIPPED block bodies.
    # ======================================================================
    describe 'SAML through the wired retrieve / insert / update blocks (#4450)' do
      before(:all) do
        require 'omniauth'
        require 'onetime/sso_provider/request_bound_saml'
      end

      let(:events) { [] }
      let(:logging) do
        recorded = events
        Module.new do
          define_singleton_method(:log_auth_event) { |event, **fields| recorded << [event, fields] }
        end
      end

      let(:host_class) do
        dataset = ds
        klass   = Class.new do
          attr_accessor :omniauth_strategy, :omniauth_extra, :omniauth_provider, :omniauth_uid, :session,
            :account_id, :redirected_to

          define_method(:omniauth_identities_ds) { dataset }

          def omniauth_identities_id_column = :id
          def omniauth_identities_provider_column = :provider
          def omniauth_identities_uid_column = :uid
          def omniauth_identities_account_id_column = :account_id

          def redirect(path)
            @redirected_to = path
            throw :halt
          end
        end

        recorder = Object.new
        recorder.define_singleton_method(:auth_class_eval) { |&blk| klass.class_eval(&blk) }
        {
          retrieve_omniauth_identity: :retrieve,
          omniauth_identity_insert_hash: :insert_hash,
          omniauth_identity_update_hash: :update_hash,
        }.each do |dsl, name|
          recorder.define_singleton_method(dsl) { |&blk| klass.send(:define_method, name, &blk) }
        end
        feature.configure_issuer_scoped_identities(recorder)
        klass
      end

      let(:entity_id) { 'https://idp.example.com/saml/metadata' }
      let(:strategy_options) { { idp_entity_id: entity_id, sp_entity_id: 'https://ots.example.com/sp' } }
      let(:strategy) { ::OmniAuth::Strategies::RequestBoundSAML.new(->(_env) { [404, {}, []] }, **strategy_options) }
      let(:validated_domain_id) { nil }

      # `extra` exactly as the callback sees it: the strategy's own #extra,
      # wrapped by the auth hash into a Mash.
      def auth_extra(extra_hash)
        ::OmniAuth::AuthHash.new(extra: extra_hash).extra
      end

      let(:host) do
        host_class.new.tap do |h|
          h.omniauth_strategy = strategy
          h.omniauth_extra    = auth_extra(strategy.respond_to?(:extra) ? strategy.extra : {})
          h.omniauth_provider = :saml
          h.omniauth_uid      = 'name-id-1'
          h.account_id        = 7
          h.session           = { validated_omniauth_domain_id: validated_domain_id }
        end
      end

      def retrieve(host)
        result = :halted
        catch(:halt) { result = host.retrieve('saml', 'name-id-1') }
        result
      end

      before { stub_const('Auth::Logging', logging) }

      it 'keys the lookup and the insert/update hashes on the IdP EntityID' do
        ds.insert(account_id: 70, provider: 'saml', issuer: entity_id, uid: 'name-id-1')
        ds.insert(account_id: 71, provider: 'saml', issuer: 'https://other-idp.example', uid: 'name-id-1')

        expect(retrieve(host)[:account_id]).to eq(70)
        expect(host.insert_hash).to include(issuer: entity_id, provider: 'saml', uid: 'name-id-1')
        expect(host.update_hash).to eq(issuer: entity_id)
        expect(events).to be_empty
      end

      # The wired block must hand the strategy class through to
      # lookup_identity: on the platform surface a SAML callback resolves a
      # real EntityID, which is exactly the shape the legacy '' grace runs
      # for. The rule itself is pinned under '.lookup_identity'.
      it 'never graces a legacy "" row on the platform surface' do
        ds.insert(account_id: 74, provider: 'saml', issuer: '', uid: 'name-id-1')

        expect(retrieve(host)).to be_nil
        expect(ds.first(account_id: 74)[:issuer]).to eq('')
        expect(events).to be_empty
      end

      # The cross-tenant takeover: tenant B configures tenant A's EntityID (or
      # the platform's) with B's own certificate. Every strategy gate passes,
      # so the identity KEY is the only thing standing between B's IdP and A's
      # rows — it must carry the domain.
      context 'on a tenant callback' do
        let(:validated_domain_id) { 'cd_tenant_b' }
        let(:scoped_issuer) { Onetime::SsoProvider::Saml.tenant_issuer('cd_tenant_b', entity_id) }

        it 'never matches a platform row or another tenant row carrying the same EntityID' do
          ds.insert(account_id: 70, provider: 'saml', issuer: entity_id, uid: 'name-id-1')
          ds.insert(account_id: 72, provider: 'saml', issuer: "cd_tenant_a|#{entity_id}", uid: 'name-id-1')

          expect(retrieve(host)).to be_nil
          expect(events).to be_empty
        end

        it 'matches and writes the domain-scoped key' do
          ds.insert(account_id: 73, provider: 'saml', issuer: scoped_issuer, uid: 'name-id-1')

          expect(retrieve(host)[:account_id]).to eq(73)
          expect(host.insert_hash).to include(issuer: scoped_issuer)
          expect(host.update_hash).to eq(issuer: scoped_issuer)
        end

        # rodauth-omniauth builds the insert hash AFTER
        # after_omniauth_create_account has consumed the session key and the
        # carried ivar; the scope must survive that (hooks/omniauth_tenant.rb
        # stamps a third, unconsumed copy).
        it 'keeps the scope after the validated domain id has been consumed' do
          host.instance_variable_set(:@omniauth_identity_scope_domain_id, 'cd_tenant_b')
          host.session.delete(:validated_omniauth_domain_id)

          expect(host.omniauth_identity_scope_domain_id).to eq('cd_tenant_b')
          expect(host.insert_hash).to include(issuer: scoped_issuer)
        end

        it 'stays a tenant callback after the validated domain id has been consumed' do
          host.instance_variable_set(:@omniauth_identity_scope_domain_id, 'cd_tenant_b')
          expect(host.omniauth_platform_path?).to be(false)

          host.session.delete(:validated_omniauth_domain_id)

          expect(host.omniauth_platform_path?).to be(false)
        end

        it 'reads the session copy first while it exists' do
          host.instance_variable_set(:@omniauth_identity_scope_domain_id, 'cd_stale')

          expect(host.omniauth_identity_scope_domain_id).to eq('cd_tenant_b')
        end
      end

      it 'has no scope on the platform surface (bare EntityID key)' do
        expect(host.omniauth_identity_scope_domain_id).to be_nil
        expect(host.resolved_issuer).to eq(entity_id)
        expect(host.omniauth_platform_path?).to be(true)
      end

      # Every raw_info key is an attribute name the IdP chooses.
      it 'ignores an IdP attribute named iss' do
        host.omniauth_extra = auth_extra(strategy.extra.merge('raw_info' => { 'iss' => ['https://evil.example'] }))

        expect(host.resolved_issuer).to eq(entity_id)
      end

      # `issuer` is ruby-saml's alias for OUR SP EntityID. The registry never
      # sets it; if some other option source did, it still must not move the key.
      context 'when an issuer option reaches the strategy anyway' do
        let(:strategy_options) { super().merge(issuer: 'https://ots.example.com/sp') }

        it 'still keys on the IdP EntityID' do
          expect(host.resolved_issuer).to eq(entity_id)
        end
      end

      shared_examples 'a refused SAML callback' do |surface|
        it "refuses on the #{surface} surface before any lookup, with a scalar-only audit event" do
          # The row a '' issuer WOULD match — on the platform surface via the
          # exact query, which is precisely why the sentinel is unsafe here.
          ds.insert(account_id: 80, provider: 'saml', issuer: '', uid: 'name-id-1')
          allow(feature).to receive(:lookup_identity).and_call_original

          expect(retrieve(host)).to eq(:halted)
          expect(host.redirected_to).to eq('/signin?auth_error=sso_failed')
          expect(feature).not_to have_received(:lookup_identity)

          expect(events.map(&:first)).to eq([:omniauth_saml_issuer_unresolved_refused])
          fields = events.first.last
          expect(fields).to include(level: :error, provider: 'saml', surface: surface)
          expect(fields.values).to all(be_a(String).or(be_a(Symbol)))
        end

        it "can never write a '' issuer on the #{surface} surface" do
          expect { host.insert_hash }.to raise_error(feature::SamlIssuerUnresolved)
          expect { host.update_hash }.to raise_error(feature::SamlIssuerUnresolved)
        end
      end

      context 'when the SAML strategy yields a blank EntityID' do
        let(:strategy_options) { { idp_entity_id: '', sp_entity_id: 'https://ots.example.com/sp' } }

        it_behaves_like 'a refused SAML callback', 'platform'

        context 'on a tenant callback' do
          let(:validated_domain_id) { 'domain-123' }

          it_behaves_like 'a refused SAML callback', 'tenant'
        end
      end

      context 'when extra carries no idp_entity_id at all' do
        before { host.omniauth_extra = auth_extra('raw_info' => {}) }

        it_behaves_like 'a refused SAML callback', 'platform'
      end

      context 'when extra is nil' do
        before { host.omniauth_extra = nil }

        it_behaves_like 'a refused SAML callback', 'platform'
      end

      # Identified by the GEM's base class: a plain omniauth-saml strategy has
      # the gem's own extra (no idp_entity_id) and must be refused, not
      # treated as an issuerless OAuth2 provider.
      context 'when the strategy is the unhardened gem class' do
        let(:strategy) do
          ::OmniAuth::Strategies::SAML.new(->(_env) { [404, {}, []] }, idp_entity_id: entity_id, issuer: 'https://sp')
        end

        before { host.omniauth_extra = auth_extra('raw_info' => { 'iss' => ['https://evil.example'] }) }

        it_behaves_like 'a refused SAML callback', 'platform'
      end

      context 'with a non-SAML strategy' do
        let(:strategy) { Struct.new(:options).new({ tenant_id: 'x' }) }

        before do
          host.omniauth_provider = :entra
          host.omniauth_extra    = auth_extra('raw_info' => { 'iss' => 'https://login.microsoftonline.com/x/v2.0' })
        end

        it 'is unaffected: the token iss still resolves' do
          expect(host.omniauth_saml_strategy?).to be false
          expect(host.resolved_issuer).to eq('https://login.microsoftonline.com/x/v2.0')
        end
      end
    end
  end
end
