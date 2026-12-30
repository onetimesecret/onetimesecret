import SecretForm from '@/apps/secret/components/form/SecretForm.vue';
import WorkspaceSecretForm from '@/apps/workspace/components/forms/WorkspaceSecretForm.vue';
import { createTestingPinia } from '@pinia/testing';
import { createTestI18n } from '@tests/setup';
import { useRealRouter } from '@tests/utils/routerSetup';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { createMemoryHistory, createRouter, RouterView } from 'vue-router';

useRealRouter();
enableAutoUnmount(afterEach);
afterEach(() => {
  vi.restoreAllMocks();
  sessionStorage.removeItem('onetimeReceiptCache');
});

describe.each([
  { path: '/', destination: '/signin', component: SecretForm },
  { path: '/dashboard', destination: '/account', component: WorkspaceSecretForm },
])('secret drafts on $path', ({ path, destination, component }) => {
  async function renderForm() {
    const router = createRouter({
      history: createMemoryHistory(),
      routes: [
        { path, component },
        { path: destination, component: { render: () => null } },
        { path: '/receipt/:receiptIdentifier', component: { render: () => null } },
      ],
    });
    await router.push(path);
    const pinia = createTestingPinia({
      createSpy: vi.fn,
      stubActions: false,
      initialState: {
        bootstrap: {
          authenticated: path === '/dashboard',
          canonical_domain: 'fixture.invalid',
          secret_options: { default_ttl: 300, ttl_options: [300] },
        },
        localReceipt: { workspaceMode: false },
      },
    });
    const post = vi.fn().mockResolvedValue({
      data: {
        record: {
          receipt: { identifier: 'synthetic-receipt', shortid: 'receipt' },
          secret: { identifier: 'synthetic-result', shortid: 'result', secret_ttl: 300 },
          share_domain: 'fixture.invalid',
        },
      },
    });
    const wrapper = mount(RouterView, {
      global: {
        plugins: [router, createTestI18n(), pinia],
        provide: { api: { post } },
        stubs: { OIcon: true },
      },
    });
    const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);
    const editor = () => wrapper.get<HTMLTextAreaElement>('textarea');
    return { router, wrapper, editor, confirm, post };
  }

  it('keeps the draft on Cancel and leaves only after confirmation', async () => {
    const { router, editor, confirm, post } = await renderForm();
    await editor().setValue('synthetic draft');
    await router.push(destination);

    expect(confirm).toHaveBeenCalledOnce();
    expect(router.currentRoute.value.path).toBe(path);
    expect(editor().element.value).toBe('synthetic draft');

    confirm.mockReturnValue(true);
    await router.push(destination);
    expect(confirm).toHaveBeenCalledTimes(2);
    expect(router.currentRoute.value.path).toBe(destination);
    await router.push(path);
    expect(editor().element.value).toBe('');
    expect(post).not.toHaveBeenCalled();
  });

  it('does not prompt after clearing the text or on the way to a new receipt', async () => {
    const { router, wrapper, editor, confirm, post } = await renderForm();
    await editor().setValue('discarded draft');
    await editor().setValue('');
    await router.push(destination);
    expect(router.currentRoute.value.path).toBe(destination);
    await router.push(path);

    await editor().setValue('synthetic draft');
    await wrapper.get('form').trigger('submit');
    await flushPromises();
    expect(post).toHaveBeenCalledOnce();
    expect(router.currentRoute.value.path).toBe('/receipt/synthetic-receipt');
    expect(confirm).not.toHaveBeenCalled();
  });
});
