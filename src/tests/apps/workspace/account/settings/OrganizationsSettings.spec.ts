// src/tests/apps/workspace/account/settings/OrganizationsSettings.spec.ts

/**
 * The /orgs list: the "Default" badge and the "Make default" action.
 *
 * The badge follows `is_current_user_default` (this user's default), not
 * `is_default` (the OWNER's auto-created workspace), which a member of the
 * company's default workspace sees set too. The action runs through the real
 * organization store against the shared axios mock, so the request body, the
 * refetch, and the badge moving are all observed end to end.
 */

import { DOMWrapper, flushPromises, mount, VueWrapper } from '@vue/test-utils';
import axios from 'axios';
import { createPinia, setActivePinia } from 'pinia';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

import { createTestI18n } from '@tests/setup';
import { createSharedApiInstance, getGlobalAxiosMock } from '../../../../setup-stores';

const showMock = vi.fn();
vi.mock('@/shared/stores/notificationsStore', () => ({
  useNotificationsStore: () => ({ show: showMock }),
}));

vi.mock('@/shared/components/icons/OIcon.vue', () => ({
  default: {
    name: 'OIcon',
    template: '<span class="o-icon" />',
    props: ['collection', 'name', 'class'],
  },
}));

import { createMemoryHistory, createRouter } from 'vue-router';
import { watchNavigationAttempts } from '@/router/navigationAttempts';
import { useRealRouter } from '@tests/utils/routerSetup';
import OrganizationsSettings from '@/apps/workspace/account/settings/OrganizationsSettings.vue';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { useOrganizationStore } from '@/shared/stores/organizationStore';

const i18n = createTestI18n();

const LIST_URL = '/api/organizations';
const DEFAULT_URL = '/api/account/update-default-organization';

/** An organizations-list wire record */
const orgRecord = (objid: string, extid: string, over: Record<string, unknown> = {}) => ({
  objid,
  extid,
  display_name: objid,
  description: null,
  owner_id: 'cust-owner',
  contact_email: null,
  planid: 'free_v1',
  is_default: false,
  is_current_user_default: false,
  current_user_role: 'owner',
  created: 1700000000,
  updated: 1700000000,
  ...over,
});

// The reported setup: the user's own free default workspace, and the
// company's paid org they were invited into, which is the COMPANY ADMIN's
// default workspace (is_default true for every member).
const own = orgRecord('org-own', 'on_own', { is_default: true, is_current_user_default: true });
const company = orgRecord('org-company', 'on_company', {
  is_default: true,
  planid: 'identity_plus_v1',
  current_user_role: 'member',
});

let wrapper: VueWrapper;

beforeEach(() => {
  setActivePinia(createPinia());
  getGlobalAxiosMock().reset();
  vi.clearAllMocks();
});

afterEach(() => {
  wrapper?.unmount();
  getGlobalAxiosMock().reset();
});

const mountPage = async () => {
  wrapper = mount(OrganizationsSettings, {
    attachTo: document.body,
    global: {
      plugins: [i18n],
      provide: { api: createSharedApiInstance() },
      stubs: { CreateOrganizationModal: true },
    },
  });
  await flushPromises();
  return wrapper;
};

const badge = (extid: string) => wrapper.find(`[data-testid="org-default-badge-${extid}"]`);
const makeDefault = (extid: string) => wrapper.find(`[data-testid="org-make-default-${extid}"]`);

function delayedReply(status: number, data: unknown) {
  let release!: () => void;
  const pending = new Promise<[number, unknown]>((resolve) => {
    release = () => resolve([status, data]);
  });
  return { reply: () => pending, release };
}

