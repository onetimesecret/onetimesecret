// src/tests/apps/workspace/dashboard/createdReceipt.spec.ts
import DashboardIndex from '@/apps/workspace/dashboard/DashboardIndex.vue';
import { useReceiptListStore } from '@/shared/stores/receiptListStore';
import { mockReceiptRecent } from '@/tests/fixtures/receipt.fixture';
import { createTestingPinia } from '@pinia/testing';
import { createTestI18n } from '@tests/setup';
import { captureAppLogs, captureConsole } from '@tests/utils/appLogs';
import { useRealRouter } from '@tests/utils/routerSetup';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { createMemoryHistory, createRouter, RouterView } from 'vue-router';

useRealRouter();
enableAutoUnmount(afterEach);
afterEach(() => {
  vi.unstubAllGlobals();
  localStorage.removeItem('onetimeWorkspaceMode');
});

function receipt(id: string, created: number) {
  return {
    ...mockReceiptRecent.records[0],
    identifier: `receipt-${id}`,
    secret_identifier: `secret-${id}`,
    share_domain: `${id}.invalid`,
    created,
  };
}

async function dashboard(records: ReturnType<typeof receipt>[] = [], receiptPage = true) {
  const router = createRouter({
    history: createMemoryHistory(),
    routes: [
      { path: '/dashboard', component: DashboardIndex },
      { path: '/receipt/:id', component: { render: () => null } },
      { path: '/account', component: { render: () => null } },
    ],
  });
  await router.push('/dashboard');
  vi.stubGlobal('IntersectionObserver', class {
    observe() {}
    disconnect() {}
  });
  const writeText = vi.fn().mockResolvedValue(undefined);
  vi.stubGlobal('navigator', { clipboard: { writeText } });
  const list = () => ({
    data: {
      records: [...records],
      count: records.length,
      details: { ...mockReceiptRecent.details, pending_receipts: records, revealed_receipts: [] },
    },
  });
  const get = vi.fn<() => Promise<{ data: unknown }>>(async () => list());
  const post = vi.fn();
  const pinia = createTestingPinia({
    createSpy: vi.fn,
    stubActions: false,
    initialState: {
      bootstrap: {
        authenticated: true,
        authStatus: 'authenticated',
        ui: { capabilities: { receipt: receiptPage } },
        domains_enabled: true,
        site_host: 'site.invalid',
        secret_options: { default_ttl: 300, ttl_options: [300] },
      },
      localReceipt: { workspaceMode: true },
    },
  });
  const wrapper = mount(RouterView, {
    attachTo: document.body,
    global: {
      plugins: [createTestI18n(), pinia, router],
      provide: { api: { get, post } },
      stubs: {
        OIcon: true,
        UpgradeBanner: true,
        RouterLink: { template: '<a><slot /></a>' },
      },
    },
  });
  await flushPromises();

  async function create(row: ReturnType<typeof receipt>, beforeReply?: () => Promise<void>) {
    const response = {
      data: {
        record: {
          receipt: { identifier: row.identifier, shortid: row.shortid },
          secret: { identifier: row.secret_identifier, shortid: row.secret_shortid, secret_ttl: 300 },
          share_domain: row.share_domain,
        },
      },
    };
    let release!: () => void;
    post.mockReturnValueOnce(new Promise((resolve) => {
      release = () => resolve(response);
    }));
    await wrapper.get('textarea').setValue('synthetic draft');
    await wrapper.get('form').trigger('submit');
    await flushPromises();
    await beforeReply?.();
    const reads = get.mock.calls.length;
    release();
    await flushPromises();
    expect(get).toHaveBeenCalledTimes(reads + 1);
  }

  async function leaveAndReturn(path: string) {
    const confirm = vi.spyOn(window, 'confirm').mockReturnValue(true);
    try {
      await router.push(path);
      expect(wrapper.find('textarea').exists()).toBe(false);
      await router.push('/dashboard');
      await flushPromises();
    } finally {
      confirm.mockRestore();
    }
  }

  return { wrapper, pinia, leaveAndReturn, records, create, writeText, post, get, list };
}

