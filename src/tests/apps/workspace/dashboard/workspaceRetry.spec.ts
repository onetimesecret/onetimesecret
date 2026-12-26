// src/tests/apps/workspace/dashboard/workspaceRetry.spec.ts

import WorkspaceSecretForm from '@/apps/workspace/components/forms/WorkspaceSecretForm.vue';
import {
  PENDING_ORG_SELECTION_KEY,
  useOrganizationStore,
} from '@/shared/stores/organizationStore';
import { createDefaultOrganization } from '@tests/schemas/shapes/fixtures/organization.fixtures';
import { createTestI18n } from '@tests/setup';
import { createTestingPinia } from '@pinia/testing';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { afterEach, describe, expect, it, vi } from 'vitest';

enableAutoUnmount(afterEach);
afterEach(() => {
  sessionStorage.removeItem(PENDING_ORG_SELECTION_KEY);
  localStorage.removeItem('onetimePreferredTtl');
});

async function openDashboard() {
  const north = createDefaultOrganization({ objid: 'org-north', extid: 'on123abc', planid: 'free_v1' });
  const south = createDefaultOrganization({
    objid: 'org-south',
    extid: 'on456abc',
    planid: 'free_v1',
    is_default: false,
    sharing_policy: {
      recipient_email_mode: 'disabled',
      recipient_email_domains: [],
      passphrase_required: false,
      max_ttl: 60,
    },
  });
  const custid = 'customer';
  sessionStorage.setItem(
    PENDING_ORG_SELECTION_KEY,
    JSON.stringify({ objid: south.objid, at: Date.now(), custid })
  );
  const pinia = createTestingPinia({
    createSpy: vi.fn,
    stubActions: false,
    initialState: {
      bootstrap: {
        custid,
        site_host: 'site.invalid',
        authenticated: true,
        authStatus: 'authenticated',
        organization: north,
        secret_options: { default_ttl: 300, ttl_options: [60, 300, 3600] },
      },
    },
  });
  let accept!: () => void;
  const pending = new Promise<void>((resolve) => { accept = resolve; });
  const get = vi.fn().mockResolvedValue({ data: { records: [north, south], count: 2 } });
  const post = vi.fn().mockReturnValue(pending);
  const wrapper = mount(WorkspaceSecretForm, {
    global: {
      plugins: [createTestI18n(), pinia],
      provide: { api: { get, post } },
      stubs: { OIcon: true },
    },
  });
  const store = useOrganizationStore(pinia);
  const load = async () => {
    await store.fetchOrganizations();
    expect(post).toHaveBeenCalledWith('/api/account/update-organization-context', {
      organization_id: south.objid,
      selection_age_ms: expect.any(Number),
    });
  };
  const finish = async () => {
    accept();
    await flushPromises();
    expect(sessionStorage.getItem(PENDING_ORG_SELECTION_KEY)).toBeNull();
    expect(post).toHaveBeenCalledTimes(1);
  };
  return { wrapper, store, load, finish };
}

describe('an interrupted workspace switch retried after reload', () => {
  it('keeps a new draft and its delivery options in the workspace where editing started', async () => {
    const { wrapper, store, load, finish } = await openDashboard();
    await load();
    await wrapper.get('textarea').setValue('draft');
    await wrapper.get('#workspace-recipient').setValue('recipient@example.invalid');
    await finish();

    expect(store.currentOrganization?.objid).toBe('org-north');
    const recipient = wrapper.get<HTMLInputElement>('#workspace-recipient');
    expect(recipient.element.value).toBe('recipient@example.invalid');
    expect(wrapper.vm.currentTtl).toBe(300);
  });

  it('keeps a text-only draft in its workspace', async () => {
    const { wrapper, store, load, finish } = await openDashboard();
    await load();
    await wrapper.get('textarea').setValue('draft');
    await finish();

    expect(store.currentOrganization?.objid).toBe('org-north');
  });

  it('respects an address entered before the workspace list arrives', async () => {
    const { wrapper, store, load, finish } = await openDashboard();
    await wrapper.get('#workspace-recipient').setValue('recipient@example.invalid');
    await load();
    await finish();

    expect(store.currentOrganization?.objid).toBe('org-north');
  });

  it('respects a lifetime chosen before typing', async () => {
    const { wrapper, store, load, finish } = await openDashboard();
    await load();
    wrapper.vm.updateTtl(3600);
    await finish();

    expect(store.currentOrganization?.objid).toBe('org-north');
    expect(wrapper.vm.currentTtl).toBe(3600);
  });

  it('recovers the selection when the form is untouched', async () => {
    localStorage.setItem('onetimePreferredTtl', '3600');
    const { wrapper, store, load, finish } = await openDashboard();
    expect(wrapper.vm.currentTtl).toBe(3600);
    await load();
    await finish();

    expect(store.currentOrganization?.objid).toBe('org-south');
    expect(wrapper.find('#workspace-recipient').exists()).toBe(false);
    expect(wrapper.vm.currentTtl).toBe(60);
  });
});
