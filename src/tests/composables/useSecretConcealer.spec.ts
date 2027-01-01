// src/tests/composables/useSecretConcealer.spec.ts

import { useSecretConcealer as useSecretConcealerInSetup } from '@/shared/composables/useSecretConcealer';
import { useOrganizationStore } from '@/shared/stores/organizationStore';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { useNotificationsStore } from '@/shared/stores/notificationsStore';
import { useSecretStore, type ApiMode } from '@/shared/stores/secretStore';
import { Router, useRouter } from 'vue-router';
import { createPinia, setActivePinia } from 'pinia';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { effectScope, nextTick, ref } from 'vue';
import { captureAppLogs } from '../utils/appLogs';

// Mock vue-i18n for useAsyncHandler dependency
vi.mock('vue-i18n', () => ({
  useI18n: () => ({
    t: (key: string) => key,
  }),
}));

vi.mock('@/shared/stores/secretStore');
vi.mock('vue-router');

const mockRouter = {
  push: vi.fn(),
  currentRoute: { value: {} },
} as unknown as Router; // Use `unknown` as an intermediate type to bypass
vi.mocked(useRouter).mockReturnValue(mockRouter);

// Mock authStore to control authentication state. Typed boolean | null to
// match the real authStore.isAuthenticated (see authStore.ts) - null is the
// genuine "uncertain/initial" state, exercised below.
const mockAuthStore: { isAuthenticated: boolean | null } = {
  isAuthenticated: true,
};
vi.mock('@/shared/stores/authStore', () => ({
  useAuthStore: () => mockAuthStore,
  // ADR-046#rejection-disposition: useAsyncHandler reads this off the error; specs that don't
  // exercise 401s still touch the import graph, so a null-returning stub is
  // enough.
  readCoordinatorDisposition: () => null,
}));

// The composable runs in a component's setup, which gives it a scope that ends
// with the component. Each test has one here.
let scope = effectScope();
const useSecretConcealer: typeof useSecretConcealerInSetup = (options) =>
  scope.run(() => useSecretConcealerInSetup(options))!;

