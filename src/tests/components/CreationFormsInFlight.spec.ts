// src/tests/components/CreationFormsInFlight.spec.ts
//
// What the two creation forms do between sending the create request and
// receiving its response, and what they show once it is there. Both forms run
// here with the real composables, stores, split button and router; only the
// HTTP call is held open.

import SecretForm from '@/apps/secret/components/form/SecretForm.vue';
import receiptRoutes from '@/apps/secret/routes/receipt';
import WorkspaceSecretForm from '@/apps/workspace/components/forms/WorkspaceSecretForm.vue';
import { watchNavigationAttempts } from '@/router/navigationAttempts';
import { secretOptionsSchema } from '@/schemas/contracts/bootstrap';
import { PASSWORD_READ_TIMEOUT_MS } from '@/shared/composables/useGeneratedPassword';
import { useLocalReceiptStore } from '@/shared/stores/localReceiptStore';
import { useNotificationsStore } from '@/shared/stores/notificationsStore';
import { createTestingPinia } from '@pinia/testing';
import {
  mockReceiptDetailsRaw,
  mockReceiptRecordRaw,
} from '@tests/fixtures/receipt.fixture';
import { createTestI18n } from '@tests/setup';
import { captureAppLogs } from '@tests/utils/appLogs';
import { dropFocus } from '@tests/utils/dropFocus';
import { useRealRouter } from '@tests/utils/routerSetup';
import { hasUnrecoverableContent } from '@/utils/unrecoverableContent';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { AxiosError, type AxiosResponse } from 'axios';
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

const password = 'synthetic-generated-value';
const shareUrl = 'https://fixture.invalid/secret/synthetic-result-1';

