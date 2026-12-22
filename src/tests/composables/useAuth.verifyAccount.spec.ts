// src/tests/composables/useAuth.verifyAccount.spec.ts

/**
 * verifyAccount() — the last hop of the signup journey.
 *
 * Account verification is the point where `?redirect=` used to die: the old
 * implementation pushed a bare { path: '/signin', state: { verified } } and
 * dropped whatever the user was originally trying to reach. Two sources can
 * supply the destination here, in this order:
 *
 *   1. the verify-account RESPONSE — the redirect the backend validated and
 *      stored at signup. This is the one that matters, because the
 *      verification link is opened from a mail client (often in a different
 *      browser), so the original query string is usually gone;
 *   2. a `?redirect=` still on the verification URL.
 *
 * Both are re-validated with isValidInternalPath — a server-supplied path is
 * not trusted blindly — and the destination rides in the QUERY so it survives
 * a fresh entry. The one-shot "just verified" flag keeps riding history STATE
 * (SIGNIN_VERIFIED_STATE_KEY) so Login.vue can clear it without remounting the
 * fullPath-keyed router-view. Both must be present together.
 *
 * Billing/plan intent outranks redirect, and the BACKEND applies that
 * precedence before answering — a response carrying a plan intent simply omits
 * `redirect`. There is nothing to assert here beyond "we use what we're given".
 */

import { SIGNIN_VERIFIED_STATE_KEY } from '@/shared/constants/signin';
import { useAuth } from '@/shared/composables/useAuth';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { AxiosError, type AxiosRequestConfig, type InternalAxiosRequestConfig } from 'axios';
import type AxiosMockAdapter from 'axios-mock-adapter';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { useRoute, useRouter } from 'vue-router';
import { getRouter } from 'vue-router-mock';
import { setupTestPinia } from '../setup';
import { startRegistration } from '@simplewebauthn/browser';

vi.mock('@simplewebauthn/browser', () => ({ startRegistration: vi.fn() }));

// Mock vue-router - must be before any imports that use it
vi.mock('vue-router');

vi.mock('vue-i18n', () => ({
  useI18n: () => ({
    t: (key: string) => key,
    locale: { value: 'en' },
  }),
}));

vi.mock('@/services/logging.service', () => ({
  loggingService: {
    debug: vi.fn(),
    info: vi.fn(),
    warn: vi.fn(),
    error: vi.fn(),
  },
}));

// The bodies POST /auth/verify-account really answers a failure with, as
// asserted against the server in apps/web/auth/spec/integration/full/
// verify_account_autologin_session_rotation_spec.rb ('failure responses') and,
// for the passkey request, integration/full_webauthn_verify/. Every failure
// carries the same message; the rest of the body says which one it was.
const invalidKeyBody = {
  error: 'Unable to verify account',
  reason: 'invalid_verify_account_key',
};
const passwordRuleBody = {
  error: 'Unable to verify account',
  'field-error': ['password', 'invalid password, does not meet requirements (minimum 8 characters)'],
};
/** The first passkey request for a valid key: a 422 that carries the options. */
const passkeyChallengeBody = (options: Record<string, unknown>) => ({
  error: 'Unable to verify account',
  'field-error': ['webauthn_setup', 'Invalid registration data'],
  webauthn_setup: options,
  webauthn_setup_challenge: 'challenge',
  webauthn_setup_challenge_hmac: 'hmac',
});

/**
 * A handler that refuses the request the way the app receives a refusal: as
 * an AxiosError of the class the error classifier checks for. The adapter's
 * own `.reply(4xx, body)` builds its error from another copy of axios, which
 * the classifier does not recognise, so the body would never reach useAuth.
 */