describe('Workspace creation', () => {
  useRealRouter();

  beforeEach(() => {
    vi.stubGlobal('ResizeObserver', class {
      observe() {}
      disconnect() {}
    });
    useBootstrapStore().authStatus = 'authenticated';
    useBootstrapStore().custid = 'cust-owner';
  });

  afterEach(() => {
    vi.unstubAllGlobals();
  });

  const members = '/org/on_own/members';

  async function openCreation() {
    const api = getGlobalAxiosMock();
    const sync = '/api/account/update-organization-context';
    api.onGet(LIST_URL).reply(200, { records: [own], count: 1 });
    api.onPost(sync).reply(200, { success: true });
    const router = createRouter({
      history: createMemoryHistory(),
      routes: [
        { path: '/orgs', component: OrganizationsSettings },
        { path: '/org/:extid/:tab?', component: { template: '<div />' } },
      ],
    });
    watchNavigationAttempts(router);
    await router.push(members);
    await router.push('/orgs');
    wrapper = mount({ template: '<router-view />' }, {
      attachTo: document.body,
      global: {
        plugins: [i18n, router],
        provide: { api: createSharedApiInstance() },
        stubs: { RouterView: false },
      },
    });
    await flushPromises();
    const store = useOrganizationStore();
    store.setCurrentOrganization(store.organizations[0]);

    const trigger = wrapper.findAll('button').find((button) =>
      button.text().includes('web.organizations.create_workspace')
    );
    if (!trigger) throw new Error('Missing Create Workspace button');
    await trigger.trigger('click');
    await flushPromises();
    const dialog = new DOMWrapper(document.body);
    return { dialog, router, api, store, sync };
  }

  it.each([false, true])('retries a lost reply with the same request ID unless edited (%s)', async (edit) => {
    const { dialog, api } = await openCreation();
    const input = dialog.get<HTMLInputElement>('#organization-name');
    input.element.scrollIntoView = vi.fn();
    const name = 'Workspace Alpha';
    api.onPost(LIST_URL).networkErrorOnce();
    api.onPost(LIST_URL).reply(200, { record: orgRecord('org-new', 'on_new') });

    await input.setValue(name);
    await dialog.get('form').trigger('submit');
    await flushPromises();
    expect(input.element.value).toBe(name);
    expect(dialog.get('#organization-create-error').text()).toContain('web.organizations.creation_uncertain');

    if (edit) await input.setValue('Workspace Beta');
    await dialog.get('form').trigger('submit');
    await flushPromises();
    const ids = api.history.post.filter((r) => r.url === LIST_URL)
      .map((r) => JSON.parse(r.data).creation_request_id);
    expect(ids).toHaveLength(2);
    expect(ids[0]).toMatch(/^[\w-]{21}$/);
    expect(ids[1]).toMatch(/^[\w-]{21}$/);
    expect(ids[0] === ids[1]).toBe(!edit);
  });

  it.each(['Back', 'pending Back', 'stay'])('handles a delayed creation reply with %s', async (action) => {
    const left = action !== 'stay';
    const created = orgRecord('org-new', 'on_new');
    const pending = delayedReply(200, { record: created });
    const { dialog, router, api, store, sync } = await openCreation();
    api.onPost(LIST_URL).replyOnce(pending.reply);
    await dialog.get('#organization-name').setValue(created.display_name);
    await dialog.get('form').trigger('submit');
    await flushPromises();
    expect(api.history.post.map((request) => request.url)).toEqual([LIST_URL]);
    expect(JSON.parse(api.history.post[0].data).display_name).toBe(created.display_name);

    // The Members guard may still be checking permissions with the dialog mounted.
    let allowBack!: () => void;
    const guard = new Promise<void>((resolve) => { allowBack = resolve; });
    if (action === 'pending Back') {
      router.beforeEach((to) => to.path === members ? guard : undefined);
    }
    if (left) {
      router.back();
      await flushPromises();
      expect(wrapper.findComponent(OrganizationsSettings).exists()).toBe(action === 'pending Back');
    }
    pending.release();
    await flushPromises();
    allowBack();
    await flushPromises();

    expect(router.currentRoute.value.path).toBe(left ? members : '/org/on_new');
    expect(store.organizations.map((org) => org.objid)).toEqual([own.objid, created.objid]);
    expect(store.currentOrganization?.objid).toBe(left ? own.objid : created.objid);
    const selections = api.history.post.filter((request) => request.url === sync);
    expect(selections.map((request) => JSON.parse(request.data).organization_id)).toEqual(
      left ? [] : [created.objid]
    );
  });
});

