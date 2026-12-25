import SecretForm from '@/apps/secret/components/form/SecretForm.vue';
import { createError } from '@/schemas/errors';
import { useLocalReceiptStore } from '@/shared/stores/localReceiptStore';
import { useNotificationsStore } from '@/shared/stores/notificationsStore';
import { createTestingPinia } from '@pinia/testing';
import { createTestI18n } from '@tests/setup';
import { useRealRouter } from '@tests/utils/routerSetup';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ref } from 'vue';
import {
  createMemoryHistory,
  createRouter,
  isNavigationFailure,
  NavigationFailureType,
} from 'vue-router';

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
});

const receiptPath = '/receipt/synthetic-receipt-1';

async function mountCanonicalForm(workspaceMode = false) {
  const router = createRouter({
    history: createMemoryHistory(),
    routes: ['/', '/receipt/:receiptIdentifier'].map((path) => ({
      path,
      component: { render: () => null },
    })),
  });
  await router.push('/');

  let responseId = 0;
  const post = vi.fn(async (_path: string, _body: unknown) => {
    const id = ++responseId;
    return {
      data: {
        record: {
          receipt: { identifier: `synthetic-receipt-${id}`, shortid: `receipt${id}` },
          secret: { identifier: `synthetic-result-${id}`, shortid: `secret${id}`, secret_ttl: 3600 },
          share_domain: 'fixture.invalid',
        },
      },
    };
  });
  const pinia = createTestingPinia({
    createSpy: vi.fn,
    stubActions: false,
    initialState: {
      bootstrap: { secret_options: { default_ttl: 3600, ttl_options: [3600] } },
    },
  });
  const wrapper = mount(SecretForm, {
    props: { withGenerate: true, workspaceMode },
    attachTo: document.body,
    global: {
      provide: { api: { post } },
      plugins: [createTestI18n(), pinia, router],
      stubs: { OIcon: true },
    },
  });
  const form = wrapper.get('form');
  const submit = wrapper.get<HTMLButtonElement>('[data-testid="split-button-submit"]').element;
  const toggle = wrapper.get<HTMLButtonElement>('[data-testid="split-button-dropdown-toggle"]');
  const busy = () => form.attributes('aria-busy') === 'true';
  const route = () => router.currentRoute.value.path;
  const receipts = () => useLocalReceiptStore(pinia).localReceipts;
  const notice = vi.spyOn(useNotificationsStore(pinia), 'show');

  async function chooseGenerate() {
    await toggle.trigger('click');
    await wrapper.get('[data-testid="split-button-option-generate-password"]').trigger('click');
  }

  return { wrapper, router, post, form, submit, toggle, busy, route, receipts, notice, chooseGenerate };
}

