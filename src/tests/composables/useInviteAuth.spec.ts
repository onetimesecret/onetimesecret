// src/tests/composables/useInviteAuth.spec.ts

/**
 * Tests for the useInviteAuth composable — the authentication flow used
 * during organization invite acceptance.
 *
 * Key behavior under test: signupForInvite and loginForInvite must call
 * authStore.setAuthenticated(true) in a fire-and-forget manner (void, not
 * await). Awaiting would yield to the microtask queue, letting Vue flush
 * a re-render that unmounts InviteSignUpForm before emit('success') reaches
 * the parent AcceptInvite view.
 *
 * The source code pattern assertion guards against regression: if someone
 * changes `void authStore.setAuthenticated(true)` back to `await`, the
 * invite flow silently breaks (page refreshes without redirect).
 */

import { useAuthStore } from '@/shared/stores/authStore';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { useCsrfStore } from '@/shared/stores/csrfStore';
import { useInviteAuth } from '@/apps/session/composables/useInviteAuth';
import type AxiosMockAdapter from 'axios-mock-adapter';
import { readFileSync } from 'fs';
import { dirname, resolve } from 'path';
import { fileURLToPath } from 'url';

const __filename = fileURLToPath(import.meta.url);
const __dirname = dirname(__filename);
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { setupTestPinia } from '../setup';

// Mock vue-i18n to provide translation function
vi.mock('vue-i18n', () => ({
  useI18n: () => ({
    t: (key: string) => key,
    locale: { value: 'en' },
  }),
}));

