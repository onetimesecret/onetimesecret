// src/tests/components/CreationFormsInFlight.spec.ts
//
// What the two creation forms do between sending the create request and
// receiving its response. Both forms run here with the real composables,
// stores, split button and router; only the HTTP call is held open.

import SecretForm from '@/apps/secret/components/form/SecretForm.vue';
import receiptRoutes from '@/apps/secret/routes/receipt';
import WorkspaceSecretForm from '@/apps/workspace/components/forms/WorkspaceSecretForm.vue';
import { watchNavigationAttempts } from '@/router/navigationAttempts';
import { useLocalReceiptStore } from '@/shared/stores/localReceiptStore';
import { useNotificationsStore } from '@/shared/stores/notificationsStore';
import { createTestingPinia } from '@pinia/testing';
import { createTestI18n } from '@tests/setup';
import { captureAppLogs } from '@tests/utils/appLogs';
import { dropFocus } from '@tests/utils/dropFocus';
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
      receipt: { identifier: 'syntheticReceipt1', shortid: 'receipt1' },
      secret: { identifier: 'synthetic-result-1', shortid: 'secret1', secret_ttl: 3600 },
      share_domain: 'fixture.invalid',
    },
  },
};

type FormName = 'SecretForm' | 'WorkspaceSecretForm';

const blank = { render: () => null };

/**
 * Mounts one of the forms with a create request that stays open until
 * `respond()` or `fail()`. `stay` is the form's Stay mode: the creator remains on the
 * page after a secret link is created. `receiptPage` is ui.capabilities.receipt,
 * unset by default.
 */