describe('SecretForm receipt navigation', () => {
  it.each([true, false])('keeps Generate busy until a held receipt guard resolves to %s', async (allow) => {
    const { wrapper, router, post, form, submit, toggle, busy, route, receipts, chooseGenerate } =
      await mountCanonicalForm();
    let release!: (allow: boolean) => void;
    const pending = new Promise<boolean>((resolve) => {
      release = resolve;
    });
    const entered = vi.fn();
    const afterNavigation = vi.fn();
    router.beforeEach((to) => {
      if (!to.path.startsWith('/receipt/')) return;
      entered(to.path);
      return pending;
    });
    router.afterEach(afterNavigation);
    await chooseGenerate();
    submit.click();
    await vi.waitFor(() => expect(entered).toHaveBeenCalledWith(receiptPath));

    const during = {
      route: route(),
      busy: busy(),
      submitDisabled: submit.disabled,
      toggleDisabled: toggle.element.disabled,
      receipts: receipts().length,
    };
    await form.trigger('submit');
    await flushPromises();
    const requestsBeforeRelease = post.mock.calls.length;

    release(allow);
    await flushPromises();

    expect({ ...during, requestsBeforeRelease }).toEqual({
      route: '/',
      busy: true,
      submitDisabled: true,
      toggleDisabled: true,
      receipts: 1,
      requestsBeforeRelease: 1,
    });
    expect(post).toHaveBeenCalledTimes(1);
    expect(post).toHaveBeenCalledWith(expect.stringMatching(/\/secret\/generate$/), {
      secret: expect.objectContaining({ kind: 'generate' }),
    });
    expect(post.mock.calls[0]).not.toHaveProperty([1, 'secret', 'secret']);
    expect(wrapper.emitted('created')).toHaveLength(1);
    expect(route()).toBe(allow ? receiptPath : '/');
    expect(
      isNavigationFailure(afterNavigation.mock.lastCall?.[2], NavigationFailureType.aborted)
    ).toBe(!allow);
    expect(busy()).toBe(false);
    expect(submit.disabled).toBe(false);
    expect(toggle.element.disabled).toBe(false);
  });

  it('keeps the created receipt when navigation throws', async () => {
    const { wrapper, router, post, submit, busy, route, receipts, notice, chooseGenerate } =
      await mountCanonicalForm();
    const error = new Error('Synthetic receipt guard failure');
    const report = vi.fn();
    router.onError(report);
    router.beforeEach((to) => {
      if (to.path === receiptPath) throw error;
    });

    await chooseGenerate();
    submit.click();
    await vi.waitFor(() =>
      expect(report).toHaveBeenCalledWith(error, expect.any(Object), expect.any(Object))
    );
    await flushPromises();

    expect(post).toHaveBeenCalledTimes(1);
    expect(receipts()).toHaveLength(1);
    expect(wrapper.emitted('created')).toHaveLength(1);
    expect(route()).toBe('/');
    expect(busy()).toBe(false);
    // Not an error: the secret exists, and no receipt page says so.
    expect(notice).toHaveBeenCalledExactlyOnceWith('web.receipt.created_success', 'success', 'top');
  });

  it('allows a deliberate Generate retry after a request error', async () => {
    const { wrapper, post, submit, busy, route, receipts, chooseGenerate } = await mountCanonicalForm();
    post.mockRejectedValueOnce(createError('Synthetic generation failed', 'human'));
    await chooseGenerate();
    submit.click();
    await flushPromises();

    expect(post).toHaveBeenCalledTimes(1);
    expect(receipts()).toHaveLength(0);
    expect(wrapper.emitted('created')).toBeUndefined();
    expect(route()).toBe('/');
    expect(busy()).toBe(false);
    expect(submit.disabled).toBe(false);

    submit.click();
    await flushPromises();

    expect(post).toHaveBeenCalledTimes(2);
    expect(wrapper.emitted('created')).toHaveLength(1);
    expect(route()).toBe(receiptPath);
  });

  it('opens the receipt after Generate in Stay mode, as the workspace form does', async () => {
    const { wrapper, post, submit, busy, route, chooseGenerate } = await mountCanonicalForm(true);
    await chooseGenerate();
    submit.click();
    await flushPromises();

    expect(post).toHaveBeenCalledTimes(1);
    expect(post).toHaveBeenCalledWith(expect.stringMatching(/\/secret\/generate$/), expect.anything());
    expect(wrapper.emitted('created')).toHaveLength(1);
    expect(route()).toBe(receiptPath);
    expect(busy()).toBe(false);
  });

  it('stays on the page after Create Link in Stay mode', async () => {
    const { wrapper, router, post, submit, busy, route } = await mountCanonicalForm(true);
    const navigate = vi.spyOn(router, 'push');
    await wrapper.get<HTMLTextAreaElement>('textarea').setValue('synthetic draft');
    submit.click();
    await flushPromises();

    expect(post).toHaveBeenCalledTimes(1);
    expect(post).toHaveBeenCalledWith(expect.stringMatching(/\/secret\/conceal$/), expect.anything());
    expect(wrapper.emitted('created')).toHaveLength(1);
    expect(navigate).not.toHaveBeenCalled();
    expect(route()).toBe('/');
    expect(busy()).toBe(false);
  });

  it('clears the Create Link draft and opens its receipt', async () => {
    const { wrapper, post, submit, busy, route } = await mountCanonicalForm();
    const textarea = wrapper.get<HTMLTextAreaElement>('textarea');
    await textarea.setValue('synthetic draft');
    submit.click();
    await flushPromises();

    expect(post).toHaveBeenCalledTimes(1);
    expect(post).toHaveBeenCalledWith(expect.stringMatching(/\/secret\/conceal$/), {
      secret: expect.objectContaining({ kind: 'conceal', secret: 'synthetic draft' }),
    });
    expect(wrapper.emitted('created')).toHaveLength(1);
    expect(textarea.element.value).toBe('');
    expect(route()).toBe(receiptPath);
    expect(busy()).toBe(false);
  });
});
