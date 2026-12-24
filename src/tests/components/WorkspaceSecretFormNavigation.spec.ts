import WorkspaceSecretForm from '@/apps/workspace/components/forms/WorkspaceSecretForm.vue';
import { createError } from '@/schemas/errors';
import { useNotificationsStore } from '@/shared/stores/notificationsStore';
import { createTestingPinia } from '@pinia/testing';
import { createTestI18n } from '@tests/setup';
import { useRealRouter } from '@tests/utils/routerSetup';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ref } from 'vue';
import { createMemoryHistory, createRouter, isNavigationFailure, NavigationFailureType } from 'vue-router';

vi.mock('@/shared/composables/useDomainContext', () => ({
  useDomainContext: () => ({
    currentContext: ref({ domain: '', displayName: '', isCanonical: true }),
    isContextActive: ref(false),
  }),
}));

useRealRouter();
enableAutoUnmount(afterEach);
afterEach(() => {
  localStorage.removeItem('onetimeWorkspaceMode');
});

function holdNavigation() {
  let resolve!: (allow: boolean) => void;
  const pending = new Promise<boolean>((settle) => {
    resolve = settle;
  });
  return { pending, resolve };
}

async function mountWorkspaceForm() {
  const router = createRouter({
    history: createMemoryHistory(),
    routes: ['/dashboard', '/receipt/:receiptIdentifier'].map((path) => ({
      path,
      component: { render: () => null },
    })),
  });
  await router.push('/dashboard');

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
      bootstrap: {
        authenticated: true,
        authStatus: 'authenticated',
        cust: { extid: 'synthetic-customer', email: 'example@fixture.invalid', role: 'customer' },
        secret_options: { default_ttl: 3600, ttl_options: [3600] },
      },
      localReceipt: { workspaceMode: true },
    },
  });
  const wrapper = mount(WorkspaceSecretForm, {
    attachTo: document.body,
    global: {
      provide: { api: { post } },
      plugins: [createTestI18n(), pinia, router],
      stubs: { OIcon: true },
    },
  });
  const form = wrapper.get('form');
  const submitButton = wrapper.get<HTMLButtonElement>('[data-testid="split-button-submit"]').element;
  const busy = () => form.attributes('aria-busy') === 'true';

  async function chooseGenerate() {
    await wrapper.get('[data-testid="split-button-dropdown-toggle"]').trigger('click');
    wrapper.get<HTMLButtonElement>('[data-testid="split-button-option-generate-password"]').element.click();
    await flushPromises();
  }

  return { wrapper, router, post, form, submitButton, busy, chooseGenerate, pinia };
}