describe('Stay on page confirmation', () => {
  const copy = 'button[title="web.LABELS.copy_to_clipboard"]';
  const retry = '[data-testid="receipt-list-retry"]';
  const confirmation = '[data-testid="unlisted-receipt"]';

  it.each([true, false])('refreshes the returned dashboard after a late creation (prior row: %s)', async (withPrior) => {
    const now = Math.floor(Date.now() / 1000);
    const { wrapper, leaveAndReturn, records, create, post } = await dashboard(
      withPrior ? [receipt('prior', now - 10)] : []
    );
    const own = receipt('own', now);
    await create(own, async () => {
      await leaveAndReturn(withPrior ? '/receipt/receipt-prior' : '/account');
      await wrapper.get('textarea').setValue('next synthetic draft');
      records.unshift(own);
    });
    expect(post).toHaveBeenCalledOnce();
    expect((wrapper.get('textarea').element as HTMLTextAreaElement).value).toBe('next synthetic draft');
    await vi.waitFor(() => expect(wrapper.findAll('section li')).toHaveLength(records.length));
    const cue = wrapper.get('[data-testid="created-receipt"]');
    const first = wrapper.get('section li');
    expect(first.get('a').attributes('to')).toBe('/receipt/receipt-own');
    expect(first.get(copy).attributes('aria-describedby')).toBe(cue.attributes('id'));
  });

  it('refreshes without replacing a newer confirmation on the returned dashboard', async () => {
    const { wrapper, leaveAndReturn, records, create } = await dashboard();
    const now = Math.floor(Date.now() / 1000);
    const earlier = receipt('earlier', now + 1);
    const newer = receipt('newer', now);
    await create(earlier, async () => {
      await leaveAndReturn('/account');
      records.push(newer);
      await create(newer);
      records.unshift(earlier);
    });
    await vi.waitFor(() => expect(wrapper.findAll('section li')).toHaveLength(2));
    expect(wrapper.get('section li a').attributes('to')).toBe('/receipt/receipt-newer');
  });

  it('drops a late creation after account state is reset', async () => {
    const { pinia, get } = await dashboard();
    const store = useReceiptListStore(pinia);
    const report = store.trackLateCreation();
    store.$reset();
    const reads = get.mock.calls.length;
    report('previous-receipt');
    await flushPromises();
    expect(get).toHaveBeenCalledTimes(reads);
  });

  it.each(['503', 'html', 'empty'])('keeps the new receipt reachable after %s', async (failure) => {
    const now = Math.floor(Date.now() / 1000);
    const prior = failure === 'empty' ? [] : [receipt('prior', now - 10)];
    const { wrapper, create, records, get, post, writeText } = await dashboard(prior);
    await vi.waitFor(() => expect(wrapper.findAll(copy)).toHaveLength(prior.length));
    if (failure === 'html') {
      captureConsole('error');
      get.mockResolvedValueOnce({ data: '<html>Maintenance</html>' });
    } else {
      captureAppLogs();
      get.mockRejectedValueOnce({ response: { status: 503 } });
    }
    const own = receipt('own', now);
    records.unshift(own);
    await create(own);

    expect(wrapper.get<HTMLTextAreaElement>('textarea').element.value).toBe('');
    expect(wrapper.get(confirmation).text()).toContain('web.receipt.created_success');
    expect(wrapper.get(confirmation).get('a').attributes('to')).toBe('/receipt/receipt-own');
    expect(wrapper.findAll(copy).some((button) => button.isVisible())).toBe(false);
    expect(wrapper.get(retry).text()).toBe('web.secrets.guest_read_retry');
    await wrapper.get(retry).trigger('click');
    await flushPromises();
    expect(get).toHaveBeenCalledTimes(3);
    expect(post).toHaveBeenCalledOnce();
    expect(wrapper.find(retry).exists()).toBe(false);
    expect(wrapper.find(confirmation).exists()).toBe(false);
    await vi.waitFor(() => expect(wrapper.get(copy).isVisible()).toBe(true));
    await wrapper.get(copy).trigger('click');
    await flushPromises();
    expect(writeText.mock.calls[0][0] === 'https://own.invalid/secret/secret-own').toBe(true);
  });

  it('hides previous link actions without interrupting an unfinished memo', async () => {
    const now = Math.floor(Date.now() / 1000);
    const { wrapper, create, records, get, list } = await dashboard([receipt('prior', now - 1)]);
    let finish!: () => void;
    get.mockImplementationOnce(() => new Promise((resolve) => {
      finish = () => resolve(list());
    }));
    const own = receipt('own', now);
    records.unshift(own);
    await vi.waitFor(() => expect(wrapper.find(copy).exists()).toBe(true));
    const editor = () => wrapper.get<HTMLInputElement>('li input[type="text"]');
    await create(own, async () => {
      await wrapper.get('button[title="web.LABELS.edit_memo"]').trigger('click');
      await editor().setValue('In progress');
    });
    expect(wrapper.get(confirmation).get('a').attributes('to')).toBe('/receipt/receipt-own');
    expect(editor().isVisible()).toBe(true);
    expect(document.activeElement).toBe(editor().element);
    expect(wrapper.find(copy).exists()).toBe(false);
    expect(wrapper.find('li a[target="_blank"]').exists()).toBe(false);
    expect(wrapper.find(retry).exists()).toBe(false);
    finish();
    await flushPromises();
    expect(wrapper.find(confirmation).exists()).toBe(false);
    expect(wrapper.get('[data-testid="created-receipt"]').isVisible()).toBe(true);
    expect(document.activeElement).toBe(editor().element);
    expect(editor().element.value).toBe('In progress');
  });

  it('offers retry without a disabled receipt route', async () => {
    captureAppLogs();
    const { wrapper, create, get } = await dashboard([], false);
    get.mockRejectedValueOnce({ response: { status: 503 } });
    await create(receipt('own', Math.floor(Date.now() / 1000)));
    expect(wrapper.get(confirmation).find('a').exists()).toBe(false);
    expect(wrapper.get(retry).isVisible()).toBe(true);
  });

  it.each([0, 1])('offers this tab’s link first when another is %i second(s) newer', async (gap) => {
    const { wrapper, records, create, writeText } = await dashboard();
    const now = Math.floor(Date.now() / 1000);
    const own = receipt('own', now);
    // Both records have the same short IDs. The list returns the other tab first.
    records.push(receipt('other', now + gap), own);
    await create(own);
    await vi.waitFor(() => expect(wrapper.findAll('section li')).toHaveLength(2));
    const rows = wrapper.findAll('section li');
    const copy = rows[0].get('button[title="web.LABELS.copy_to_clipboard"]');
    await copy.trigger('click');
    await flushPromises();
    expect(writeText).toHaveBeenCalledOnce();
    const copiedOwnLink = writeText.mock.calls[0][0] === 'https://own.invalid/secret/secret-own';
    expect(copiedOwnLink).toBe(true);
    const confirmation = wrapper.get('[data-testid="created-receipt"]');
    expect(confirmation.text()).toContain('web.receipt.created_success_key');
    expect(copy.attributes('aria-describedby')).toBe(confirmation.attributes('id'));
    expect(rows[0].get('a').text()).toBe('#short123-2');
    expect(rows[1].get('a').text()).toBe('#short123-1');
    const otherCopy = rows[1].get('button[title="web.LABELS.copy_to_clipboard"]');
    expect(otherCopy.attributes('aria-describedby')).toBeUndefined();
  });

  it('clears the old cue while the next submission is pending', async () => {
    const { wrapper, records, create, post } = await dashboard();
    const first = receipt('first', Math.floor(Date.now() / 1000));
    records.push(first);
    await create(first);
    expect(wrapper.find('[data-testid="created-receipt"]').exists()).toBe(true);
    post.mockReturnValueOnce(new Promise(() => {}));
    await wrapper.get('textarea').setValue('next synthetic draft');
    await wrapper.get('form').trigger('submit');
    await flushPromises();
    expect(post).toHaveBeenCalledTimes(2);
    expect(wrapper.find('[data-testid="created-receipt"]').exists()).toBe(false);
  });

  it('removes the previous confirmation if a later receipt is absent from the list', async () => {
    const { wrapper, records, create } = await dashboard();
    const now = Math.floor(Date.now() / 1000);
    const first = receipt('first', now);
    records.push(first);
    await create(first);
    expect(wrapper.text()).toContain('web.receipt.created_success_key');
    await create(receipt('missing', now + 1));
    expect(wrapper.text()).not.toContain('web.receipt.created_success_key');
  });
});
