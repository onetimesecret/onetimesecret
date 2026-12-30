// src/tests/apps/workspace/billing/BillingOverview.checkout.spec.ts

import billingRoutes from '@/apps/workspace/routes/billing';
import { organizationSchema } from '@/schemas/shapes/organizations/organization';
import { BillingService, type BillingOverviewResponse } from '@/services/billing.service';
import { useOrganizationStore } from '@/shared/stores/organizationStore';
import { createTestingPinia } from '@pinia/testing';
import { mockOverviewResponses } from '@tests/fixtures/billing.fixture';
import { createDefaultOrganization } from '@tests/schemas/shapes/fixtures/organization.fixtures';
import { createTestI18n } from '@tests/setup';
import { useRealRouter } from '@tests/utils/routerSetup';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { afterEach, expect, it, vi } from 'vitest';
import { createMemoryHistory, createRouter, RouterView } from 'vue-router';

useRealRouter();
enableAutoUnmount(afterEach);
afterEach(() => vi.restoreAllMocks());

const path = '/billing/on1abc123/overview';
const confirmation = 'web.billing.overview.upgrade_success';

async function checkout(overview: BillingOverviewResponse | Promise<BillingOverviewResponse>) {
  const org = organizationSchema.parse(
    createDefaultOrganization({ extid: 'on1abc123', planid: 'identity_plus_v1' })
  );
  const pinia = createTestingPinia({
    createSpy: vi.fn,
    initialState: { bootstrap: { billing_enabled: true }, organization: { organizations: [org] } },
  });
  const store = useOrganizationStore(pinia);
  vi.mocked(store.fetchOrganization).mockResolvedValue(org);
  const read = vi.spyOn(BillingService, 'getOverview').mockImplementation(async () => overview);
  const router = createRouter({
    history: createMemoryHistory(),
    routes: [
      ...billingRoutes,
      { path: '/dashboard', name: 'Dashboard', component: { template: '<div />' } },
    ],
  });
  await router.push(path + '?upgraded=true&keep=value#details');
  const page = mount(RouterView, {
    global: {
      plugins: [pinia, router, createTestI18n()],
      stubs: { BillingLayout: { template: '<slot />' } },
    },
  });
  await flushPromises();
  expect(read).toHaveBeenCalledWith(org.extid);
  return { page, router, read, store, org };
}

it('waits for the overview before announcing an active upgrade', async () => {
  let finish!: (data: BillingOverviewResponse) => void;
  const { page } = await checkout(new Promise(resolve => { finish = resolve; }));
  expect(page.text()).not.toContain(confirmation);
  finish(mockOverviewResponses.active);
  await flushPromises();
  expect(page.text()).toContain(confirmation);
});

it.each(['free_v1', 'identity_plus_v1'])(
  'does not repeat the checkout confirmation on Back with %s',
  async (planid) => {
    const { page, router, read, store, org } = await checkout(mockOverviewResponses.active);
    expect(page.text()).toContain(confirmation);
    expect(read).toHaveBeenCalledTimes(1);

    await router.push('/dashboard');
    vi.mocked(store.fetchOrganization).mockResolvedValue({ ...org, planid });
    if (planid === 'free_v1') read.mockResolvedValue(mockOverviewResponses.free);
    router.back();
    await flushPromises();

    expect(read).toHaveBeenCalledTimes(2);
    expect(page.text()).toContain(planid === 'free_v1' ? 'Free' : 'Identity Plus');
    expect(page.text()).not.toContain(confirmation);
    expect(router.currentRoute.value.fullPath).toBe(path + '?keep=value#details');
  }
);

it.each([
  ['no subscription', mockOverviewResponses.free],
  ['past due', mockOverviewResponses.pastDue],
  ['a different plan', mockOverviewResponses.legacyIdentity],
] as const)('does not confirm an upgrade with %s', async (_, response) => {
  const { page } = await checkout(response);
  expect(page.text()).toContain('web.billing.overview.current_plan');
  expect(page.text()).not.toContain(confirmation);
});

it('retires the confirmation when Back restores the page from the browser cache', async () => {
  const { page } = await checkout(mockOverviewResponses.active);
  window.dispatchEvent(new PageTransitionEvent('pageshow', { persisted: false }));
  await flushPromises();
  expect(page.text()).toContain(confirmation);

  window.dispatchEvent(new PageTransitionEvent('pageshow', { persisted: true }));
  await flushPromises();
  expect(page.text()).not.toContain(confirmation);
  expect(page.text()).toContain('Identity Plus');
});