describe('WorkspaceSecretForm receipt navigation', () => {
  it.each([true, false])('keeps Generate busy until a held receipt guard resolves to %s', async (allow) => {
    const { wrapper, router, post, form, submitButton, busy, chooseGenerate } = await mountWorkspaceForm();
    const gate = holdNavigation();
    const entered = vi.fn();
    const afterNavigation = vi.fn();
    router.beforeEach((to) => {
      if (!to.path.startsWith('/receipt/')) return;
      entered(to.path);
      return gate.pending;
    });
    router.afterEach(afterNavigation);
    await chooseGenerate();
    submitButton.click();
    await vi.waitFor(() => expect(entered).toHaveBeenCalledWith('/receipt/synthetic-receipt-1'));

    const requestsBeforeRepeat = post.mock.calls.length;
    const createdBeforeRepeat = wrapper.emitted('created')?.length;
    const routeWhilePending = router.currentRoute.value.path;
    const busyDuringNavigation = busy();
    const buttonDisabled = submitButton.disabled;
    await form.trigger('submit');
    await flushPromises();
    const requestsAfterRepeat = post.mock.calls.length;

    gate.resolve(allow);
    await flushPromises();
    expect({
      requestsBeforeRepeat,
      createdBeforeRepeat,
      routeWhilePending,
      busyDuringNavigation,
      buttonDisabled,
      requestsAfterRepeat,
    }).toEqual({
      requestsBeforeRepeat: 1,
      createdBeforeRepeat: 1,
      routeWhilePending: '/dashboard',
      busyDuringNavigation: true,
      buttonDisabled: true,
      requestsAfterRepeat: 1,
    });
    expect(post).toHaveBeenCalledWith(expect.stringMatching(/\/secret\/generate$/), {
      secret: expect.objectContaining({ kind: 'generate' }),
    });
    expect(post.mock.calls[0]).not.toHaveProperty([1, 'secret', 'secret']);
    expect(wrapper.emitted('created')).toHaveLength(1);
    expect(router.currentRoute.value.path).toBe(allow ? '/receipt/synthetic-receipt-1' : '/dashboard');
    expect(isNavigationFailure(afterNavigation.mock.lastCall?.[2], NavigationFailureType.aborted)).toBe(!allow);
    expect(busy()).toBe(false);
    expect(submitButton.disabled).toBe(false);
  });

  it('keeps a successful creation when the receipt guard throws', async () => {
    const { wrapper, router, post, submitButton, busy, chooseGenerate, pinia } = await mountWorkspaceForm();
    const routeError = new Error('Synthetic receipt route failure');
    const navigationError = vi.fn();
    router.onError(navigationError);
    router.beforeEach((to) => {
      if (to.path.startsWith('/receipt/')) throw routeError;
    });
    const notice = vi.spyOn(useNotificationsStore(pinia), 'show');
    await chooseGenerate();
    submitButton.click();
    await vi.waitFor(() => expect(navigationError).toHaveBeenCalledTimes(1));
    await flushPromises();

    expect(navigationError).toHaveBeenCalledWith(routeError, expect.any(Object), expect.any(Object));
    expect(post).toHaveBeenCalledTimes(1);
    expect(wrapper.emitted('created')).toHaveLength(1);
    expect(router.currentRoute.value.path).toBe('/dashboard');
    expect(busy()).toBe(false);
    // Not an error: the secret exists, and no receipt page says so.
    expect(notice).toHaveBeenCalledExactlyOnceWith('web.receipt.created_success', 'success', 'top');
  });

  it('stays in workspace mode after a successful Create Link', async () => {
    const { wrapper, router, post, submitButton, busy } = await mountWorkspaceForm();
    const navigation = vi.spyOn(router, 'push');
    const textarea = wrapper.get<HTMLTextAreaElement>('textarea');
    await textarea.setValue('synthetic draft');
    submitButton.click();
    await flushPromises();

    expect(post).toHaveBeenCalledTimes(1);
    expect(post).toHaveBeenCalledWith(expect.stringMatching(/\/secret\/conceal$/), {
      secret: expect.objectContaining({ kind: 'conceal', secret: 'synthetic draft' }),
    });
    expect(wrapper.emitted('created')).toHaveLength(1);
    expect(textarea.element.value).toBe('');
    expect(navigation).not.toHaveBeenCalled();
    expect(router.currentRoute.value.path).toBe('/dashboard');
    expect(busy()).toBe(false);
  });

  it('allows a deliberate Generate retry after an API failure', async () => {
    const { wrapper, router, post, submitButton, busy, chooseGenerate } = await mountWorkspaceForm();
    post.mockRejectedValueOnce(createError('Synthetic generation failed', 'human'));
    await chooseGenerate();
    submitButton.click();
    await flushPromises();

    expect(post).toHaveBeenCalledTimes(1);
    expect(wrapper.emitted('created')).toBeUndefined();
    expect(router.currentRoute.value.path).toBe('/dashboard');
    expect(busy()).toBe(false);
    expect(submitButton.disabled).toBe(false);

    submitButton.click();
    await flushPromises();
    expect(post).toHaveBeenCalledTimes(2);
    expect(wrapper.emitted('created')).toHaveLength(1);
    expect(router.currentRoute.value.path).toBe('/receipt/synthetic-receipt-1');
    expect(busy()).toBe(false);
  });
});
