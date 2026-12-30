// src/tests/apps/workspace/account/organizationSettingsRetry.spec.ts

import OrganizationSettings from '@/apps/workspace/account/settings/OrganizationSettings.vue';
import {
  PENDING_ORG_SELECTION_KEY,
  useOrganizationStore,
} from '@/shared/stores/organizationStore';
import { createTestingPinia } from '@pinia/testing';
import { createDefaultOrganization } from '@tests/schemas/shapes/fixtures/organization.fixtures';
import { createTestI18n } from '@tests/setup';
import { useRealRouter } from '@tests/utils/routerSetup';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { afterEach, expect, it, vi } from 'vitest';
import { createMemoryHistory, createRouter, RouterView } from 'vue-router';

useRealRouter();
enableAutoUnmount(afterEach);
afterEach(() => sessionStorage.removeItem(PENDING_ORG_SELECTION_KEY));

it.each([
  { when: 'before', page: 'settings', target: 'north' },
  { when: 'after', page: 'settings', target: 'north' },
  { when: 'before', page: 'members', target: 'south' },
])(
  'matches the $target $page route opened $when the retry starts',
  async ({ when, page, target }) => {
    const north = createDefaultOrganization({
      planid: 'free_v1', objid: 'org-north', extid: 'on123abc',
    });
    const south = createDefaultOrganization({
      planid: 'free_v1', objid: 'org-south', extid: 'on456abc', is_default: false,
    });
    const custid = 'customer';
    const pinia = createTestingPinia({
      createSpy: vi.fn,
      stubActions: false,
      initialState: {
        bootstrap: { custid, authenticated: true, authStatus: 'authenticated', organization: north },
      },
    });
    const router = createRouter({
      history: createMemoryHistory(),
      routes: [
        { path: '/', component: { template: '<div />' } },
        { path: '/org/:extid/:tab', name: 'Organization Settings', component: OrganizationSettings },
      ],
    });
    await router.push('/');
    let accept!: () => void;
    const post = vi.fn(() => new Promise<void>((resolve) => { accept = resolve; }));
    // Isolate route entry from detail reads. Delegated Members can skip the detail entirely.
    const get = (path: string) =>
      path === '/api/organizations'
        ? Promise.resolve({ data: { records: [north, south], count: 2 } })
        : new Promise(() => {});
    const view = mount(RouterView, {
      global: { plugins: [pinia, router, createTestI18n()], provide: { api: { get, post } } },
    });
    const store = useOrganizationStore(pinia);
    sessionStorage.setItem(
      PENDING_ORG_SELECTION_KEY,
      JSON.stringify({ objid: south.objid, at: Date.now(), custid })
    );
    const workspace = target === 'north' ? north : south;
    const path = `/org/${workspace.extid}/${page}`;
    if (when === 'before') await router.push(path);
    await store.fetchOrganizations();
    expect(post).toHaveBeenCalledWith('/api/account/update-organization-context', {
      organization_id: south.objid,
      selection_age_ms: expect.any(Number),
    });
    if (when === 'after') await router.push(path);
    await flushPromises();
    expect(view.findComponent(OrganizationSettings).exists()).toBe(true);
    expect(store.currentOrganization?.objid).toBe(north.objid);

    accept();
    await flushPromises();

    expect(sessionStorage.getItem(PENDING_ORG_SELECTION_KEY)).toBeNull();
    expect(post).toHaveBeenCalledTimes(1);
    expect(store.currentOrganization?.extid).toBe(router.currentRoute.value.params.extid);
  }
);