describe('useSecretConcealer', () => {
  afterEach(() => {
    scope.stop();
    scope = effectScope();
  });

  beforeEach(() => {
    setActivePinia(createPinia());
    vi.clearAllMocks();
    // Reset auth state to authenticated by default
    mockAuthStore.isAuthenticated = true;
  });

  describe('lifecycle', () => {
    beforeEach(() => {
      // Partial<ReturnType<...>>, not a bare literal: useSecretStore is a
      // Pinia setup store, so its real return type carries every state ref,
      // getter and action plus Pinia's own instance methods. Typing the mock
      // this way lets the object literal include just what each test needs
      // while still keeping the mockReturnValue() call itself checked below.
      const store: Partial<ReturnType<typeof useSecretStore>> = {
        conceal: vi.fn().mockResolvedValue({ record: { receipt: { key: 'test' } } }),
        generate: vi.fn().mockResolvedValue({ record: { receipt: { key: 'test' } } }),
        setApiMode: vi.fn(),
      };
      vi.mocked(useSecretStore).mockReturnValue(store as ReturnType<typeof useSecretStore>);
    });

    describe('switching workspaces with an unfinished draft', () => {
      function startDraft(kind: 'conceal' | 'generate' = 'conceal') {
        useBootstrapStore().$patch({
          authenticated: true,
          organization: { objid: 'a', extid: 'on-a', display_name: 'North', is_default: true },
          secret_options: { default_ttl: 3600, ttl_options: [60, 300, 3600] },
        });
        const organizations = useOrganizationStore();
        const north = organizations.currentOrganization!;
        const south = {
          ...north, objid: 'b', extid: 'on-b', display_name: 'South',
          sharing_policy: {
            passphrase_required: false, max_ttl: 60,
            recipient_email_mode: 'disabled' as const, recipient_email_domains: [],
          },
        };
        const instance = useSecretConcealer({
          draftWorkspaceId: () => organizations.currentOrganization?.objid,
        });
        const dispatch = useSecretStore()[kind];
        if (kind === 'conceal') instance.operations.updateField('secret', 'synthetic draft');
        instance.operations.updateField('ttl', 300);
        instance.operations.updateField('recipient', 'reader@example.com');
        organizations.setCurrentOrganization(south);
        return { ...instance, dispatch, organizations, north, south };
      }

      it.each(['conceal', 'generate'] as const)(
        'submits the original options on return for %s',
        async kind => {
          const { form, submit, dispatch, organizations, north } = startDraft(kind);
          expect(form).toMatchObject({ recipient: '', ttl: 60 });
          organizations.setCurrentOrganization(north);
          await submit(kind);
          expect(dispatch).toHaveBeenCalledExactlyOnceWith(expect.objectContaining({
            recipient: 'reader@example.com', ttl: 300,
          }));
        }
      );

      it('restores only in the original workspace and applies its latest limits', () => {
        const { form, organizations, north, south } = startDraft();
        organizations.setCurrentOrganization({ ...north, objid: 'c', extid: 'on-c' });
        expect(form).toMatchObject({ recipient: '', ttl: 60 });
        organizations.setCurrentOrganization({
          ...north, sharing_policy: { ...south.sharing_policy, max_ttl: 120 },
        });
        expect(form).toMatchObject({ recipient: '', ttl: 120 });
        organizations.setCurrentOrganization(north);
        expect(form).toMatchObject({ recipient: '', ttl: 120 });
      });

      it('respects an explicit change to one option while away', () => {
        const { form, operations, organizations, north } = startDraft();
        organizations.setCurrentOrganization({ ...north, objid: 'c', extid: 'on-c' });
        operations.updateField('recipient', 'other@example.com');
        organizations.setCurrentOrganization(north);
        expect(form).toMatchObject({ recipient: 'other@example.com', ttl: 300 });
      });

      it('keeps an explicit shorter lifetime without losing the original recipient', () => {
        const { form, operations, organizations, north } = startDraft();
        organizations.setCurrentOrganization({ ...north, objid: 'c', extid: 'on-c' });
        operations.updateField('ttl', 120);
        organizations.setCurrentOrganization(north);
        expect(form).toMatchObject({ recipient: 'reader@example.com', ttl: 120 });
      });

      it.each(['reset', 'replace', 'sign out', 'account change'])('discards options on %s', action => {
        const { form, operations, organizations, north } = startDraft();
        if (action === 'reset') operations.reset();
        if (action === 'replace') operations.updateField('secret', 'replacement');
        if (action === 'account change') useBootstrapStore().$patch({ custid: 'another' });
        if (action === 'sign out') {
          useBootstrapStore().$patch({ authenticated: false });
          useBootstrapStore().$patch({ authenticated: true });
        }
        organizations.setCurrentOrganization(north);
        expect(form).toMatchObject({ recipient: '', ttl: 60 });
      });
    });

    it('initializes with empty state', () => {
      const { form, isSubmitting } = useSecretConcealer();

      expect(form.secret).toBe('');
      expect(isSubmitting.value).toBe(false);
    });
  });

  describe('form submission', () => {
    const mockResponse = {
      record: {
        receipt: {
          identifier: 'test-receipt-key',
        },
      },
    };

    beforeEach(() => {
      const store: Partial<ReturnType<typeof useSecretStore>> = {
        conceal: vi.fn().mockResolvedValue(mockResponse),
        generate: vi.fn().mockResolvedValue(mockResponse),
        setApiMode: vi.fn(),
      };
      vi.mocked(useSecretStore).mockReturnValue(store as ReturnType<typeof useSecretStore>);
    });

    function deferred<T>() {
      let resolve!: (value: T) => void;
      const promise = new Promise<T>((settle) => {
        resolve = settle;
      });
      return { promise, resolve };
    }

    function fillForm(instance: ReturnType<typeof useSecretConcealer>, mode: 'conceal' | 'generate') {
      instance.operations.updateField('ttl', 3600);
      if (mode === 'conceal') instance.operations.updateField('secret', 'synthetic draft');
    }

    function prepareSubmission(mode: 'conceal' | 'generate', onSuccess = vi.fn()) {
      const dispatch = vi.fn().mockResolvedValue(mockResponse);
      vi.mocked(useSecretStore).mockReturnValue({ ...useSecretStore(), [mode]: dispatch });
      const instance = useSecretConcealer({ onSuccess });
      fillForm(instance, mode);
      return { instance, dispatch, onSuccess };
    }

    describe('Create Link retry', () => {
      it.each([undefined, 502])('asks before resending after a lost reply (status %s)', async status => {
        const workspace = ref({ id: 'workspace' });
        const instance = useSecretConcealer({ draftWorkspaceId: () => workspace.value.id });
        const conceal = vi.mocked(useSecretStore().conceal);
        const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);
        fillForm(instance, 'conceal');
        captureAppLogs();
        try {
          conceal.mockRejectedValueOnce({ isAxiosError: true, response: status && { status } });
          await instance.submit();
          expect(useNotificationsStore().message).toBe('web.receipt.create_unconfirmed');
          expect(confirm).not.toHaveBeenCalled();

          workspace.value = { ...workspace.value };
          await instance.submit();
          expect(confirm).toHaveBeenCalledWith('web.receipt.confirm_new_link');
          expect(conceal).toHaveBeenCalledTimes(1);
          expect(instance.form.secret).toBe('synthetic draft');

          confirm.mockReturnValueOnce(true);
          await expect(instance.submit()).resolves.toEqual(mockResponse);
          expect(conceal).toHaveBeenCalledTimes(2);
          expect(useNotificationsStore().isVisible).toBe(false);
          await instance.submit();
          expect(confirm).toHaveBeenCalledTimes(2);
          expect(conceal).toHaveBeenCalledTimes(3);
        } finally {
          confirm.mockRestore();
        }
      });

      it('does not ask for confirmation after a rejected request', async () => {
        const { instance, dispatch } = prepareSubmission('conceal');
        const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);
        captureAppLogs();
        try {
          dispatch.mockRejectedValueOnce({ isAxiosError: true, response: { status: 422 } });
          await instance.submit();
          await instance.submit();
          expect(confirm).not.toHaveBeenCalled();
          expect(dispatch).toHaveBeenCalledTimes(2);
        } finally {
          confirm.mockRestore();
        }
      });

      async function failedSubmission(stayOnPage = true) {
        const instance = useSecretConcealer({ stayOnPage: () => stayOnPage });
        const notices = useNotificationsStore();
        const conceal = vi.mocked(useSecretStore().conceal);
        fillForm(instance, 'conceal');
        captureAppLogs();
        conceal.mockRejectedValueOnce(new Error('Request failed'));
        await expect(instance.submit()).resolves.toBeUndefined();
        expect(notices.isVisible).toBe(true);
        expect(notices.message).toBe('web.COMMON.unexpected_error');
        return { instance, notices, conceal };
      }

      it('keeps the error during a retry and clears it when the receipt arrives', async () => {
        const { instance, notices, conceal } = await failedSubmission();
        conceal.mockRejectedValueOnce(new Error('Still unavailable'));
        await expect(instance.submit()).resolves.toBeUndefined();
        expect(notices.isVisible).toBe(true);

        const retry = instance.submit();
        expect(notices.isVisible).toBe(true);
        await expect(retry).resolves.toEqual(mockResponse);
        expect(notices.isVisible).toBe(false);
      });

      it('leaves a newer error alone even when it has the same text', async () => {
        const { instance, notices } = await failedSubmission();
        const retry = instance.submit();
        notices.show(notices.message, notices.severity, 'top', 0);
        await expect(retry).resolves.toEqual(mockResponse);
        expect(notices.isVisible).toBe(true);
        expect(notices.duration).toBe(0);
      });

      it('keeps the queue behind the confirmation when the receipt page fails', async () => {
        const { instance, notices } = await failedSubmission(false);
        notices.enqueue('Another notice', 'info');
        vi.mocked(mockRouter.push).mockRejectedValueOnce(new Error('Navigation failed'));

        await expect(instance.submit()).resolves.toEqual(mockResponse);
        expect(notices.message).toBe('web.receipt.created_success');
        notices.hide();
        await nextTick();
        expect(notices.message).toBe('Another notice');
      });

      it('keeps the queue behind a generated password warning', async () => {
        useBootstrapStore().ui.capabilities = { receipt: false };
        const fetchReceipt = vi.fn().mockRejectedValue(new Error('Read failed'));
        vi.mocked(useSecretStore).mockReturnValue({ ...useSecretStore(), fetchReceipt });
        const { instance, notices } = await failedSubmission();
        notices.enqueue('Another notice', 'info');

        await expect(instance.submit('generate')).resolves.toEqual(mockResponse);
        expect(notices.message).toBe('web.secrets.generated_password_not_shown');
        notices.hide();
        await nextTick();
        expect(notices.message).toBe('Another notice');
      });

      it('lets a queued notice appear after a successful retry', async () => {
        const { instance, notices } = await failedSubmission();
        notices.enqueue('Another notice', 'info');
        await expect(instance.submit()).resolves.toEqual(mockResponse);
        await nextTick();
        expect(notices.message).toBe('Another notice');
        expect(notices.isVisible).toBe(true);
      });
    });

    describe.each(['conceal', 'generate'] as const)('%s submission in flight', (mode) => {
      it('skips same-tick and later duplicates while a request is pending', async () => {
        const request = deferred<typeof mockResponse>();
        const { instance, dispatch, onSuccess } = prepareSubmission(mode);
        dispatch.mockReturnValueOnce(request.promise);
        const validate = vi.spyOn(instance.validation, mode === 'conceal' ? 'validate' : 'validateGenerate');
        const notify = vi.spyOn(useNotificationsStore(), 'show');

        const first = instance.submit(mode);
        const sameTick = await instance.submit(mode);
        const busyAfterSameTick = instance.isSubmitting.value;
        instance.operations.updateField('recipient', 'invalid-email');
        const whilePending = await instance.submit(mode);
        const busyBeforeResponse = instance.isSubmitting.value;

        request.resolve(mockResponse);
        await expect(first).resolves.toEqual(mockResponse);

        expect({
          duplicates: [sameTick, whilePending],
          busyAfterSameTick,
          busyBeforeResponse,
          validationCount: validate.mock.calls.length,
          requests: dispatch.mock.calls.length,
          notices: notify.mock.calls.length,
        }).toEqual({
          duplicates: [undefined, undefined],
          busyAfterSameTick: true,
          busyBeforeResponse: true,
          validationCount: 1,
          requests: 1,
          notices: 0,
        });
        expect(dispatch).toHaveBeenCalledWith(expect.objectContaining({ kind: mode, ttl: 3600 }));
        expect(onSuccess).toHaveBeenCalledExactlyOnceWith(mockResponse, {
          type: mode,
          hasPassphrase: false,
        });
        expect(instance.isSubmitting.value).toBe(false);
      });

      it('stays busy until the async success callback finishes', async () => {
        const callback = deferred<void>();
        const onSuccess = vi.fn().mockReturnValueOnce(callback.promise);
        const { instance, dispatch } = prepareSubmission(mode, onSuccess);
        const first = instance.submit(mode);
        await vi.waitFor(() => expect(onSuccess).toHaveBeenCalledTimes(1));

        const duplicate = await instance.submit(mode);
        const busyDuringCallback = instance.isSubmitting.value;
        callback.resolve(undefined);
        await expect(first).resolves.toEqual(mockResponse);

        expect(duplicate).toBeUndefined();
        expect(busyDuringCallback).toBe(true);
        expect(dispatch).toHaveBeenCalledTimes(1);
        expect(onSuccess).toHaveBeenCalledExactlyOnceWith(mockResponse, {
          type: mode,
          hasPassphrase: false,
        });
        expect(instance.isSubmitting.value).toBe(false);
      });

      it('clears busy state after an API failure and permits an explicit retry', async () => {
        const { instance, dispatch, onSuccess } = prepareSubmission(mode);
        const notify = vi.spyOn(useNotificationsStore(), 'show');
        const logs = captureAppLogs();
        dispatch.mockRejectedValueOnce(new Error('Synthetic request failed'));

        await expect(instance.submit(mode)).resolves.toBeUndefined();
        expect(dispatch).toHaveBeenCalledTimes(1);
        expect(onSuccess).not.toHaveBeenCalled();
        expect(notify).toHaveBeenCalledTimes(1);
        expect(logs.error).toHaveBeenCalledWith(expect.objectContaining({ message: 'Synthetic request failed' }));
        expect(instance.isSubmitting.value).toBe(false);

        await expect(instance.submit(mode)).resolves.toEqual(mockResponse);
        expect(dispatch).toHaveBeenCalledTimes(2);
        expect(onSuccess).toHaveBeenCalledExactlyOnceWith(mockResponse, {
          type: mode,
          hasPassphrase: false,
        });
        expect(instance.isSubmitting.value).toBe(false);
      });
    });

    it.each(['conceal', 'generate'] as const)(
      'tells onSuccess what the %s request carried, not what the form says later',
      async (mode) => {
        const request = deferred<typeof mockResponse>();
        const { instance, dispatch, onSuccess } = prepareSubmission(mode);
        dispatch.mockReturnValueOnce(request.promise);
        instance.operations.updateField('passphrase', 'synthetic-passphrase');

        const pending = instance.submit(mode);
        instance.operations.updateField('passphrase', '');
        request.resolve(mockResponse);
        await pending;

        expect(dispatch).toHaveBeenCalledWith(
          expect.objectContaining({ passphrase: 'synthetic-passphrase' })
        );
        expect(onSuccess).toHaveBeenCalledExactlyOnceWith(mockResponse, {
          type: mode,
          hasPassphrase: true,
        });
      }
    );

    it('does not block an independent form instance', async () => {
      const request = deferred<typeof mockResponse>();
      const { instance: first, dispatch } = prepareSubmission('conceal');
      dispatch.mockReturnValueOnce(request.promise);
      const second = useSecretConcealer();
      fillForm(second, 'conceal');

      const pending = first.submit('conceal');
      await expect(second.submit('conceal')).resolves.toEqual(mockResponse);
      expect(dispatch).toHaveBeenCalledTimes(2);
      expect(first.isSubmitting.value).toBe(true);
      expect(second.isSubmitting.value).toBe(false);

      request.resolve(mockResponse);
      await expect(pending).resolves.toEqual(mockResponse);
      expect(first.isSubmitting.value).toBe(false);
    });

    it.skip('handles successful secret sharing', async () => {
      const { submit, isSubmitting } = useSecretConcealer({
        onSuccess: async (response) => {
          mockRouter.push({
            name: 'Receipt link',
            params: { receiptIdentifier: response.record.receipt.identifier },
          });
        },
      });

      // Execute
      await submit('conceal');

      // Verify
      expect(isSubmitting.value).toBe(false);
      expect(mockRouter.push).toHaveBeenCalledWith({
        name: 'Receipt link',
        params: { receiptIdentifier: 'test-receipt-key' },
      });
    });

    it('handles validation errors', async () => {
      const store: Partial<ReturnType<typeof useSecretStore>> = {
        conceal: vi.fn().mockRejectedValue(new Error('Validation failed')),
        generate: vi.fn().mockRejectedValue(new Error('Validation failed')),
        setApiMode: vi.fn(),
      };
      vi.mocked(useSecretStore).mockReturnValue(store as ReturnType<typeof useSecretStore>);

      const { submit, isSubmitting } = useSecretConcealer();

      await submit('conceal');

      expect(isSubmitting.value).toBe(false);
      expect(mockRouter.push).not.toHaveBeenCalled();
    });
  });

  describe('form mode handling', () => {
    beforeEach(() => {
      const store: Partial<ReturnType<typeof useSecretStore>> = {
        conceal: vi.fn().mockResolvedValue({ record: { receipt: { key: 'test' } } }),
        generate: vi.fn().mockResolvedValue({ record: { receipt: { key: 'test' } } }),
        setApiMode: vi.fn(),
      };
      vi.mocked(useSecretStore).mockReturnValue(store as ReturnType<typeof useSecretStore>);
    });

    it('can submit in generate mode', async () => {
      const { submit } = useSecretConcealer();

      await submit('generate');

      expect(vi.mocked(useSecretStore)).toHaveBeenCalled();
    });

    it('can submit in conceal mode', async () => {
      const { submit } = useSecretConcealer();

      await submit('conceal');

      expect(vi.mocked(useSecretStore)).toHaveBeenCalled();
    });

    it('sends the form display_type with a conceal payload', async () => {
      const store: Partial<ReturnType<typeof useSecretStore>> = {
        conceal: vi.fn().mockResolvedValue({ record: { receipt: { key: 'test' } } }),
        generate: vi.fn(),
        setApiMode: vi.fn(),
      };
      vi.mocked(useSecretStore).mockReturnValue(store as ReturnType<typeof useSecretStore>);

      const { operations, submit } = useSecretConcealer();
      operations.updateField('secret', '# hello');
      operations.updateField('display_type', 'markdown');

      await submit('conceal');

      expect(store.conceal).toHaveBeenCalledWith(
        expect.objectContaining({ kind: 'conceal', secret: '# hello', display_type: 'markdown' })
      );
    });

    it('defaults display_type to text on conceal', async () => {
      const store: Partial<ReturnType<typeof useSecretStore>> = {
        conceal: vi.fn().mockResolvedValue({ record: { receipt: { key: 'test' } } }),
        generate: vi.fn(),
        setApiMode: vi.fn(),
      };
      vi.mocked(useSecretStore).mockReturnValue(store as ReturnType<typeof useSecretStore>);

      const { form, operations, submit } = useSecretConcealer();
      expect(form.display_type).toBe('text');
      operations.updateField('secret', 'hello');

      await submit('conceal');

      expect(store.conceal).toHaveBeenCalledWith(expect.objectContaining({ display_type: 'text' }));
    });

    it('does not send display_type with a generate payload', async () => {
      const store: Partial<ReturnType<typeof useSecretStore>> = {
        conceal: vi.fn(),
        generate: vi.fn().mockResolvedValue({ record: { receipt: { key: 'test' } } }),
        setApiMode: vi.fn(),
      };
      vi.mocked(useSecretStore).mockReturnValue(store as ReturnType<typeof useSecretStore>);

      const { operations, submit } = useSecretConcealer();
      operations.updateField('display_type', 'markdown');

      await submit('generate');

      expect(store.generate).toHaveBeenCalledTimes(1);
      const payload = vi.mocked(store.generate!).mock.calls[0][0] as Record<string, unknown>;
      expect(payload.kind).toBe('generate');
      expect('display_type' in payload).toBe(false);
    });

    it('puts display_type back to text when a refresh turns Markdown off', async () => {
      const bootstrapStore = useBootstrapStore();
      bootstrapStore.$patch({ features: { markdown: true } });

      const { form, operations } = useSecretConcealer();
      operations.updateField('display_type', 'markdown');
      await nextTick();
      expect(form.display_type).toBe('markdown');

      bootstrapStore.$patch({ features: { markdown: false } });
      await nextTick();

      expect(form.display_type).toBe('text');
    });

    it.each(['conceal', 'generate'] as const)(
      'applies the selected organization to %s, including a switch while editing',
      async kind => {
        const bootstrap = useBootstrapStore();
        bootstrap.$patch({
          authenticated: true,
          organization: { objid: 'a', extid: 'on-a', display_name: 'A', is_default: true },
          secret_options: { default_ttl: 2592000, ttl_options: [60, 604800, 2592000] },
        });
        const organizations = useOrganizationStore();
        const original = organizations.currentOrganization!;
        const { form, operations, submit, validation } = useSecretConcealer();
        operations.updateField('secret', 'content');
        operations.updateField('recipient', 'one@sub.example.com');
        organizations.setCurrentOrganization({
          ...original, objid: 'b', extid: 'on-b', sharing_policy: {
            passphrase_required: true, max_ttl: 604800,
            recipient_email_mode: 'restricted', recipient_email_domains: ['example.com'],
          },
        });
        expect(form.ttl).toBe(604800);
        operations.updateField('passphrase', '   ');
        await submit(kind);
        expect(validation.errors.has('passphrase')).toBe(true);
        expect(validation.errors.has('recipient')).toBe(true);
        expect(useSecretStore()[kind]).not.toHaveBeenCalled();

        operations.updateField('passphrase', 'some passphrase');
        operations.updateField('recipient', 'first@example.com, second@example.com');
        await submit(kind);
        expect(validation.errors.has('recipient')).toBe(true);
        expect(useSecretStore()[kind]).not.toHaveBeenCalled();

        operations.updateField('recipient', 'one@EXAMPLE.com');
        await submit(kind);
        expect(useSecretStore()[kind]).toHaveBeenCalledWith(expect.objectContaining({
          recipient: 'one@EXAMPLE.com', ttl: 604800,
        }));
        organizations.setCurrentOrganization({
          ...original, sharing_policy: {
            passphrase_required: false, max_ttl: 60,
            recipient_email_mode: 'disabled', recipient_email_domains: [],
          },
        });
        expect(form.ttl).toBe(60);
        expect(form.recipient).toBe('');
      }
    );

    it('rejects generate submission with a malformed recipient email', async () => {
      const store: Partial<ReturnType<typeof useSecretStore>> = {
        conceal: vi.fn(),
        generate: vi.fn(),
        setApiMode: vi.fn(),
      };
      vi.mocked(useSecretStore).mockReturnValue(store as ReturnType<typeof useSecretStore>);

      const { form, operations, submit } = useSecretConcealer();
      operations.updateField('recipient', 'not-an-email');

      await submit('generate');

      expect(form.recipient).toBe('not-an-email');
      expect(store.generate).not.toHaveBeenCalled();
    });

    // useSecretForm checks the typed address against the selected policy:
    // the domain must match one listed domain after IDN conversion.
    // The server sends the listed domains already normalized (lower-case
    // A-labels). The error message tells the policy check from the schema's
    // email check, which runs first and suppresses the policy check.
    describe('recipient domain restriction', () => {
      // The i18n mock renders keys.
      const restricted = 'web.secrets.error_recipient_restricted';
      const submitted = 'submitted';
      const invalidEmail = 'invalid email';

      function selectPolicy(mode: 'restricted' | 'disabled' | 'unrestricted', domains: string[] = []) {
        const bootstrap = useBootstrapStore();
        bootstrap.$patch({
          authenticated: true,
          organization: { objid: 'a', extid: 'on-a', display_name: 'A', is_default: true },
          secret_options: { default_ttl: 3600, ttl_options: [60, 3600] },
        });
        const organizations = useOrganizationStore();
        organizations.setCurrentOrganization({
          ...organizations.currentOrganization!, sharing_policy: {
            passphrase_required: false, max_ttl: null,
            recipient_email_mode: mode, recipient_email_domains: domains,
          },
        });
      }

      async function outcome(kind: 'conceal' | 'generate', recipient: string) {
        const { operations, submit, validation } = useSecretConcealer();
        operations.updateField('secret', 'content');
        operations.updateField('recipient', recipient);
        await submit(kind);
        const store = useSecretStore();
        if (vi.mocked(store[kind]).mock.calls.length) {
          expect(store[kind]).toHaveBeenCalledWith(expect.objectContaining({ recipient }));
          return submitted;
        }
        const message = validation.errors.get('recipient');
        if (message === restricted) return restricted;
        expect(message).toBe('web.settings.profile.invalid_email');
        return invalidEmail;
      }

      describe.each(['conceal', 'generate'] as const)('%s', kind => {
        it.each([
          [['example.com'], 'user@example.com', submitted],
          [['example.com'], 'USER@Example.COM', submitted],
          [['example.com'], 'user@eng.example.com', restricted],
          [['example.com'], 'user@notexample.com', restricted],
          [['eng.example.com'], 'user@eng.example.com', submitted],
          [['eng.example.com'], 'user@example.com', restricted],
          [['example.com', 'eng.example.com'], 'user@eng.example.com', submitted],
          [['example.com', 'eng.example.com'], 'user@ops.example.com', restricted],
          [['xn--bcher-kva.example'], 'user@xn--bcher-kva.example', submitted],
          [['xn--bcher-kva.example'], 'user@XN--BCHER-KVA.example', submitted],
          [['xn--bcher-kva.example'], 'user@bücher.example', submitted],
          [['xn--e1afmkfd.xn--p1ai'], 'user@пример.рф', submitted],
          [['xn--e1afmkfd.xn--p1ai'], 'user@xn--e1afmkfd.xn--p1ai', submitted],
          [['xn--e1afmkfd.xn--p1ai'], 'user@xn--e1afmkfd.рф', submitted],
          [['xn--e1afmkfd.xn--p1ai'], 'user@mail.пример.рф', restricted],
          [['example.com'], 'user@example.xn--a', invalidEmail],
          [['example.com'], 'user@xn--p1ai', invalidEmail],
          [['example.com'], 'user@example.1', invalidEmail],
          [['example.com'], 'user@пример.рф', restricted],
          [['example.com'], 'a..b@пример.рф', invalidEmail],
          [['xn--bcher-kva.example'], 'Case+tag@BÜCHER.example', submitted],
          [['xn--bcher-kva.example'], 'user@bu\u0308cher.example', submitted],
          [['xn--bcher-kva.example'], 'user@mail.bücher.example', restricted],
          [['xn--bcher-kva.example'], 'user@bucher.example', restricted],
          [['xn--bcher-kva.example'], 'user@bücher.example.', invalidEmail],
          [['xn--bcher-kva.example'], 'user@-bücher.example', invalidEmail],
          [['xn--bcher-kva.example'], 'user@bücher-.example', invalidEmail],
          [['xn--bcher-kva.example'], 'user@bücher..example', invalidEmail],
          [['xn--bcher-kva.example'], 'user@bücher.example/path', invalidEmail],
          [['xn--bcher-kva.example'], 'a@b@bücher.example', invalidEmail],
          [['xn--bcher-kva.example'], 'user@ｂücher.example', invalidEmail],
          [['xn--bcher-kva.example'], 'user@bücher。example', invalidEmail],
          // Malformed addresses fail the schema email check before the policy.
          [['example.com'], 'a@b@example.com', invalidEmail],
          [['example.com'], '@example.com', invalidEmail],
          [['example.com'], 'user@', invalidEmail],
          [['example.com'], 'user@example.com.', invalidEmail],
          [['example.com'], 'user@-bad.example.com', invalidEmail],
          [['example.com'], 'user@bad-.example.com', invalidEmail],
          [['example.com'], `user@${'a'.repeat(64)}.example`, invalidEmail],
          [['example.com'], 'userexample.com', invalidEmail],
        ])('restricted to %j: %s is %s', async (domains, recipient, expected) => {
          selectPolicy('restricted', domains);
          expect(await outcome(kind, recipient)).toBe(expected);
        });

        it('refuses any address when recipient email is disabled', async () => {
          selectPolicy('disabled');
          expect(await outcome(kind, 'user@example.com')).toBe(restricted);
          expect(await outcome(kind, 'user@bücher.example')).toBe(restricted);
        });

        it('allows any valid address when unrestricted', async () => {
          selectPolicy('unrestricted');
          expect(await outcome(kind, 'user@unlisted.test')).toBe(submitted);
          vi.mocked(useSecretStore()[kind]).mockClear();
          expect(await outcome(kind, 'user@bücher.example')).toBe(submitted);
          vi.mocked(useSecretStore()[kind]).mockClear();
          expect(await outcome(kind, 'a@b@example.com')).toBe(invalidEmail);
        });
      });
    });
  });

  describe('API mode selection', () => {
    let mockSetApiMode: ReturnType<typeof vi.fn<(mode: ApiMode) => void>>;

    beforeEach(() => {
      mockSetApiMode = vi.fn<(mode: ApiMode) => void>();
      const store: Partial<ReturnType<typeof useSecretStore>> = {
        conceal: vi.fn().mockResolvedValue({ record: { receipt: { key: 'test' } } }),
        generate: vi.fn().mockResolvedValue({ record: { receipt: { key: 'test' } } }),
        setApiMode: mockSetApiMode,
      };
      vi.mocked(useSecretStore).mockReturnValue(store as ReturnType<typeof useSecretStore>);
    });

    describe('default behavior (usePublicApi not specified)', () => {
      it('uses authenticated mode when user is authenticated', async () => {
        mockAuthStore.isAuthenticated = true;
        const { submit } = useSecretConcealer();

        await submit('conceal');

        expect(mockSetApiMode).toHaveBeenCalledWith('authenticated');
      });

      it('uses public mode when user is not authenticated', async () => {
        mockAuthStore.isAuthenticated = false;
        const { submit } = useSecretConcealer();

        await submit('conceal');

        expect(mockSetApiMode).toHaveBeenCalledWith('public');
      });

      it('uses public mode when authentication state is null', async () => {
        mockAuthStore.isAuthenticated = null;
        const { submit } = useSecretConcealer();

        await submit('conceal');

        expect(mockSetApiMode).toHaveBeenCalledWith('public');
      });
    });

    describe('usePublicApi option', () => {
      it('forces public mode when usePublicApi is true, even if authenticated', async () => {
        mockAuthStore.isAuthenticated = true;
        const { submit } = useSecretConcealer({ usePublicApi: true });

        await submit('conceal');

        expect(mockSetApiMode).toHaveBeenCalledWith('public');
      });

      it('forces authenticated mode when usePublicApi is false, even if not authenticated', async () => {
        mockAuthStore.isAuthenticated = false;
        const { submit } = useSecretConcealer({ usePublicApi: false });

        await submit('conceal');

        expect(mockSetApiMode).toHaveBeenCalledWith('authenticated');
      });

      it('respects usePublicApi for generate mode', async () => {
        mockAuthStore.isAuthenticated = true;
        const { submit } = useSecretConcealer({ usePublicApi: true });

        await submit('generate');

        expect(mockSetApiMode).toHaveBeenCalledWith('public');
      });
    });
  });
});
