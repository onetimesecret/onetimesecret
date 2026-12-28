// src/tests/apps/workspace/billing/BillingOverview.navigation.spec.ts

import BillingOverview from '@/apps/workspace/billing/BillingOverview.vue';
import { BillingService } from '@/services/billing.service';
import { useSecretForm } from '@/shared/composables/useSecretForm';
import { useEntitlementsStore } from '@/shared/stores/entitlementsStore';
import { useOrganizationStore } from '@/shared/stores/organizationStore';
import { createTestingPinia } from '@pinia/testing';
import { createMockOrganization, createMockOverviewResponse } from '@tests/fixtures/billing.fixture';
import { createTestI18n } from '@tests/setup';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { afterEach, expect, it, vi } from 'vitest';

vi.mock('vue-router', () => ({
  onBeforeRouteLeave: vi.fn(),
  onBeforeRouteUpdate: vi.fn(),
  useRouter: () => ({}),
  useRoute: () => ({ params: { extid: 'on1abc123' }, query: {} }),
}));

enableAutoUnmount(afterEach);
afterEach(() => vi.restoreAllMocks());

it.each(['definitions', 'detail'])(
  'keeps the refreshed workspace and draft when Billing closes during the %s read',
  async (step) => {
    const policy = {
      passphrase_required: false, recipient_email_domains: [],
      recipient_email_mode: 'unrestricted' as const, max_ttl: 3600,
    };
    const current = createMockOrganization({
      extid: 'on1abc123', planid: 'free_v1', sharing_policy: policy,
    });
    const old = {
      ...current,
      sharing_policy: { ...policy, recipient_email_mode: 'disabled', max_ttl: 300 },
    };
    let finish!: () => void;
    const pending = new Promise<void>((resolve) => { finish = resolve; });
    const get = async (path: string) => {
      if (path === '/api/organizations') return { data: { records: [current], count: 1 } };
      await pending;
      return { data: { record: old } };
    };
    const overview = vi.spyOn(BillingService, 'getOverview')
      .mockResolvedValue(createMockOverviewResponse());
    const pinia = createTestingPinia({
      createSpy: vi.fn, stubActions: false,
      initialState: { bootstrap: { authenticated: true, organization: old } },
    });
    vi.mocked(useEntitlementsStore(pinia).init).mockReturnValue(
      step === 'definitions' ? pending : Promise.resolve()
    );
    const global = {
      plugins: [pinia, createTestI18n()],
      provide: { api: { get } },
      stubs: { BillingLayout: true, RouterLink: true },
    };
    const billing = mount(BillingOverview, { global });
    await flushPromises();
    const store = useOrganizationStore(pinia);
    expect(store.fetchOrganization).toHaveBeenCalledTimes(step === 'detail' ? 1 : 0);
    billing.unmount();

    await store.fetchOrganizations();
    let draft!: ReturnType<typeof useSecretForm>;
    mount({
      setup() {
        draft = useSecretForm();
        return () => null;
      },
    }, { global });
    const { form, operations } = draft;
    operations.updateField('ttl', 3600);
    operations.updateField('recipient', 'recipient@example.com');
    expect(form).toMatchObject({ recipient: 'recipient@example.com', ttl: 3600 });

    finish();
    await flushPromises();

    expect(form).toMatchObject({ recipient: 'recipient@example.com', ttl: 3600 });
    expect(store.currentOrganization?.sharing_policy).toEqual(policy);
    expect(store.organizations[0].sharing_policy).toEqual(policy);
    expect(store.fetchOrganization).toHaveBeenCalledTimes(step === 'detail' ? 1 : 0);
    expect(overview).not.toHaveBeenCalled();
  }
);