describe('OrganizationsSettings list recovery', () => {
  it('hides cached workspaces on refresh failure and reloads the current names once', async () => {
    const api = getGlobalAxiosMock();
    api.onGet(LIST_URL).replyOnce(200, { records: [own, company], count: 2 });
    await mountPage();
    wrapper.unmount();

    api.onGet(LIST_URL).replyOnce(503);
    await mountPage();

    expect(useOrganizationStore().organizations).toHaveLength(2);
    expect(wrapper.find('[data-testid="org-name"]').exists()).toBe(false);
    expect(makeDefault('on_company').exists()).toBe(false);
    expect(wrapper.get('[role="alert"]').text()).toContain(
      'web.organizations.fetch_organizations_error'
    );
    const reload = wrapper.get('button[aria-describedby="organizations-load-error"]');
    (reload.element as HTMLButtonElement).focus();

    api.onGet(LIST_URL).replyOnce(503);
    await reload.trigger('click');
    await flushPromises();
    expect(document.activeElement).toBe(reload.element);
    expect(reload.attributes('aria-disabled')).toBe('false');
    expect(makeDefault('on_company').exists()).toBe(false);

    const retry = delayedReply(200, {
      records: [own, { ...company, display_name: 'Cedar' }],
      count: 2,
    });
    api.onGet(LIST_URL).replyOnce(retry.reply);
    await reload.trigger('click');
    expect(reload.attributes('aria-disabled')).toBe('true');
    await reload.trigger('click');
    retry.release();
    await flushPromises();

    expect(api.history.get).toHaveLength(4);
    expect(api.history.post).toHaveLength(0);
    expect(wrapper.find('[role="alert"]').exists()).toBe(false);
    expect(wrapper.get('#org-link-on_company').text()).toContain('Cedar');
    expect(makeDefault('on_company').exists()).toBe(true);
    expect(document.activeElement).toBe(wrapper.get('h1').element);
  });

  it.each([
    { status: 200, replacementFirst: true },
    { status: 200, replacementFirst: false },
    { status: 503, replacementFirst: true },
    { status: 503, replacementFirst: false },
  ])(
    'follows a default save refresh (status $status, replacement first $replacementFirst)',
    async ({ status, replacementFirst }) => {
      const api = getGlobalAxiosMock();
      const cached = { records: [own, company], count: 2 };
      api.onGet(LIST_URL).replyOnce(200, cached);
      await mountPage();
      const store = useOrganizationStore();
      wrapper.unmount();

      // A save started in Profile completes after the directory has mounted.
      const save = delayedReply(200, { organization_id: company.objid });
      const directory = delayedReply(200, cached);
      const replacement = delayedReply(status, {
        records: [{ ...company, display_name: 'Cedar', is_current_user_default: true }],
        count: 1,
      });
      api.onPost(DEFAULT_URL).replyOnce(save.reply);
      api.onGet(LIST_URL).replyOnce(directory.reply);
      api.onGet(LIST_URL).replyOnce(replacement.reply);
      const saving = store.setDefaultOrganization(store.organizations[1]);
      await mountPage();
      save.release();
      await flushPromises();
      const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
      if (replacementFirst) {
        replacement.release();
        await saving;
        directory.release();
      } else {
        directory.release();
        await flushPromises();
        expect(wrapper.find('[data-testid="org-name"]').exists()).toBe(false);
        expect(wrapper.find('[role="alert"]').exists()).toBe(false);
        replacement.release();
      }
      await saving;
      await flushPromises();
      warn.mockRestore();
      expect(api.history.get).toHaveLength(3);
      expect(wrapper.find('[role="alert"]').exists()).toBe(status !== 200);
      if (status === 200) {
        expect(wrapper.get('#org-link-on_company').text()).toContain('Cedar');
        expect(badge('on_company').exists()).toBe(true);
      } else {
        expect(wrapper.find('[data-testid="org-name"]').exists()).toBe(false);
      }
    }
  );

  it('offers first workspace creation only after a confirmed empty response', async () => {
    const api = getGlobalAxiosMock();
    api.onGet(LIST_URL).replyOnce(503);
    await mountPage();

    expect(wrapper.text()).not.toContain('web.organizations.create_first_organization');
    expect(wrapper.text()).not.toContain('web.organizations.no_organizations');
    api.onGet(LIST_URL).replyOnce(200, { records: [], count: 0 });
    await wrapper.get('button[aria-describedby="organizations-load-error"]').trigger('click');
    await flushPromises();

    expect(wrapper.find('[role="alert"]').exists()).toBe(false);
    expect(wrapper.text()).toContain('web.organizations.create_first_organization');
  });
});