function refuseWith(status: number, data: Record<string, unknown>) {
  return (requestConfig: AxiosRequestConfig) => {
    const config = requestConfig as InternalAxiosRequestConfig;
    return Promise.reject(
      new AxiosError(
        `Request failed with status code ${status}`,
        AxiosError.ERR_BAD_REQUEST,
        config,
        undefined,
        { status, statusText: '', headers: {}, config, data }
      )
    );
  };
}

describe('useAuth - verifyAccount redirect preservation', () => {
  let axiosMock: AxiosMockAdapter;
  let router: ReturnType<typeof getRouter>;
  let mockRoute: { query: Record<string, string> };

  /** The history-state flag that must survive every branch below. */
  const verifiedState = { state: { [SIGNIN_VERIFIED_STATE_KEY]: true } };

  beforeEach(async () => {
    const setup = await setupTestPinia();
    axiosMock = setup.axiosMock!;
    router = getRouter();

    const bootstrapStore = useBootstrapStore();
    bootstrapStore.shrimp = 'test-shrimp-token';

    mockRoute = { query: {} };
    vi.mocked(useRouter).mockReturnValue(router);
    vi.mocked(useRoute).mockReturnValue(mockRoute as never);
  });

  afterEach(() => {
    axiosMock.restore();
    vi.clearAllMocks();
    vi.unstubAllGlobals();
    router.reset();
  });

  /** Reply to the verify-account POST with an arbitrary success body. */
  function replyWith(body: Record<string, unknown>) {
    axiosMock.onPost('/auth/verify-account').reply(200, body);
  }

  describe('passkey verification ceremony', () => {
    beforeEach(() => {
      vi.stubGlobal('PublicKeyCredential', class PublicKeyCredential {});
    });

    it('sends the challenge, attestation, key and HMAC in two requests', async () => {
      const options = { challenge: 'challenge', rp: { id: 'example.com', name: 'Example' } };
      vi.mocked(startRegistration).mockResolvedValue({ id: 'credential' } as never);
      axiosMock.onPost('/auth/verify-account').replyOnce(422, passkeyChallengeBody(options));
      axiosMock.onPost('/auth/verify-account').replyOnce(200, { success: 'Verified' });

      const { verifyAccountWithPasskey } = useAuth();
      expect(await verifyAccountWithPasskey('verify-key')).toBe(true);
      expect(startRegistration).toHaveBeenCalledWith({ optionsJSON: options });
      expect(axiosMock.history.post).toHaveLength(2);
      expect(JSON.parse(axiosMock.history.post[0].data)).toMatchObject({ key: 'verify-key' });
      expect(JSON.parse(axiosMock.history.post[1].data)).toMatchObject({
        key: 'verify-key',
        webauthn_setup: { id: 'credential' },
        webauthn_setup_challenge: 'challenge',
        webauthn_setup_challenge_hmac: 'hmac',
      });
      expect(router.push).toHaveBeenCalledWith({ path: '/signin', ...verifiedState });
    });

    it('does not start a browser ceremony for a key the server refuses as invalid', async () => {
      axiosMock.onPost('/auth/verify-account').replyOnce(refuseWith(401, invalidKeyBody));
      const { verifyAccountWithPasskey, error, errorReason } = useAuth();
      expect(await verifyAccountWithPasskey('used-key')).toBe(false);
      expect(axiosMock.history.post).toHaveLength(1);
      expect(startRegistration).not.toHaveBeenCalled();
      expect(error.value).toBe('Unable to verify account');
      expect(errorReason.value).toBe('invalid_verify_account_key');
    });

    it('does not submit an attestation when the browser ceremony is cancelled', async () => {
      axiosMock
        .onPost('/auth/verify-account')
        .replyOnce(422, passkeyChallengeBody({ challenge: 'challenge' }));
      vi.mocked(startRegistration).mockRejectedValue(
        new DOMException('Cancelled', 'NotAllowedError')
      );
      const { verifyAccountWithPasskey, error, errorReason } = useAuth();
      expect(await verifyAccountWithPasskey('verify-key')).toBe(false);
      expect(axiosMock.history.post).toHaveLength(1);
      expect(router.push).not.toHaveBeenCalled();
      expect(error.value).toBe('web.auth.webauthn.cancelled');
      expect(errorReason.value).toBeNull();
    });
  });

  describe('response-supplied redirect (the signup → email → verify journey)', () => {
    it('carries the response redirect into the /signin query', async () => {
      replyWith({ success: 'Your account has been verified', redirect: '/dashboard/settings' });

      const { verifyAccount } = useAuth();
      expect(await verifyAccount('verify-key-123')).toBe(true);

      expect(router.push).toHaveBeenCalledWith({
        path: '/signin',
        query: { redirect: '/dashboard/settings' },
        ...verifiedState,
      });
    });

    it('preserves the query string and hash of the stored redirect', async () => {
      replyWith({ success: 'Verified', redirect: '/secret/abc?view=raw#content' });

      const { verifyAccount } = useAuth();
      await verifyAccount('verify-key-123');

      expect(router.push).toHaveBeenCalledWith({
        path: '/signin',
        query: { redirect: '/secret/abc?view=raw#content' },
        ...verifiedState,
      });
    });

    it('outranks a ?redirect still present on the verification URL', async () => {
      // Precedence: the stored value is the one the backend validated at
      // signup; a param on this URL is only the fallback.
      mockRoute.query = { redirect: '/from-the-url' };
      replyWith({ success: 'Verified', redirect: '/from-the-response' });

      const { verifyAccount } = useAuth();
      await verifyAccount('verify-key-123');

      expect(router.push).toHaveBeenCalledWith({
        path: '/signin',
        query: { redirect: '/from-the-response' },
        ...verifiedState,
      });
    });
  });

  describe('query fallback', () => {
    it('uses ?redirect from the verification URL when the response omits one', async () => {
      mockRoute.query = { redirect: '/workspace/domains' };
      replyWith({ success: 'Verified' });

      const { verifyAccount } = useAuth();
      await verifyAccount('verify-key-123');

      expect(router.push).toHaveBeenCalledWith({
        path: '/signin',
        query: { redirect: '/workspace/domains' },
        ...verifiedState,
      });
    });

    it('falls back to the query when the RESPONSE redirect is not a safe internal path', async () => {
      // A server-supplied path is re-validated, never trusted blindly.
      mockRoute.query = { redirect: '/workspace/domains' };
      replyWith({ success: 'Verified', redirect: 'https://evil.example/phish' });

      const { verifyAccount } = useAuth();
      await verifyAccount('verify-key-123');

      expect(router.push).toHaveBeenCalledWith({
        path: '/signin',
        query: { redirect: '/workspace/domains' },
        ...verifiedState,
      });
    });
  });

  describe('invalid values are dropped', () => {
    const hostile = [
      ['protocol-relative', '//evil.example/phish'],
      ['absolute URL', 'https://evil.example/phish'],
      ['backslash authority', '/\\evil.example'],
      ['encoded traversal', '/%2e%2e/admin'],
      ['CRLF injection', '/x%0D%0ASet-Cookie:%20a=b'],
      ['over-length', '/' + 'a'.repeat(2048)],
    ] as const;

    it.each(hostile)('drops a %s redirect from the response', async (_label, value) => {
      replyWith({ success: 'Verified', redirect: value });

      const { verifyAccount } = useAuth();
      await verifyAccount('verify-key-123');

      expect(router.push).toHaveBeenCalledWith({ path: '/signin', ...verifiedState });
    });

    it.each(hostile)('drops a %s redirect from the query', async (_label, value) => {
      mockRoute.query = { redirect: value };
      replyWith({ success: 'Verified' });

      const { verifyAccount } = useAuth();
      await verifyAccount('verify-key-123');

      expect(router.push).toHaveBeenCalledWith({ path: '/signin', ...verifiedState });
    });

    it('ignores a repeated ?redirect (array-valued query param)', async () => {
      // vue-router surfaces ?redirect=a&redirect=b as an array; only a single
      // string is a redirect target.
      mockRoute.query = { redirect: ['/a', '/b'] as unknown as string };
      replyWith({ success: 'Verified' });

      const { verifyAccount } = useAuth();
      await verifyAccount('verify-key-123');

      expect(router.push).toHaveBeenCalledWith({ path: '/signin', ...verifiedState });
    });
  });

  describe('no redirect in play', () => {
    it('pushes a plain /signin, still carrying the verified flag', async () => {
      replyWith({ success: 'Your account has been verified' });

      const { verifyAccount } = useAuth();
      expect(await verifyAccount('verify-key-123')).toBe(true);

      expect(router.push).toHaveBeenCalledWith({ path: '/signin', ...verifiedState });
    });

    it('never puts the verified flag in the URL', async () => {
      mockRoute.query = { redirect: '/dashboard' };
      replyWith({ success: 'Verified', redirect: '/dashboard' });

      const { verifyAccount } = useAuth();
      await verifyAccount('verify-key-123');

      const target = vi.mocked(router.push).mock.calls[0][0] as {
        query?: Record<string, unknown>;
      };
      expect(target.query).toEqual({ redirect: '/dashboard' });
      expect(target.query).not.toHaveProperty(SIGNIN_VERIFIED_STATE_KEY);
      expect(target.query).not.toHaveProperty('verified');
    });
  });

  describe('failure bodies', () => {
    it('exposes the reason of a key the server refuses as invalid', async () => {
      axiosMock.onPost('/auth/verify-account').reply(refuseWith(401, invalidKeyBody));

      const { verifyAccount, error, errorReason, fieldError } = useAuth();
      expect(await verifyAccount('used-key', 'NewPassword123!')).toBe(false);

      expect(error.value).toBe('Unable to verify account');
      expect(errorReason.value).toBe('invalid_verify_account_key');
      expect(fieldError.value).toBeNull();
      expect(router.push).not.toHaveBeenCalled();
    });

    it('exposes no reason when a password fails the rules, only the field error', async () => {
      axiosMock.onPost('/auth/verify-account').reply(refuseWith(422, passwordRuleBody));

      const { verifyAccount, error, errorReason, fieldError } = useAuth();
      expect(await verifyAccount('good-key', 'short')).toBe(false);

      expect(error.value).toBe('Unable to verify account');
      expect(errorReason.value).toBeNull();
      expect(fieldError.value).toEqual(passwordRuleBody['field-error']);
    });

    it('forgets the reason when the next attempt starts', async () => {
      axiosMock.onPost('/auth/verify-account').replyOnce(refuseWith(401, invalidKeyBody));
      axiosMock.onPost('/auth/verify-account').replyOnce(refuseWith(422, passwordRuleBody));

      const { verifyAccount, errorReason } = useAuth();
      await verifyAccount('used-key', 'NewPassword123!');
      expect(errorReason.value).toBe('invalid_verify_account_key');

      await verifyAccount('good-key', 'short');
      expect(errorReason.value).toBeNull();
    });
  });

  describe('failure', () => {
    it('reads an error body on a 200 as a failure and does not navigate (defensive)', async () => {
      // The route answers a failure with a 401 or a 422 (see 'failure bodies'),
      // never a 200. The composable still treats an { error } body on a 200 as
      // a failure, like the other useAuth methods.
      axiosMock.onPost('/auth/verify-account').reply(200, invalidKeyBody);

      const { verifyAccount, error, errorReason } = useAuth();
      expect(await verifyAccount('used-key')).toBe(false);

      expect(router.push).not.toHaveBeenCalled();
      expect(error.value).toBe('Unable to verify account');
      expect(errorReason.value).toBe('invalid_verify_account_key');
    });
  });
});
