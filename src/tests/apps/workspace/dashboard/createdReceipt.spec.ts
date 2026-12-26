// src/tests/apps/workspace/dashboard/createdReceipt.spec.ts
import DashboardIndex from '@/apps/workspace/dashboard/DashboardIndex.vue';
import { mockReceiptRecent } from '@/tests/fixtures/receipt.fixture';
import { createTestingPinia } from '@pinia/testing';
import { createTestI18n } from '@tests/setup';
import { useRealRouter } from '@tests/utils/routerSetup';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { createMemoryHistory, createRouter } from 'vue-router';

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

async function dashboard() {
  const router = createRouter({
    history: createMemoryHistory(),
    routes: [{ path: '/dashboard', component: { render: () => null } }],
  });
  await router.push('/dashboard');
  vi.stubGlobal('IntersectionObserver', class {
    observe() {}
    disconnect() {}
  });
  const writeText = vi.fn().mockResolvedValue(undefined);
  vi.stubGlobal('navigator', { clipboard: { writeText } });
  const records: ReturnType<typeof receipt>[] = [];
  const get = vi.fn(async () => ({
    data: {
      records: [...records],
      count: records.length,
      details: { ...mockReceiptRecent.details, pending_receipts: records, revealed_receipts: [] },
    },
  }));
  const post = vi.fn();
  const pinia = createTestingPinia({
    createSpy: vi.fn,
    stubActions: false,
    initialState: {
      bootstrap: {
        authenticated: true,
        authStatus: 'authenticated',
        domains_enabled: true,
        site_host: 'site.invalid',
        secret_options: { default_ttl: 300, ttl_options: [300] },
      },
      localReceipt: { workspaceMode: true },
    },
  });
  const wrapper = mount(DashboardIndex, {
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

  async function create(row: ReturnType<typeof receipt>) {
    const reads = get.mock.calls.length;
    post.mockResolvedValueOnce({
      data: {
        record: {
          receipt: { identifier: row.identifier, shortid: row.shortid },
          secret: { identifier: row.secret_identifier, shortid: row.secret_shortid, secret_ttl: 300 },
          share_domain: row.share_domain,
        },
      },
    });
    await wrapper.get('textarea').setValue('synthetic draft');
    await wrapper.get('form').trigger('submit');
    await flushPromises();
    expect(get).toHaveBeenCalledTimes(reads + 1);
  }

  return { wrapper, records, create, writeText, post };
}

describe('Stay on page confirmation', () => {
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
