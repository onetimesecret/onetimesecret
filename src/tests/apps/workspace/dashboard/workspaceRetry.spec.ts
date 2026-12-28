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

function mountDashboard() {
  const north = {
    ...createDefaultOrganization({ objid: 'org-north', extid: 'on123abc', planid: 'free_v1' }),
    is_current_user_default: true,
  };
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
  const get = vi.fn().mockResolvedValue({ data: { records: [north, south], count: 2 } });
  const post = vi.fn();
  const put = vi.fn();
  const wrapper = mount(WorkspaceSecretForm, {
    global: {
      plugins: [createTestI18n(), pinia],
      provide: { api: { get, post, put } },
      stubs: { OIcon: true },
    },
  });
  const store = useOrganizationStore(pinia);
  return { wrapper, store, north, south, custid, get, post, put };
}

async function openDashboard() {
  const { wrapper, store, south, custid, post } = mountDashboard();
  sessionStorage.setItem(
    PENDING_ORG_SELECTION_KEY,
    JSON.stringify({ objid: south.objid, at: Date.now(), custid })
  );
  let accept!: () => void;
  const pending = new Promise<void>((resolve) => { accept = resolve; });
  post.mockReturnValue(pending);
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

it('keeps delivery choices made after a refresh when a rename finishes late', async () => {
  const { wrapper, store, north, south, get, put } = mountDashboard();
  const renamed = { ...north, display_name: 'Renamed' };
  const policy = {
    recipient_email_mode: 'unrestricted',
    recipient_email_domains: [],
    passphrase_required: false,
    max_ttl: 3600,
  };
  let release!: () => void;
  const pending = new Promise<void>((resolve) => { release = resolve; });
  put.mockImplementationOnce(async () => {
    await pending;
    return { data: { record: { ...renamed, sharing_policy: south.sharing_policy } } };
  });
  get.mockResolvedValueOnce({
    data: { records: [{ ...north, sharing_policy: south.sharing_policy }], count: 1 },
  });
  await store.fetchOrganizations();
  expect(wrapper.find('#workspace-recipient').exists()).toBe(false);

  const save = store.updateOrganization(north.extid, { display_name: renamed.display_name });
  get.mockResolvedValueOnce({ data: { records: [{ ...renamed, sharing_policy: policy }], count: 1 } });
  await store.refreshDirectory();
  await wrapper.get('textarea').setValue('draft');
  await wrapper.get('#workspace-recipient').setValue('reader@example.test');
  wrapper.vm.updateTtl(3600);

  release();
  await save;
  await flushPromises();

  expect(wrapper.find('#workspace-recipient').exists()).toBe(true);
  expect(wrapper.get<HTMLInputElement>('#workspace-recipient').element.value).toBe('reader@example.test');
  expect(wrapper.vm.currentTtl).toBe(3600);
  expect(store.currentOrganization?.display_name).toBe('Renamed');
});

it('restores the dashboard draft after a round trip through a stricter workspace', async () => {
  const { wrapper, store, post } = mountDashboard();
  post.mockResolvedValue({ data: {} });
  await store.fetchOrganizations();
  const [north, south] = store.organizations;
  await wrapper.get('textarea').setValue('draft');
  await wrapper.get('#workspace-recipient').setValue('reader@example.com');
  wrapper.vm.updateTtl(3600);

  await store.selectOrganization(south);
  expect(wrapper.find('#workspace-recipient').exists()).toBe(false);
  expect(wrapper.vm.currentTtl).toBe(60);

  await store.selectOrganization(north);
  expect(wrapper.get<HTMLInputElement>('#workspace-recipient').element.value).toBe('reader@example.com');
  expect(wrapper.vm.currentTtl).toBe(3600);
});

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

describe('a pending default workspace save', () => {
  async function startSave(reply: 'accepted' | 'uncertain', keepNorth = true) {
    const { wrapper, store, north, south, get, post } = mountDashboard();
    await store.fetchOrganizations();
    const records = [
      ...(keepNorth ? [{ ...north, is_current_user_default: false }] : []),
      { ...south, is_current_user_default: true },
    ];
    let release!: () => void;
    const pending = new Promise<void>((resolve) => { release = resolve; });
    get.mockImplementationOnce(async () => {
      await pending;
      return { data: { records, count: records.length } };
    });
    if (reply === 'accepted') {
      post.mockResolvedValueOnce({ data: { organization_id: south.objid } });
    } else {
      post.mockRejectedValueOnce({ response: { status: 503 } });
    }

    expect(store.currentOrganization?.is_current_user_default).toBe(true);
    const save = store.setDefaultOrganization(store.organizations[1]);
    await flushPromises();
    expect(get).toHaveBeenCalledTimes(2);
    const finish = async () => {
      release();
      await save;
      await flushPromises();
      expect(post).toHaveBeenCalledTimes(1);
      expect(store.defaultOrganization?.objid).toBe(south.objid);
    };
    return { wrapper, store, finish };
  }

  it.each(['accepted', 'uncertain'] as const)('keeps a new draft after an %s reply', async (reply) => {
    const { wrapper, store, finish } = await startSave(reply);
    await wrapper.get('textarea').setValue('draft');
    await wrapper.get('#workspace-recipient').setValue('recipient@example.invalid');
    await finish();

    expect(store.currentOrganization?.objid).toBe('org-north');
    expect(store.currentOrganization?.is_current_user_default).toBe(false);
    const recipient = wrapper.get<HTMLInputElement>('#workspace-recipient');
    expect(recipient.element.value).toBe('recipient@example.invalid');
    expect(wrapper.vm.currentTtl).toBe(300);
  });

  it('still follows the saved default when the draft workspace left the list', async () => {
    const { wrapper, store, finish } = await startSave('accepted', false);
    await wrapper.get('textarea').setValue('draft');
    await finish();

    expect(store.currentOrganization?.objid).toBe('org-south');
  });
});