describe('useInviteAuth', () => {
  let axiosMock: AxiosMockAdapter;
  let authStore: ReturnType<typeof useAuthStore>;
  let bootstrapStore: ReturnType<typeof useBootstrapStore>;
  let _csrfStore: ReturnType<typeof useCsrfStore>;

  beforeEach(async () => {
    const setup = await setupTestPinia();
    axiosMock = setup.axiosMock!;

    authStore = useAuthStore();
    bootstrapStore = useBootstrapStore();
    _csrfStore = useCsrfStore();

    // Stub the refresh coordinator (CSRF refresh, and the auth-mutation
    // refresh after an MFA-required login). It never throws; it reports.
    vi.spyOn(authStore, 'refresh').mockResolvedValue('applied');
  });

  afterEach(() => {
    axiosMock.restore();
    authStore.$reset();
    bootstrapStore.$reset();
    vi.clearAllMocks();
    vi.restoreAllMocks();
  });

  // ── Source code invariants ───────────────────────────────────────────
  // Guards against:
  //  1. Reverting the fire-and-forget setAuthenticated fix (silent flow break).
  //  2. Reintroducing client-side auto-accept (defeats explicit-consent design).

  describe('source code invariants', () => {
    let sourceCode: string;

    beforeEach(() => {
      const filePath = resolve(__dirname, '../../apps/session/composables/useInviteAuth.ts');
      sourceCode = readFileSync(filePath, 'utf-8');
    });

    it('signupForInvite uses fire-and-forget (not await) for setAuthenticated', () => {
      // Must NOT use `await` — fire-and-forget prevents reactive cascade unmounting form.
      // The .catch() handler surfaces background failures without re-introducing await.
      expect(sourceCode).not.toMatch(/await\s+authStore\.setAuthenticated/);
      expect(sourceCode).toContain('authStore.setAuthenticated(true).catch(');
    });

    it('loginForInvite uses fire-and-forget (not await) for setAuthenticated', () => {
      // Both methods must use the same fire-and-forget + .catch pattern
      const catchCalls = sourceCode.match(/authStore\.setAuthenticated\(true\)\.catch\(/g);
      expect(catchCalls).toHaveLength(2); // One in signupForInvite, one in loginForInvite
    });

    it('does not auto-POST /accept after auth (explicit-consent design)', () => {
      // The composable must not chain the /accept call client-side. Acceptance is
      // owned by the explicit user click on the AcceptInvite view. If this regresses,
      // the token is consumed before the user reaches the Decline/Accept screen and
      // their manual click returns 404 (issue #3221).
      // Check that no $api.post call targets /accept (matching template literals).
      expect(sourceCode).not.toMatch(/\$api\.post\([^)]*\/accept/);
      expect(sourceCode).not.toContain('acceptPendingInvite');
    });
  });

  // ── signupForInvite ──────────────────────────────────────────────────

  describe('signupForInvite', () => {
    // The new endpoint: POST /api/invite/:token/signup
    // Email is derived from the invite token, not sent in the request body

    it('returns success when server accepts the signup', async () => {
      axiosMock.onPost('/api/invite/invite-token-abc123/signup').reply(200, {});
      // Mock setAuthenticated to avoid the real implementation side-effects
      vi.spyOn(authStore, 'setAuthenticated').mockResolvedValue('applied');

      const { signupForInvite } = useInviteAuth();
      const result = await signupForInvite(
        'user@example.com', // Ignored by new endpoint - email comes from token
        'securePassword1',
        true,
        'invite-token-abc123'
      );

      expect(result).toEqual({ success: true });
    });

    // Regression for issue #3221: the composable must NOT chain /accept after
    // signup. Acceptance is the user's explicit click on the AcceptInvite view.
    // A client-side auto-accept consumes the token before the Decline/Accept
    // screen renders, and the user's manual click then 404s.
    it('does NOT POST /api/invite/:token/accept after signup', async () => {
      axiosMock.onPost('/api/invite/no-chain-token/signup').reply(200, {});
      vi.spyOn(authStore, 'setAuthenticated').mockResolvedValue('applied');

      const { signupForInvite } = useInviteAuth();
      const result = await signupForInvite('u@e.com', 'pw12345678', true, 'no-chain-token');

      expect(result.success).toBe(true);
      const acceptCall = axiosMock.history.post.find(
        (req) => req.url === '/api/invite/no-chain-token/accept'
      );
      expect(acceptCall).toBeUndefined();
    });

    it('calls setAuthenticated(true) on success', async () => {
      axiosMock.onPost('/api/invite/tok123/signup').reply(200, {});
      const spy = vi.spyOn(authStore, 'setAuthenticated').mockResolvedValue('applied');

      const { signupForInvite } = useInviteAuth();
      await signupForInvite('user@example.com', 'pw12345678', true, 'tok123');

      expect(spy).toHaveBeenCalledWith(true);
    });

    it('does NOT await setAuthenticated — returns before it resolves', async () => {
      axiosMock.onPost('/api/invite/tok/signup').reply(200, {});

      // setAuthenticated returns a promise that never resolves during this test
      let setAuthResolved = false;
      vi.spyOn(authStore, 'setAuthenticated').mockImplementation(async () => {
        await new Promise((resolve) => setTimeout(resolve, 5000));
        setAuthResolved = true;
        return 'applied';
      });

      const { signupForInvite } = useInviteAuth();
      const result = await signupForInvite('user@example.com', 'pw12345678', true, 'tok');

      // signupForInvite returned successfully even though setAuthenticated has not resolved
      expect(result).toEqual({ success: true });
      expect(setAuthResolved).toBe(false);
    });

    it('sends password, agree, shrimp in the POST body (not email)', async () => {
      axiosMock.onPost('/api/invite/tok-abc/signup').reply(200, {});
      vi.spyOn(authStore, 'setAuthenticated').mockResolvedValue('applied');

      const { signupForInvite } = useInviteAuth();
      // Note: email and skill params are ignored by the new endpoint
      await signupForInvite('user@example.com', 'pw12345678', true, 'tok-abc', 'developer');

      const requestData = JSON.parse(axiosMock.history.post[0].data);
      // New endpoint does NOT send login/email - it's derived from the token
      expect(requestData).toMatchObject({
        password: 'pw12345678',
        agree: true,
        locale: 'en',
      });
      // Verify old fields are NOT sent
      expect(requestData).not.toHaveProperty('login');
      expect(requestData).not.toHaveProperty('invite_token');
      expect(requestData).not.toHaveProperty('skill');
    });

    it('refreshes CSRF before posting', async () => {
      axiosMock.onPost('/api/invite/tok/signup').reply(200, {});
      vi.spyOn(authStore, 'setAuthenticated').mockResolvedValue('applied');

      const { signupForInvite } = useInviteAuth();
      await signupForInvite('u@e.com', 'pw12345678', true, 'tok');

      expect(authStore.refresh).toHaveBeenCalledOnce();
      expect(authStore.refresh).toHaveBeenCalledWith({ kind: 'ordinary', reason: 'csrf' });
    });

    it('returns error when server responds with error field', async () => {
      // FormError shape (flat `field` key) — the InviteAPI never emits the
      // Rodauth 'field-error' tuple; that shape belongs to /auth/login.
      axiosMock.onPost('/api/invite/tok/signup').reply(200, {
        error: 'Unable to create account',
        error_type: 'validation_error',
        field: 'password',
      });

      const { signupForInvite, error, fieldErrors } = useInviteAuth();
      const result = await signupForInvite('dup@e.com', 'pw12345678', true, 'tok');

      // signinRequired is always returned (false unless error_type is signup_unavailable)
      expect(result).toEqual({ success: false, error: 'Unable to create account', signinRequired: false });
      expect(error.value).toBe('Unable to create account');
      expect(fieldErrors.value).toEqual({ password: 'Unable to create account' });
    });

    it('populates fieldErrors from FormError-shaped responses (flat field key)', async () => {
      // The InviteAPI serializes Onetime::FormError as { error, error_type,
      // field } — no Rodauth 'field-error' tuple. The composable must map the
      // flat field so InviteSignUpForm can mark the input invalid.
      axiosMock.onPost('/api/invite/tok/signup').reply(422, {
        error: 'Password must be at least 8 characters',
        error_type: 'password_too_short',
        field: 'password',
      });

      const { signupForInvite, error, fieldErrors } = useInviteAuth();
      const result = await signupForInvite('u@e.com', 'short', true, 'tok');

      expect(result.success).toBe(false);
      expect(error.value).toBe('Password must be at least 8 characters');
      expect(fieldErrors.value).toEqual({ password: 'Password must be at least 8 characters' });
    });

    it('leaves fieldErrors empty for FormError responses without a field (signup_unavailable)', async () => {
      // signup_unavailable deliberately carries no field (#3856) — the error
      // is global, not attached to an input.
      axiosMock.onPost('/api/invite/tok/signup').reply(422, {
        error: 'Unable to complete signup for this invitation. If you already have an account, sign in and then open your invitation link again.',
        error_type: 'signup_unavailable',
      });

      const { signupForInvite, fieldErrors } = useInviteAuth();
      const result = await signupForInvite('u@e.com', 'pw12345678', true, 'tok');

      expect(result.success).toBe(false);
      expect(fieldErrors.value).toEqual({});
    });

    it('returns signinRequired: true on the generic signup_unavailable error_type', async () => {
      // #3856: the backend responds with a generic error that does not confirm
      // account existence; the signin fallback keys off error_type alone.
      axiosMock.onPost('/api/invite/tok/signup').reply(200, {
        error: 'Unable to complete signup for this invitation. If you already have an account, sign in and then open your invitation link again.',
        error_type: 'signup_unavailable',
      });

      const { signupForInvite } = useInviteAuth();
      const result = await signupForInvite('existing@e.com', 'pw12345678', true, 'tok');

      expect(result.success).toBe(false);
      expect(result.signinRequired).toBe(true);
    });

    it('returns signinRequired: true when signup_unavailable arrives as a 422', async () => {
      // FormError renders as HTTP 422, so axios rejects and the catch path
      // must apply the same error_type check.
      axiosMock.onPost('/api/invite/tok/signup').reply(422, {
        error: 'Unable to complete signup for this invitation. If you already have an account, sign in and then open your invitation link again.',
        error_type: 'signup_unavailable',
      });

      const { signupForInvite } = useInviteAuth();
      const result = await signupForInvite('existing@e.com', 'pw12345678', true, 'tok');

      expect(result.success).toBe(false);
      expect(result.signinRequired).toBe(true);
    });

    it.each([
      ['a 422 FormError', 422],
      ['an error body on a 2xx', 200],
    ])('returns one result shape for signup_unavailable as %s', async (_label, status) => {
      // Both transports give the caller the same thing: the signal, the
      // message, and no field. Nothing in the result says why.
      const message =
        'Unable to complete signup for this invitation. If you already have an account, sign in and then open your invitation link again.';
      axiosMock.onPost('/api/invite/tok/signup').reply(status, {
        error: message,
        error_type: 'signup_unavailable',
      });
      const spy = vi.spyOn(authStore, 'setAuthenticated').mockResolvedValue('applied');

      const { signupForInvite, error, fieldErrors, isLoading } = useInviteAuth();
      const result = await signupForInvite('u@e.com', 'pw12345678', true, 'tok');

      expect(result).toEqual({ success: false, error: message, signinRequired: true });
      expect(error.value).toBe(message);
      expect(fieldErrors.value).toEqual({});
      expect(isLoading.value).toBe(false);
      expect(spy).not.toHaveBeenCalled();
    });

    it('returns signinRequired: true for signup_unavailable with any message text', async () => {
      // One client path for every cause: the signal follows error_type, so a
      // different message with the same error_type gives the same result.
      axiosMock.onPost('/api/invite/tok/signup').reply(422, {
        error: 'Signup is not available right now',
        error_type: 'signup_unavailable',
      });

      const { signupForInvite } = useInviteAuth();
      const result = await signupForInvite('u@e.com', 'pw12345678', true, 'tok');

      expect(result.success).toBe(false);
      expect(result.signinRequired).toBe(true);
    });

    it('lets a second attempt pass after signup_unavailable', async () => {
      // Some causes of signup_unavailable do not last. The composable keeps
      // no state from the refusal that would stop or change a second attempt.
      axiosMock
        .onPost('/api/invite/tok/signup')
        .replyOnce(422, {
          error: 'Unable to complete signup for this invitation.',
          error_type: 'signup_unavailable',
        })
        .onPost('/api/invite/tok/signup')
        .replyOnce(200, {});
      const spy = vi.spyOn(authStore, 'setAuthenticated').mockResolvedValue('applied');

      const { signupForInvite, error, fieldErrors } = useInviteAuth();

      const first = await signupForInvite('u@e.com', 'pw12345678', true, 'tok');
      expect(first.signinRequired).toBe(true);
      expect(spy).not.toHaveBeenCalled();

      const second = await signupForInvite('u@e.com', 'pw12345678', true, 'tok');
      expect(second).toEqual({ success: true });
      expect(error.value).toBeNull();
      expect(fieldErrors.value).toEqual({});
      expect(spy).toHaveBeenCalledWith(true);
      // CSRF is refreshed before each attempt, not only the first.
      expect(authStore.refresh).toHaveBeenCalledTimes(2);
    });

    it('does not flip signinRequired on message text mentioning existing accounts', async () => {
      // Regression (#3856): detection must not sniff the message string.
      axiosMock.onPost('/api/invite/tok/signup').reply(200, {
        error: 'An account already exists with this email',
      });

      const { signupForInvite } = useInviteAuth();
      const result = await signupForInvite('existing@e.com', 'pw12345678', true, 'tok');

      expect(result.success).toBe(false);
      expect(result.signinRequired).toBe(false);
    });

    it('does not call setAuthenticated on server error response', async () => {
      axiosMock.onPost('/api/invite/tok/signup').reply(200, {
        error: 'Unable to create account',
      });
      const spy = vi.spyOn(authStore, 'setAuthenticated').mockResolvedValue('applied');

      const { signupForInvite } = useInviteAuth();
      await signupForInvite('u@e.com', 'pw12345678', true, 'tok');

      expect(spy).not.toHaveBeenCalled();
    });

    it('returns error on network failure', async () => {
      axiosMock.onPost('/api/invite/tok/signup').networkError();

      const { signupForInvite, error } = useInviteAuth();
      const result = await signupForInvite('u@e.com', 'pw12345678', true, 'tok');

      expect(result.success).toBe(false);
      expect(result.error).toBeDefined();
      expect(error.value).toBeDefined();
    });

    it('sets isLoading during the request and clears it after', async () => {
      axiosMock.onPost('/api/invite/tok/signup').reply(200, {});
      vi.spyOn(authStore, 'setAuthenticated').mockResolvedValue('applied');

      const { signupForInvite, isLoading } = useInviteAuth();

      expect(isLoading.value).toBe(false);
      const promise = signupForInvite('u@e.com', 'pw12345678', true, 'tok');
      // isLoading is set synchronously at the start
      expect(isLoading.value).toBe(true);
      await promise;
      expect(isLoading.value).toBe(false);
    });

    it('clears isLoading even on error', async () => {
      axiosMock.onPost('/api/invite/tok/signup').networkError();

      const { signupForInvite, isLoading } = useInviteAuth();
      await signupForInvite('u@e.com', 'pw12345678', true, 'tok');

      expect(isLoading.value).toBe(false);
    });

    it('proceeds even if CSRF refresh fails', async () => {
      vi.spyOn(authStore, 'refresh').mockResolvedValue('failed');
      axiosMock.onPost('/api/invite/tok/signup').reply(200, {});
      vi.spyOn(authStore, 'setAuthenticated').mockResolvedValue('applied');

      const { signupForInvite } = useInviteAuth();
      const result = await signupForInvite('u@e.com', 'pw12345678', true, 'tok');

      expect(result).toEqual({ success: true });
    });

    it('returns 404 error for invalid/non-existent token', async () => {
      axiosMock.onPost('/api/invite/invalid-tok/signup').reply(404, {
        error: 'Invitation not found or expired',
      });

      const { signupForInvite, error } = useInviteAuth();
      const result = await signupForInvite('u@e.com', 'pw12345678', true, 'invalid-tok');

      expect(result.success).toBe(false);
      expect(error.value).toContain('not found');
    });

    it('returns error for expired invitation', async () => {
      axiosMock.onPost('/api/invite/expired-tok/signup').reply(422, {
        error: 'Invitation has expired',
      });

      const { signupForInvite, error } = useInviteAuth();
      const result = await signupForInvite('u@e.com', 'pw12345678', true, 'expired-tok');

      expect(result.success).toBe(false);
      expect(error.value).toContain('expired');
    });
  });

  // ── loginForInvite ───────────────────────────────────────────────────

  describe('loginForInvite', () => {
    it('returns success when server accepts the login', async () => {
      axiosMock.onPost('/auth/login').reply(200, {});
      vi.spyOn(authStore, 'setAuthenticated').mockResolvedValue('applied');

      const { loginForInvite } = useInviteAuth();
      const result = await loginForInvite('user@example.com', 'pw12345678', 'tok-abc');

      expect(result).toEqual({ success: true });
    });

    // Regression for issue #3221: after_login no longer auto-accepts AND the
    // composable must not chain /accept either. Acceptance happens only on the
    // user's explicit click on the AcceptInvite view.
    it('does NOT POST /api/invite/:token/accept after login', async () => {
      axiosMock.onPost('/auth/login').reply(200, {});
      vi.spyOn(authStore, 'setAuthenticated').mockResolvedValue('applied');

      const { loginForInvite } = useInviteAuth();
      const result = await loginForInvite('u@e.com', 'pw12345678', 'no-chain-login');

      expect(result.success).toBe(true);
      const acceptCall = axiosMock.history.post.find(
        (req) => req.url === '/api/invite/no-chain-login/accept'
      );
      expect(acceptCall).toBeUndefined();
    });

    it('calls setAuthenticated(true) on success', async () => {
      axiosMock.onPost('/auth/login').reply(200, {});
      const spy = vi.spyOn(authStore, 'setAuthenticated').mockResolvedValue('applied');

      const { loginForInvite } = useInviteAuth();
      await loginForInvite('u@e.com', 'pw12345678', 'tok');

      expect(spy).toHaveBeenCalledWith(true);
    });

    it('does NOT await setAuthenticated — returns before it resolves', async () => {
      axiosMock.onPost('/auth/login').reply(200, {});

      let setAuthResolved = false;
      vi.spyOn(authStore, 'setAuthenticated').mockImplementation(async () => {
        await new Promise((resolve) => setTimeout(resolve, 5000));
        setAuthResolved = true;
        return 'applied';
      });

      const { loginForInvite } = useInviteAuth();
      const result = await loginForInvite('u@e.com', 'pw12345678', 'tok');

      expect(result).toEqual({ success: true });
      expect(setAuthResolved).toBe(false);
    });

    it('sends invite_token in the POST body', async () => {
      axiosMock.onPost('/auth/login').reply(200, {});
      vi.spyOn(authStore, 'setAuthenticated').mockResolvedValue('applied');

      const { loginForInvite } = useInviteAuth();
      await loginForInvite('user@example.com', 'pw12345678', 'tok-xyz');

      const requestData = JSON.parse(axiosMock.history.post[0].data);
      expect(requestData).toMatchObject({
        login: 'user@example.com',
        password: 'pw12345678',
        invite_token: 'tok-xyz',
        locale: 'en',
      });
    });

    it('returns MFA required when server indicates mfa_required', async () => {
      axiosMock.onPost('/auth/login').reply(200, { mfa_required: true });
      // ADR-046#auth-completion-caller-contract: ensureMfaPending gates on authStatus ===
      // 'mfa_pending'. authStore.refresh is stubbed at the store boundary (beforeEach), so
      // the real applySnapshot never runs; mark the bootstrap store's status
      // by hand as if the coordinator had committed an mfa_pending snapshot.
      bootstrapStore.authStatus = 'mfa_pending';

      const { loginForInvite } = useInviteAuth();
      const result = await loginForInvite('u@e.com', 'pw12345678', 'tok-abc');

      expect(result).toEqual({
        success: false,
        requiresMfa: true,
        redirect: '/invite/tok-abc',
      });
    });

    it('asks the server for the MFA-pending state instead of patching it (#4458)', async () => {
      axiosMock.onPost('/auth/login').reply(200, { mfa_required: true });
      // See sibling test for the manual authStatus advance rationale (#4497).
      bootstrapStore.authStatus = 'mfa_pending';
      const updateSpy = vi.spyOn(bootstrapStore, 'update');

      const { loginForInvite } = useInviteAuth();
      const result = await loginForInvite('u@e.com', 'pw12345678', 'tok');

      expect(result.requiresMfa).toBe(true);
      expect(authStore.refresh).toHaveBeenCalledWith({ kind: 'auth-mutation', reason: 'login' });
      expect(updateSpy).not.toHaveBeenCalled();
    });

    it('does not call setAuthenticated when MFA is required', async () => {
      axiosMock.onPost('/auth/login').reply(200, { mfa_required: true });
      const spy = vi.spyOn(authStore, 'setAuthenticated').mockResolvedValue('applied');

      const { loginForInvite } = useInviteAuth();
      await loginForInvite('u@e.com', 'pw12345678', 'tok');

      expect(spy).not.toHaveBeenCalled();
    });

    it('returns error when server responds with error field', async () => {
      axiosMock.onPost('/auth/login').reply(200, {
        error: 'Invalid credentials',
        'field-error': ['password', 'Incorrect password'],
      });

      const { loginForInvite, error, fieldErrors } = useInviteAuth();
      const result = await loginForInvite('u@e.com', 'wrong', 'tok');

      expect(result).toEqual({ success: false, error: 'Invalid credentials' });
      expect(error.value).toBe('Invalid credentials');
      expect(fieldErrors.value).toEqual({ password: 'Incorrect password' });
    });

    it('returns error on network failure', async () => {
      axiosMock.onPost('/auth/login').networkError();

      const { loginForInvite, error } = useInviteAuth();
      const result = await loginForInvite('u@e.com', 'pw12345678', 'tok');

      expect(result.success).toBe(false);
      expect(error.value).toBeDefined();
    });

    it('sets and clears isLoading', async () => {
      axiosMock.onPost('/auth/login').reply(200, {});
      vi.spyOn(authStore, 'setAuthenticated').mockResolvedValue('applied');

      const { loginForInvite, isLoading } = useInviteAuth();

      expect(isLoading.value).toBe(false);
      const promise = loginForInvite('u@e.com', 'pw12345678', 'tok');
      expect(isLoading.value).toBe(true);
      await promise;
      expect(isLoading.value).toBe(false);
    });
  });

  // ── clearErrors ──────────────────────────────────────────────────────

  describe('clearErrors', () => {
    it('clears error and fieldErrors state', async () => {
      // Uses the new invite signup endpoint (FormError shape: flat field key)
      axiosMock.onPost('/api/invite/tok/signup').reply(200, {
        error: 'Some error',
        field: 'password',
      });

      const { signupForInvite, clearErrors, error, fieldErrors } = useInviteAuth();
      await signupForInvite('u@e.com', 'pw12345678', true, 'tok');

      expect(error.value).toBe('Some error');
      expect(fieldErrors.value).toEqual({ password: 'Some error' });

      clearErrors();

      expect(error.value).toBeNull();
      expect(fieldErrors.value).toEqual({});
    });
  });

  // ── extractErrorInfo (tested indirectly) ─────────────────────────────

  describe('error extraction', () => {
    it('extracts error from axios error when no response data', async () => {
      // Uses the new invite signup endpoint
      axiosMock.onPost('/api/invite/tok/signup').reply(() => {
        throw { message: 'Request failed', response: undefined };
      });

      const { signupForInvite, error } = useInviteAuth();
      const result = await signupForInvite('u@e.com', 'pw12345678', true, 'tok');

      expect(result.success).toBe(false);
      // Should fall back to error.message or default
      expect(error.value).toBeDefined();
    });

    it('extracts error from response data on axios error', async () => {
      axiosMock.onPost('/auth/login').reply(422, {
        error: 'Validation failed',
        'field-error': ['login', 'Email format invalid'],
      });

      const { loginForInvite, error, fieldErrors } = useInviteAuth();
      const result = await loginForInvite('bad-email', 'pw12345678', 'tok');

      expect(result.success).toBe(false);
      expect(error.value).toBe('Validation failed');
      expect(fieldErrors.value).toEqual({ login: 'Email format invalid' });
    });
  });
});