async function mountForm(
  name: FormName,
  { stay = false, receiptPage = undefined as boolean | undefined } = {}
) {
  const home = name === 'SecretForm' ? '/' : '/dashboard';
  const router = createRouter({
    history: createMemoryHistory(),
    routes: [
      { path: home, component: blank },
      { path: '/elsewhere', component: blank },
      { path: '/not-found', name: 'NotFound', component: blank },
      // The app's own guard decides whether the receipt page opens.
      {
        path: '/receipt/:receiptIdentifier',
        component: blank,
        beforeEnter: receiptRoutes[0].beforeEnter,
      },
    ],
  });
  // As the app's router does (src/router/index.ts).
  watchNavigationAttempts(router);
  await router.push(home);

  let respond!: () => void;
  let fail!: () => void;
  const post = vi.fn(
    (_path: string, _body: unknown) =>
      new Promise<typeof created>((resolve, reject) => {
        respond = () => resolve(created);
        fail = () => reject(new Error('Synthetic failure'));
      })
  );

  const ui = { enabled: true, capabilities: { receipt: receiptPage } };
  const pinia = createTestingPinia({
    createSpy: vi.fn,
    stubActions: false,
    initialState:
      name === 'SecretForm'
        ? { bootstrap: { ui, secret_options: { default_ttl: 3600, ttl_options: [3600] } } }
        : {
            bootstrap: {
              ui,
              authenticated: true,
              authStatus: 'authenticated',
              cust: { extid: 'synthetic-customer', email: 'example@fixture.invalid', role: 'customer' },
              secret_options: { default_ttl: 3600, ttl_options: [3600] },
            },
            localReceipt: { workspaceMode: stay },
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
          props: { withGenerate: true, withRecipient: true, workspaceMode: stay },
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

  async function submitGenerate() {
    await wrapper.get('[data-testid="split-button-dropdown-toggle"]').trigger('click');
    await wrapper.get('[data-testid="split-button-option-generate-password"]').trigger('click');
    submit.click();
    await vi.waitFor(() => expect(post).toHaveBeenCalledTimes(1));
  }

  return {
    wrapper,
    router,
    post,
    respond: () => respond(),
    fail: () => fail(),
    textarea,
    setPassphrase,
    submitDraft,
    submitGenerate,
    receipts: () => useLocalReceiptStore(pinia).localReceipts,
    route: () => router.currentRoute.value.path,
    notice: vi.spyOn(useNotificationsStore(pinia), 'show'),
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

describe.each(forms)('%s when the create request fails', (name) => {
  it.each(['textarea', 'input:not([type="checkbox"])', '[data-testid="split-button-submit"]'])(
    'puts the focus back on %s',
    async (selector) => {
      captureAppLogs();
      const { wrapper, fail, textarea, submitDraft } = await mountForm(name);
      // The submit button can take the focus once there is a draft.
      await textarea.setValue('synthetic draft');
      const control = wrapper.get<HTMLElement>(`form ${selector}`).element;
      control.focus();
      expect(document.activeElement).toBe(control);
      await submitDraft();
      dropFocus();

      fail();
      await flushPromises();

      expect(document.activeElement).toBe(control);
    }
  );

  it('leaves the focus where the creator moved it meanwhile', async () => {
    captureAppLogs();
    const { textarea, fail, submitDraft } = await mountForm(name);
    const elsewhere = document.body.appendChild(document.createElement('button'));
    textarea.element.focus();
    await submitDraft();
    dropFocus();
    elsewhere.focus();

    fail();
    await flushPromises();

    expect(document.activeElement).toBe(elsewhere);
    elsewhere.remove();
  });
});

describe.each(forms)('%s when the response arrives late', (name) => {
  const receipt = '/receipt/syntheticReceipt1';

  it('opens the receipt when the creator stayed on the page', async () => {
    const { wrapper, respond, submitDraft, route, notice } = await mountForm(name);
    await submitDraft();

    respond();
    await flushPromises();

    expect(wrapper.emitted('created')).toHaveLength(1);
    expect(route()).toBe(receipt);
    expect(notice).not.toHaveBeenCalled();
  });

  it('leaves the creator on the page they went to meanwhile', async () => {
    const { wrapper, router, respond, submitDraft, route, notice } = await mountForm(name);
    const visited = vi.fn();
    router.afterEach((to) => visited(to.path));
    await submitDraft();
    await router.push('/elsewhere');

    respond();
    await flushPromises();

    expect(wrapper.emitted('created')).toHaveLength(1);
    expect(route()).toBe('/elsewhere');
    expect(visited.mock.calls).toEqual([['/elsewhere']]);
    // The creator is told the secret exists, since no receipt page says so.
    expect(notice).toHaveBeenCalledExactlyOnceWith('web.receipt.created_success', 'success', 'top');
  });

  it('does not override a navigation that is still waiting on a guard', async () => {
    const { wrapper, router, respond, submitDraft, route } = await mountForm(name);
    let release!: () => void;
    const held = new Promise<void>((resolve) => {
      release = resolve;
    });
    router.beforeEach(async (to) => {
      if (to.path === '/elsewhere') await held;
    });
    await submitDraft();
    const leaving = router.push('/elsewhere');

    respond();
    await flushPromises();
    release();
    await leaving;

    expect(wrapper.emitted('created')).toHaveLength(1);
    expect(route()).toBe('/elsewhere');
  });

  it('does not open the receipt for a request sent during another navigation', async () => {
    const { wrapper, router, post, respond, textarea, route } = await mountForm(name);
    let release!: (allow: boolean) => void;
    const held = new Promise<boolean>((resolve) => {
      release = resolve;
    });
    router.beforeEach((to) => (to.path === '/elsewhere' ? held : true));
    const leaving = router.push('/elsewhere');
    await textarea.setValue('synthetic draft');
    wrapper.get<HTMLButtonElement>('[data-testid="split-button-submit"]').element.click();
    await vi.waitFor(() => expect(post).toHaveBeenCalledTimes(1));

    // The other navigation is cancelled; the creator is still on the form's page.
    release(false);
    await leaving;
    respond();
    await flushPromises();

    expect(wrapper.emitted('created')).toHaveLength(1);
    expect(route()).not.toBe(receipt);
  });

  it('says the secret was created when the receipt page cannot open', async () => {
    const { router, respond, submitDraft, route, notice, textarea } = await mountForm(name);
    router.beforeEach((to) => {
      if (to.path === receipt) throw new Error('Synthetic guard failure');
    });
    await submitDraft();

    respond();
    await flushPromises();

    expect(route()).not.toBe(receipt);
    // The form is empty by then, so nothing else says what happened.
    expect(textarea.element.value).toBe('');
    expect(notice).toHaveBeenCalledExactlyOnceWith('web.receipt.created_success', 'success', 'top');
  });

  it('says the secret was created when a guard redirects from the receipt page', async () => {
    const { router, respond, submitDraft, route, notice } = await mountForm(name);
    router.beforeEach((to) => (to.path === receipt ? '/elsewhere' : true));
    await submitDraft();

    respond();
    await flushPromises();

    expect(route()).toBe('/elsewhere');
    expect(notice).toHaveBeenCalledExactlyOnceWith('web.receipt.created_success', 'success', 'top');
  });

  it('says the secret was created when the creator leaves while the receipt page opens', async () => {
    const { router, respond, submitDraft, route, notice } = await mountForm(name);
    let release!: () => void;
    const held = new Promise<void>((resolve) => {
      release = resolve;
    });
    router.beforeEach(async (to) => {
      if (to.path === receipt) await held;
    });
    await submitDraft();
    respond();
    await flushPromises();
    await router.push('/elsewhere');
    expect(notice).not.toHaveBeenCalled();

    release();
    await flushPromises();

    expect(route()).toBe('/elsewhere');
    expect(notice).toHaveBeenCalledExactlyOnceWith('web.receipt.created_success', 'success', 'top');
  });

  // The receipt page is where the creator gets the link. Without it they stay
  // where the list of recent secrets has the link, generated passwords included.
  describe('with the receipt page turned off (ui.capabilities.receipt)', () => {
    const home = name === 'SecretForm' ? '/' : '/dashboard';

    it.each(['a secret link', 'a generated password'])(
      'stays on the page after %s is created',
      async (kind) => {
        const form = await mountForm(name, { receiptPage: false });
        await (kind === 'a secret link' ? form.submitDraft() : form.submitGenerate());

        form.respond();
        await flushPromises();

        expect(form.route()).toBe(home);
        expect(form.wrapper.emitted('created')?.[0]?.[0]).toMatchObject({
          secretExtid: 'synthetic-result-1',
        });
        expect(form.notice).not.toHaveBeenCalled();
      }
    );

    it('tells a creator who went to another page that the secret was created', async () => {
      const { router, respond, submitDraft, route, notice } = await mountForm(name, {
        receiptPage: false,
      });
      await submitDraft();
      await router.push('/elsewhere');

      respond();
      await flushPromises();

      expect(route()).toBe('/elsewhere');
      expect(notice).toHaveBeenCalledExactlyOnceWith('web.receipt.created_success', 'success', 'top');
    });
  });

  it('opens the receipt of a generated password in Stay mode', async () => {
    const { respond, submitGenerate, route } = await mountForm(name, { stay: true });
    await submitGenerate();

    respond();
    await flushPromises();

    expect(route()).toBe(receipt);
  });

  describe('in Stay mode', () => {
    const home = name === 'SecretForm' ? '/' : '/dashboard';

    it('stays on the page without a message when the creator did not leave', async () => {
      const { wrapper, respond, submitDraft, route, notice } = await mountForm(name, { stay: true });
      await submitDraft();

      respond();
      await flushPromises();

      expect(wrapper.emitted('created')).toHaveLength(1);
      expect(route()).toBe(home);
      expect(notice).not.toHaveBeenCalled();
    });

    it('tells a creator who went to another page that the secret was created', async () => {
      const { wrapper, router, respond, submitDraft, route, notice } = await mountForm(name, {
        stay: true,
      });
      await submitDraft();
      await router.push('/elsewhere');

      respond();
      await flushPromises();

      expect(wrapper.emitted('created')).toHaveLength(1);
      expect(route()).toBe('/elsewhere');
      // The list that shows the new entry is on the page they left.
      expect(notice).toHaveBeenCalledExactlyOnceWith('web.receipt.created_success', 'success', 'top');
    });

    it('tells a creator who is on their way to another page', async () => {
      const { router, respond, submitDraft, route, notice } = await mountForm(name, { stay: true });
      let release!: () => void;
      const held = new Promise<void>((resolve) => {
        release = resolve;
      });
      router.beforeEach(async (to) => {
        if (to.path === '/elsewhere') await held;
      });
      await submitDraft();
      const leaving = router.push('/elsewhere');

      respond();
      await flushPromises();
      release();
      await leaving;

      expect(route()).toBe('/elsewhere');
      expect(notice).toHaveBeenCalledExactlyOnceWith('web.receipt.created_success', 'success', 'top');
    });
  });
});
