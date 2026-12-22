// src/tests/components/CreationFormsInFlight.spec.ts
//
// What the two creation forms do between sending the create request and
// receiving its response. Both forms run here with the real composables,
// stores, split button and router; only the HTTP call is held open.

import SecretForm from '@/apps/secret/components/form/SecretForm.vue';
import WorkspaceSecretForm from '@/apps/workspace/components/forms/WorkspaceSecretForm.vue';
import { useLocalReceiptStore } from '@/shared/stores/localReceiptStore';
import { createTestingPinia } from '@pinia/testing';
import { createTestI18n } from '@tests/setup';
import { useRealRouter } from '@tests/utils/routerSetup';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ref } from 'vue';
import { createMemoryHistory, createRouter } from 'vue-router';

vi.mock('@/shared/composables/useDomainContext', () => ({
  useDomainContext: () => ({
    currentContext: ref({ domain: '', displayName: '', isCanonical: true }),
    isContextActive: ref(false),
    hasMultipleContexts: ref(false),
  }),
}));

useRealRouter();
enableAutoUnmount(afterEach);
afterEach(() => {
  sessionStorage.removeItem('onetimeReceiptCache');
  localStorage.removeItem('onetimeWorkspaceMode');
});

const created = {
  data: {
    record: {
      receipt: { identifier: 'synthetic-receipt-1', shortid: 'receipt1' },
      secret: { identifier: 'synthetic-result-1', shortid: 'secret1', secret_ttl: 3600 },
      share_domain: 'fixture.invalid',
    },
  },
};

type FormName = 'SecretForm' | 'WorkspaceSecretForm';

/** Mounts one of the forms with a create request that stays open until `respond()`. */
async function mountForm(name: FormName) {
  const home = name === 'SecretForm' ? '/' : '/dashboard';
  const router = createRouter({
    history: createMemoryHistory(),
    routes: [home, '/receipt/:receiptIdentifier', '/elsewhere'].map((path) => ({
      path,
      component: { render: () => null },
    })),
  });
  await router.push(home);

  let respond!: () => void;
  const post = vi.fn(
    (_path: string, _body: unknown) =>
      new Promise<typeof created>((resolve) => {
        respond = () => resolve(created);
      })
  );

  const pinia = createTestingPinia({
    createSpy: vi.fn,
    stubActions: false,
    initialState:
      name === 'SecretForm'
        ? { bootstrap: { secret_options: { default_ttl: 3600, ttl_options: [3600] } } }
        : {
            bootstrap: {
              authenticated: true,
              authStatus: 'authenticated',
              cust: { extid: 'synthetic-customer', email: 'example@fixture.invalid', role: 'customer' },
              secret_options: { default_ttl: 3600, ttl_options: [3600] },
            },
            localReceipt: { workspaceMode: true },
          },
  });

  const global = {
    provide: { api: { post } },
    plugins: [createTestI18n(), pinia, router],
    stubs: { OIcon: true },
  };
  const wrapper =
    name === 'SecretForm'
      ? mount(SecretForm, {
          props: { withGenerate: true, withRecipient: true },
          attachTo: document.body,
          global,
        })
      : mount(WorkspaceSecretForm, { attachTo: document.body, global });

  const submit = wrapper.get<HTMLButtonElement>('[data-testid="split-button-submit"]').element;
  const textarea = wrapper.get<HTMLTextAreaElement>('textarea');

  /** Sets the passphrase the way the form's own field or chip does. */
  function setPassphrase(value: string) {
    if (name === 'WorkspaceSecretForm') {
      (wrapper.vm as unknown as { updatePassphrase: (value: string) => void }).updatePassphrase(value);
      return;
    }
    const input = wrapper.get<HTMLInputElement>('[data-testid="secret-passphrase-input"]').element;
    input.value = value;
    input.dispatchEvent(new Event('input', { bubbles: true }));
  }

  async function submitDraft() {
    await textarea.setValue('synthetic draft');
    submit.click();
    await vi.waitFor(() => expect(post).toHaveBeenCalledTimes(1));
  }

  return {
    wrapper,
    router,
    post,
    respond: () => respond(),
    textarea,
    setPassphrase,
    submitDraft,
    receipts: () => useLocalReceiptStore(pinia).localReceipts,
  };
}

const forms: FormName[] = ['SecretForm', 'WorkspaceSecretForm'];

describe.each(forms)('%s while the create request is in flight', (name) => {
  it('disables every field of the form', async () => {
    const { wrapper, respond, submitDraft } = await mountForm(name);
    const fields = () =>
      wrapper
        .findAll<HTMLElement>('form input, form select, form textarea')
        .map((field) => field.element);
    expect(fields().length).toBeGreaterThan(name === 'SecretForm' ? 3 : 1);
    expect(fields().filter((field) => field.matches(':disabled'))).toEqual([]);

    await submitDraft();

    expect(fields().filter((field) => !field.matches(':disabled'))).toEqual([]);

    respond();
    await flushPromises();
  });

  it.each([
    { sent: 'synthetic-passphrase', later: '', expected: true },
    { sent: '', later: 'synthetic-passphrase', expected: false },
  ])(
    'records whether the request carried a passphrase (sent "$sent", field later "$later")',
    async ({ sent, later, expected }) => {
      const { wrapper, post, respond, setPassphrase, submitDraft, receipts } = await mountForm(name);
      setPassphrase(sent);
      await submitDraft();

      // The field changes after the request left, e.g. through a control
      // outside the form's own markup.
      setPassphrase(later);
      respond();
      await flushPromises();

      const body = post.mock.calls[0][1] as { secret: { passphrase?: string } };
      expect(body.secret.passphrase).toBe(sent || undefined);
      expect(wrapper.emitted('created')?.[0]?.[0]).toMatchObject({ hasPassphrase: expected });
      // The receipt list in the browser is kept for signed-out creators only.
      if (name === 'SecretForm') {
        expect(receipts().map((receipt) => receipt.hasPassphrase)).toEqual([expected]);
      }
    }
  );
});