describe('OrganizationsSettings', () => {
  it('distinguishes same-name workspace links without changing other names', async () => {
    const records = [
      orgRecord('a', 'on1234', { display_name: 'Studio' }),
      orgRecord('b', 'on5678', { display_name: 'Studio' }),
      own,
    ];
    getGlobalAxiosMock().onGet(LIST_URL).reply(200, { records, count: records.length });
    await mountPage();

    expect(wrapper.get('[data-testid="org-link-on1234"]').text()).toBe('[1234] Studio');
    expect(wrapper.get('[data-testid="org-link-on5678"]').text()).toBe('[5678] Studio');
    expect(wrapper.get('[data-testid="org-link-on_own"]').text()).toBe(own.display_name);
  });

  it("badges this user's default, and offers Make default on the others", async () => {
    getGlobalAxiosMock()
      .onGet(LIST_URL)
      .reply(200, { records: [own, company], count: 2 });
    await mountPage();

    expect(badge('on_own').exists()).toBe(true);
    expect(makeDefault('on_own').exists()).toBe(false);
    // is_default alone (the company admin's workspace) earns no badge
    expect(badge('on_company').exists()).toBe(false);
    expect(makeDefault('on_company').exists()).toBe(true);
    expect(makeDefault('on_company').attributes('aria-label')).toBe(
      'web.organizations.make_default_label'
    );
  });

  it('makes an org the default: posts its objid, moves the badge, and makes it current', async () => {
    const axiosMock = getGlobalAxiosMock();
    axiosMock.onGet(LIST_URL).replyOnce(200, { records: [own, company], count: 2 });
    axiosMock.onPost(DEFAULT_URL).reply(200, {
      organization_id: 'org-company',
      previous_default_organization_id: 'org-own',
    });
    axiosMock.onGet(LIST_URL).reply(200, {
      records: [
        { ...own, is_current_user_default: false },
        { ...company, is_current_user_default: true },
      ],
      count: 2,
    });
    await mountPage();

    const action = makeDefault('on_company');
    (action.element as HTMLButtonElement).focus();
    await action.trigger('click');
    await flushPromises();

    expect(document.activeElement).toBe(wrapper.get('[data-testid="org-link-on_company"]').element);
    expect(JSON.parse(axiosMock.history.post[0].data)).toEqual({
      organization_id: 'org-company',
    });
    expect(badge('on_company').exists()).toBe(true);
    expect(badge('on_own').exists()).toBe(false);
    expect(makeDefault('on_own').exists()).toBe(true);
    expect(useOrganizationStore().currentOrganization?.objid).toBe('org-company');
    expect(showMock).toHaveBeenCalledWith(
      'web.organizations.make_default_success',
      'success',
      'top'
    );
  });

  it('explains a missing workspace and switches to the remaining default', async () => {
    const axiosMock = getGlobalAxiosMock();
    axiosMock.onGet(LIST_URL).replyOnce(200, { records: [own, company], count: 2 });
    axiosMock.onPost(DEFAULT_URL).reply(200, { organization_id: company.objid });
    axiosMock.onGet(LIST_URL).reply(200, { records: [own], count: 1 });
    await mountPage();

    await makeDefault('on_company').trigger('click');
    await flushPromises();

    expect(badge('on_own').exists()).toBe(true);
    expect(useOrganizationStore().currentOrganization?.objid).toBe(own.objid);
    expect(showMock).toHaveBeenCalledExactlyOnceWith(
      'web.organizations.make_default_unavailable',
      'info',
      'top'
    );
  });

  it('does not announce a superseded default when the list refreshes', async () => {
    const axiosMock = getGlobalAxiosMock();
    // Another session chose the original workspace again before the refetch.
    axiosMock.onGet(LIST_URL).reply(200, { records: [own, company], count: 2 });
    axiosMock.onPost(DEFAULT_URL).reply(200, { organization_id: company.objid });
    await mountPage();

    await makeDefault('on_company').trigger('click');
    await flushPromises();

    expect(axiosMock.history.get).toHaveLength(2);
    expect(badge('on_own').exists()).toBe(true);
    expect(showMock).not.toHaveBeenCalled();
    expect(makeDefault('on_company').exists()).toBe(true);
  });

  it('does not mistake the first workspace for a saved default when the flag is absent', async () => {
    const axiosMock = getGlobalAxiosMock();
    axiosMock.onGet(LIST_URL).replyOnce(200, { records: [company, own], count: 2 });
    axiosMock.onPost(DEFAULT_URL).reply(200, { organization_id: company.objid });
    axiosMock.onGet(LIST_URL).reply(200, {
      records: [company, { ...own, is_current_user_default: false }],
      count: 2,
    });
    await mountPage();

    await makeDefault('on_company').trigger('click');
    await flushPromises();

    expect(badge('on_company').exists()).toBe(false);
    expect(showMock).not.toHaveBeenCalled();
  });

  it('still confirms an accepted default when only the list refresh fails', async () => {
    const axiosMock = getGlobalAxiosMock();
    axiosMock.onGet(LIST_URL).replyOnce(200, { records: [own, company], count: 2 });
    axiosMock.onPost(DEFAULT_URL).reply(200, { organization_id: company.objid });
    axiosMock.onGet(LIST_URL).reply(500);
    const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
    await mountPage();

    await makeDefault('on_company').trigger('click');
    await flushPromises();
    warn.mockRestore();

    expect(badge('on_company').exists()).toBe(true);
    expect(showMock).toHaveBeenCalledWith(
      'web.organizations.make_default_success',
      'success',
      'top'
    );
  });

  it('offers the previous default again if neither the save nor its check returns', async () => {
    const axiosMock = getGlobalAxiosMock();
    const list = { records: [own, company], count: 2 };
    axiosMock.onGet(LIST_URL).replyOnce(200, list);
    axiosMock.onGet(LIST_URL).replyOnce(503);
    axiosMock.onGet(LIST_URL).reply(200, list);
    axiosMock.onPost(DEFAULT_URL).replyOnce(503);
    axiosMock.onPost(DEFAULT_URL).reply(200, { organization_id: own.objid });
    const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
    const error = vi.spyOn(console, 'error').mockImplementation(() => {});
    await mountPage();

    await makeDefault('on_company').trigger('click');
    await flushPromises();
    warn.mockRestore();
    error.mockRestore();
    expect(showMock).toHaveBeenCalledExactlyOnceWith(
      'web.organizations.make_default_unconfirmed',
      'error',
      'top'
    );
    expect(badge('on_own').exists()).toBe(false);
    await makeDefault('on_own').trigger('click');
    await flushPromises();
    expect(axiosMock.history.post.map((r) => JSON.parse(r.data).organization_id)).toEqual([
      company.objid,
      own.objid,
    ]);
    expect(badge('on_own').exists()).toBe(true);
  });

  it('reports a refusal and leaves the badge where it was', async () => {
    const axiosMock = getGlobalAxiosMock();
    axiosMock.onGet(LIST_URL).reply(200, { records: [own, company], count: 2 });
    axiosMock.onPost(DEFAULT_URL).reply(422, { message: 'Invalid organization' });
    const errorSpy = vi.spyOn(console, 'error').mockImplementation(() => {});
    await mountPage();

    await makeDefault('on_company').trigger('click');
    await flushPromises();

    expect(showMock).toHaveBeenCalledWith('web.organizations.make_default_error', 'error', 'top');
    expect(badge('on_own').exists()).toBe(true);
    expect(makeDefault('on_company').exists()).toBe(true);
    expect(makeDefault('on_company').attributes('aria-disabled')).toBe('false');
    errorSpy.mockRestore();
  });

  it('explains when a queued change would replace a newer default', async () => {
    getGlobalAxiosMock().onGet(LIST_URL).reply(200, { records: [own, company], count: 2 });
    await mountPage();
    vi.spyOn(useOrganizationStore(), 'setDefaultOrganization').mockResolvedValueOnce({
      organization_id: company.objid, changedElsewhere: true,
    });

    await makeDefault('on_company').trigger('click');
    await flushPromises();

    expect(showMock).toHaveBeenCalledWith('web.organizations.make_default_changed', 'info', 'top');
    expect(makeDefault('on_company').attributes('aria-disabled')).toBe('false');
  });

  it('moves focus to the name if another tab made the same workspace default', async () => {
    getGlobalAxiosMock().onGet(LIST_URL).reply(200, { records: [own, company], count: 2 });
    await mountPage();
    const store = useOrganizationStore();
    vi.spyOn(store, 'setDefaultOrganization').mockImplementationOnce(async () => {
      for (const org of store.organizations) {
        org.is_current_user_default = org.objid === company.objid;
      }
      return { organization_id: company.objid, changedElsewhere: true };
    });

    const action = makeDefault('on_company');
    (action.element as HTMLButtonElement).focus();
    await action.trigger('click');
    await flushPromises();

    expect(badge('on_company').exists()).toBe(true);
    expect(document.activeElement).toBe(wrapper.get('[data-testid="org-link-on_company"]').element);
    expect(showMock).toHaveBeenCalledExactlyOnceWith(
      'web.organizations.make_default_changed', 'info', 'top'
    );
  });

  it('stays quiet when a sign-out cancels the change', async () => {
    const axiosMock = getGlobalAxiosMock();
    axiosMock.onGet(LIST_URL).reply(200, { records: [own, company], count: 2 });
    const errorSpy = vi.spyOn(console, 'error').mockImplementation(() => {});
    await mountPage();
    // $reset while the change waits its turn rejects it as cancelled
    vi.spyOn(useOrganizationStore(), 'setDefaultOrganization').mockRejectedValue(
      new axios.CanceledError()
    );

    await makeDefault('on_company').trigger('click');
    await flushPromises();

    expect(showMock).not.toHaveBeenCalled();
    expect(errorSpy).not.toHaveBeenCalled();
    errorSpy.mockRestore();
  });
});