/** The first read of the receipt of a generated password, as the server sends it. */
const receiptRead = ({ record = {}, details = {} } = {}) => ({
  data: {
    record: { ...mockReceiptRecordRaw, share_url: shareUrl, ...record },
    details: { ...mockReceiptDetailsRaw, secret_value: password, ...details },
  },
});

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
  { stay = false, receiptPage = undefined as boolean | undefined, maxBytes = 10000 } = {}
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

  const get = vi.fn((_path: string, _options?: { timeout?: number }) =>
    Promise.resolve(receiptRead())
  );

  const ui = { enabled: true, capabilities: { receipt: receiptPage } };
  const secretOptions = secretOptionsSchema.parse({
    default_ttl: 3600,
    ttl_options: [3600],
    content: { maximum_length: maxBytes },
  });
  const pinia = createTestingPinia({
    createSpy: vi.fn,
    stubActions: false,
    initialState:
      name === 'SecretForm'
        ? { bootstrap: { ui, secret_options: secretOptions } }
        : {
            bootstrap: {
              ui,
              authenticated: true,
              authStatus: 'authenticated',
              cust: { extid: 'synthetic-customer', email: 'example@fixture.invalid', role: 'customer' },
              secret_options: secretOptions,
            },
            localReceipt: { workspaceMode: stay },
          },
  });

  const global = {
    provide: { api: { post, get } },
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
    get,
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

describe.each(forms)('%s draft size', (name) => {
  it('sends the corrected value on a submit in the same turn as the edit', async () => {
    const { textarea, post, respond } = await mountForm(name, { maxBytes: 6 });
    await textarea.setValue('before');
    textarea.element.value = 'é🍎';
    textarea.element.dispatchEvent(new Event('input', { bubbles: true }));
    textarea.element.form!.requestSubmit();
    await vi.waitFor(() => expect(post).toHaveBeenCalledTimes(1));
    const body = post.mock.calls[0][1] as { secret: { secret: string } };
    expect(body.secret.secret === 'é🍎').toBe(true);
    respond();
    await flushPromises();
  });

  it('generates from a blank editor without sending oversized whitespace', async () => {
    const { textarea, post, submitGenerate, respond } = await mountForm(name);
    await textarea.setValue(' '.repeat(10001));
    await submitGenerate();
    const [path, payload] = post.mock.calls[0];
    expect(path).toMatch(/\/secret\/generate$/);
    expect(Object.hasOwn((payload as { secret: object }).secret, 'secret')).toBe(false);
    respond();
    await flushPromises();
  });

  it.each([
    { kind: 'long paste', limit: 10000, fits: 'a'.repeat(9997) + 'end' },
    { kind: 'multibyte paste', limit: 6, fits: 'é🍎' },
  ])('keeps a $kind intact until the sender edits it to fit', async ({ limit, fits }) => {
    const { wrapper, post, textarea, respond } = await mountForm(name, { maxBytes: limit });
    const button = wrapper.get<HTMLButtonElement>('[data-testid="split-button-submit"]');
    const draft = fits + '!';
    await textarea.setValue(draft);

    // Native maxlength would cut off a paste before Vue sees it.
    expect(textarea.attributes('maxlength')).toBeUndefined();
    expect(textarea.element.value === draft).toBe(true);
    expect(textarea.attributes('aria-invalid')).toBe('true');
    const description = document.getElementById(textarea.attributes('aria-describedby')!);
    expect(description?.textContent).toContain('web.secrets.content_too_large');
    expect(button.element.disabled).toBe(true);
    await wrapper.get('form').trigger('submit');
    await flushPromises();
    expect(post).not.toHaveBeenCalled();

    await textarea.setValue(fits);
    expect(textarea.attributes('aria-invalid')).toBeUndefined();
    expect(wrapper.text()).not.toContain('web.secrets.content_too_large');
    expect(button.element.disabled).toBe(false);
    button.element.click();
    await vi.waitFor(() => expect(post).toHaveBeenCalledTimes(1));
    const body = post.mock.calls[0][1] as { secret: { secret: string } };
    expect(body.secret.secret === fits).toBe(true);
    respond();
    await flushPromises();
  });
});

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
  // What a generated password shows then is tested further down.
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

// The receipt page shows a generated password to its creator one time. While
// that page is turned off, the form reads the receipt and shows it instead.
describe.each(forms)('%s after a password was generated', (name) => {
  const panel = '[data-testid="generated-password-panel"]';
  const field = (wrapper: Mounted['wrapper'], which: 'password' | 'link') =>
    wrapper.find<HTMLInputElement>(`[data-testid="generated-password-${which}"]`);

  type Mounted = Awaited<ReturnType<typeof mountForm>>;

  /** Generates a password with the receipt page off and waits for the outcome. */
  async function generate(prepare?: (form: Mounted) => void) {
    const form = await mountForm(name, { receiptPage: false });
    prepare?.(form);
    await form.submitGenerate();
    form.respond();
    await flushPromises();
    return form;
  }

  /** Sends the form again. The action is the one selected before. */
  async function submitAgain({ wrapper, post, respond }: Mounted) {
    const before = post.mock.calls.length;
    wrapper.get<HTMLButtonElement>('[data-testid="split-button-submit"]').element.click();
    await vi.waitFor(() => expect(post).toHaveBeenCalledTimes(before + 1));
    respond();
    await flushPromises();
  }

  it('shows the password with its link, read once from the receipt', async () => {
    const { wrapper, get, notice } = await generate();

    expect(field(wrapper, 'password').element.value).toBe(password);
    expect(field(wrapper, 'link').element.value).toBe(shareUrl);
    const prefix = name === 'SecretForm' ? '/api/v3/guest' : '/api/v3';
    // With a time limit: the form is disabled until this read ends.
    expect(get).toHaveBeenCalledExactlyOnceWith(`${prefix}/receipt/syntheticReceipt1`, {
      timeout: PASSWORD_READ_TIMEOUT_MS,
    });
    expect(notice).not.toHaveBeenCalled();
  });

  it('leaves the one display to the receipt page while that page is on', async () => {
    const { wrapper, get, respond, submitGenerate, route } = await mountForm(name);
    await submitGenerate();

    respond();
    await flushPromises();

    expect(route()).toBe('/receipt/syntheticReceipt1');
    expect(get).not.toHaveBeenCalled();
    expect(wrapper.find(panel).exists()).toBe(false);
  });

  it('does not read the receipt of a secret the creator typed', async () => {
    const { wrapper, get, respond, submitDraft } = await mountForm(name, { receiptPage: false });
    await submitDraft();

    respond();
    await flushPromises();

    expect(get).not.toHaveBeenCalled();
    expect(wrapper.find(panel).exists()).toBe(false);
  });

  it('does not use up the display for a creator who went to another page', async () => {
    const { router, get, respond, submitGenerate, notice } = await mountForm(name, {
      receiptPage: false,
    });
    await submitGenerate();
    await router.push('/elsewhere');

    respond();
    await flushPromises();

    expect(get).not.toHaveBeenCalled();
    expect(notice).toHaveBeenCalledExactlyOnceWith('web.receipt.created_success', 'success', 'top');
  });

  it('keeps the password out of the browser storage and the created event', async () => {
    const { wrapper } = await generate();

    expect(field(wrapper, 'password').element.value).toBe(password);
    // Everything the page writes down, not only what it shows.
    const kept = JSON.stringify([
      { ...sessionStorage },
      { ...localStorage },
      wrapper.emitted('created'),
    ]);
    expect(kept).toContain('synthetic-result-1');
    expect(kept).not.toContain(password);
  });

  it('shows the password without a link when the link was emailed', async () => {
    const { wrapper } = await generate(({ get }) =>
      get.mockResolvedValue(receiptRead({ details: { show_recipients: true } }))
    );

    expect(field(wrapper, 'password').element.value).toBe(password);
    expect(field(wrapper, 'link').exists()).toBe(false);
  });

  // The server decides, for example when the time limit is 0 or over. The
  // receipt page shows no password then either.
  it.each([
    { when: 'the server sends no password', details: { secret_value: null } },
    { when: 'the receipt withholds it', details: { show_secret: false } },
  ])('shows nothing and reports nothing when $when', async ({ details }) => {
    const { wrapper, notice } = await generate(({ get }) =>
      get.mockResolvedValue(receiptRead({ details }))
    );

    expect(wrapper.find(panel).exists()).toBe(false);
    expect(notice).not.toHaveBeenCalled();
    expect(hasUnrecoverableContent()).toBe(false);
  });

  it('does not read a password that has a passphrase', async () => {
    const { wrapper, get, notice } = await generate(({ setPassphrase }) =>
      setPassphrase('synthetic-passphrase')
    );

    expect(get).not.toHaveBeenCalled();
    expect(wrapper.find(panel).exists()).toBe(false);
    expect(notice).not.toHaveBeenCalled();
  });

  /** A receipt request that stays open until `answer()`. */
  function holdRead(form: Mounted) {
    let answer!: () => void;
    form.get.mockReturnValue(
      new Promise((resolve) => {
        answer = () => resolve(receiptRead());
      })
    );
    return () => answer();
  }

  it('says so when the creator leaves the page during the read', async () => {
    let answer!: () => void;
    const { wrapper, notice } = await generate((form) => {
      answer = holdRead(form);
    });
    expect(notice).not.toHaveBeenCalled();
    wrapper.unmount();

    answer();
    await flushPromises();

    // The server gave the password out, and nobody saw it.
    expect(notice).toHaveBeenCalledExactlyOnceWith(
      'web.secrets.generated_password_not_shown',
      'warning',
      'top'
    );
    expect(hasUnrecoverableContent()).toBe(false);
  });

  it('keeps the page from reloading by itself during the read', async () => {
    let answer!: () => void;
    const { wrapper } = await generate((form) => {
      answer = holdRead(form);
    });
    expect(wrapper.find(panel).exists()).toBe(false);
    expect(hasUnrecoverableContent()).toBe(true);

    answer();
    await flushPromises();
    expect(field(wrapper, 'password').element.value).toBe(password);
  });

  it('reports nothing when receipt requests are turned off for guests', async () => {
    const refused = new AxiosError('Synthetic refusal', undefined, undefined, undefined, {
      status: 403,
    } as AxiosResponse);
    const { wrapper, notice } = await generate(({ get }) => get.mockRejectedValue(refused));

    expect(wrapper.find(panel).exists()).toBe(false);
    expect(notice).not.toHaveBeenCalled();
  });

  it('says that the password was created when it cannot be read', async () => {
    const logs = captureAppLogs();
    const { wrapper, textarea, notice } = await generate(({ get }) =>
      get.mockRejectedValue(new Error('Synthetic failure'))
    );

    expect(notice).toHaveBeenCalledExactlyOnceWith(
      'web.secrets.generated_password_not_shown',
      'warning',
      'top'
    );
    expect(wrapper.emitted('created')).toHaveLength(1);
    expect(textarea.element.value).toBe('');
    expect(wrapper.find(panel).exists()).toBe(false);
    expect(
      wrapper.get<HTMLButtonElement>('[data-testid="split-button-submit"]').element.disabled
    ).toBe(false);
    expect(hasUnrecoverableContent()).toBe(false);
    expect(logs.warn).toHaveBeenCalledExactlyOnceWith(
      '[useGeneratedPassword] Generated password not read',
      { reason: 'Synthetic failure' }
    );
  });

  it('does not generate another password when the copy button is pressed', async () => {
    const writeText = vi.fn().mockResolvedValue(undefined);
    vi.spyOn(window, 'navigator', 'get').mockReturnValue({
      clipboard: { writeText },
      platform: '',
    } as unknown as Navigator);
    const { wrapper, post } = await generate();

    wrapper.get<HTMLElement>('[data-testid="generated-password-copy-password"]').element.click();
    wrapper.get<HTMLElement>('[data-testid="generated-password-copy-link"]').element.click();
    await flushPromises();
    vi.restoreAllMocks();

    expect(writeText.mock.calls).toEqual([[password], [shareUrl]]);
    expect(post).toHaveBeenCalledTimes(1);
  });

  it('keeps the page from reloading by itself until the password is dismissed', async () => {
    const { wrapper } = await generate();
    expect(hasUnrecoverableContent()).toBe(true);

    await wrapper.get('[data-testid="generated-password-dismiss"]').trigger('click');
    await flushPromises();

    expect(hasUnrecoverableContent()).toBe(false);
    expect(wrapper.find(panel).exists()).toBe(false);
    // The button is gone; the creator is back at the generator.
    expect(document.activeElement).toBe(wrapper.get('h4[tabindex="-1"]').element);
  });

  it('goes back to the text field when that is what the form shows', async () => {
    const { wrapper, textarea } = await generate();
    await wrapper.get('[data-testid="split-button-dropdown-toggle"]').trigger('click');
    await wrapper.get('[data-testid="split-button-option-create-link"]').trigger('click');

    await wrapper.get('[data-testid="generated-password-dismiss"]').trigger('click');
    await flushPromises();

    expect(document.activeElement).toBe(textarea.element);
  });

  it('replaces the password on screen with the next one', async () => {
    const form = await generate();
    form.get.mockResolvedValue(receiptRead({ details: { secret_value: 'synthetic-second' } }));

    await submitAgain(form);

    expect(field(form.wrapper, 'password').element.value).toBe('synthetic-second');
    expect(form.wrapper.findAll(panel)).toHaveLength(1);
    expect(document.activeElement).toBe(form.wrapper.get(panel).element);
  });

  it('does not leave an older password on screen for one with a passphrase', async () => {
    const form = await generate();
    form.setPassphrase('synthetic-passphrase');

    await submitAgain(form);

    expect(form.wrapper.emitted('created')).toHaveLength(2);
    expect(form.get).toHaveBeenCalledTimes(1);
    expect(form.wrapper.find(panel).exists()).toBe(false);
  });

  it('stays when the creator makes a link for a text of their own next', async () => {
    const form = await generate();
    await form.wrapper.get('[data-testid="split-button-dropdown-toggle"]').trigger('click');
    await form.wrapper.get('[data-testid="split-button-option-create-link"]').trigger('click');
    await form.textarea.setValue('synthetic draft');

    await submitAgain(form);

    expect(form.wrapper.emitted('created')).toHaveLength(2);
    expect(field(form.wrapper, 'password').element.value).toBe(password);
  });

  it('does not leave an older password on screen when leaving was cancelled', async () => {
    const form = await generate();
    form.router.beforeEach((to) => to.path !== '/elsewhere');
    form.wrapper.get<HTMLButtonElement>('[data-testid="split-button-submit"]').element.click();
    await vi.waitFor(() => expect(form.post).toHaveBeenCalledTimes(2));
    await form.router.push('/elsewhere');

    form.respond();
    await flushPromises();

    // The attempt to leave counts, so the new password is not read.
    expect(form.get).toHaveBeenCalledTimes(1);
    expect(form.wrapper.find(panel).exists()).toBe(false);
    expect(form.notice).toHaveBeenCalledExactlyOnceWith(
      'web.receipt.created_success',
      'success',
      'top'
    );
  });

  it('keeps the only display of a password when the next request fails', async () => {
    captureAppLogs();
    const form = await generate();
    form.wrapper.get<HTMLButtonElement>('[data-testid="split-button-submit"]').element.click();
    await vi.waitFor(() => expect(form.post).toHaveBeenCalledTimes(2));

    form.fail();
    await flushPromises();

    expect(field(form.wrapper, 'password').element.value).toBe(password);
  });

  it('takes the older password off the screen before the next one is there', async () => {
    const form = await generate();
    const answer = holdRead(form);

    await submitAgain(form);

    expect(form.wrapper.emitted('created')).toHaveLength(2);
    expect(form.wrapper.find(panel).exists()).toBe(false);
    answer();
    await flushPromises();
    expect(form.wrapper.find(panel).exists()).toBe(true);
  });

  it('does not leave an older password beside the link of one it could not read', async () => {
    captureAppLogs();
    const form = await generate();
    form.get.mockRejectedValue(new Error('Synthetic failure'));

    await submitAgain(form);

    expect(form.wrapper.find(panel).exists()).toBe(false);
  });

  it('moves the focus to the panel', async () => {
    const form = await mountForm(name, { receiptPage: false });
    await form.submitGenerate();
    // A browser takes the focus from the disabled button.
    (document.activeElement as HTMLElement | null)?.blur();

    form.respond();
    await flushPromises();

    expect(document.activeElement).toBe(form.wrapper.get(panel).element);
  });
});
