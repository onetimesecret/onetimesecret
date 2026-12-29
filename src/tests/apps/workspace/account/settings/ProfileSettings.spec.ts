// src/tests/apps/workspace/account/settings/ProfileSettings.spec.ts
//
// Tests for ProfileSettings mount-time behavior and the Default workspace
// preference.

import ProfileSettings from '@/apps/workspace/account/settings/ProfileSettings.vue';
import LocaleLoadNotice from '@/shared/components/ui/LocaleLoadNotice.vue';
import { organizationSchema } from '@/schemas/shapes/organizations/organization';
import type { Organization } from '@/types/organization';
import { createTestingPinia } from '@pinia/testing';
import { flushPromises, mount, VueWrapper } from '@vue/test-utils';
import axios from 'axios';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { nextTick, reactive, ref } from 'vue';
import { createTestI18n } from '@tests/setup';

// vue-router stubs
vi.mock('vue-router', () => ({
  useRoute: () => ({ path: '/account/settings/profile' }),
  useRouter: () => ({ push: vi.fn(), replace: vi.fn() }),
  RouterLink: {
    name: 'RouterLink',
    template: '<a :href="to"><slot /></a>',
    props: ['to'],
  },
}));

// Child components mocked away to keep the test focused
vi.mock('@/shared/components/icons/OIcon.vue', () => ({
  default: { name: 'OIcon', template: '<span class="o-icon" />', props: ['collection', 'name', 'class'] },
}));
vi.mock('@/shared/components/ui/LanguageToggle.vue', () => ({
  default: { name: 'LanguageToggle', template: '<button class="language-toggle" />' },
}));
vi.mock('@/shared/components/ui/ThemeToggle.vue', () => ({
  default: {
    name: 'ThemeToggle',
    template: '<div class="theme-toggle" />',
    props: ['disabled', 'ariaBusy'],
    emits: ['theme-changed'],
  },
}));
vi.mock('@/apps/workspace/layouts/SettingsLayout.vue', () => ({
  default: { name: 'SettingsLayout', template: '<div class="mock-settings-layout"><slot /></div>' },
}));

// Exercise useAccount and its response validation with a local API stub.
const getAccount = vi.fn();
const account = {
  id: 1,
  email: 'user@example.com',
  created_at: '2024-01-01T00:00:00Z',
  status: 2,
  email_verified: true,
  mfa_enabled: false,
  recovery_codes_count: 0,
};

// Bootstrap store — exposes i18n_enabled / has_password via storeToRefs
const bootstrapStore = {
  authenticated: true,
  email: 'user@example.com',
  i18n_enabled: ref(false),
  ui: ref({}),
  has_password: ref(true),
};
vi.mock('@/shared/stores/bootstrapStore', () => ({
  useBootstrapStore: () => bootstrapStore,
}));

const localeSaveFailure = ref<{ locale: string; accountExtid: string } | null>(null);
vi.mock('@/shared/stores/languageStore', () => ({
  useLanguageStore: () => ({ localeLoadFailure: ref(null), localeSaveFailure }),
}));

// Identity store: the row reads isCustom (hidden on custom domains).
const isCustomRef = ref(false);
vi.mock('@/shared/stores/identityStore', () => ({
  useProductIdentity: () => ({ isCustom: isCustomRef }),
}));

// Organization store: only what the Default workspace row reads and calls.
// The store's own behavior (request body, refetch, current org) is covered
// end to end in OrganizationsSettings.spec.ts and organizationStore.spec.ts.
const organizationStore = reactive({
  organizations: [] as Organization[],
  isListFetched: true,
  isListLoading: false,
  defaultUnconfirmed: false,
  loading: false,
  fetchOrganizations: vi.fn(),
  setDefaultOrganization: vi.fn(),
});
vi.mock('@/shared/stores/organizationStore', () => ({
  useOrganizationStore: () => organizationStore,
}));

const showMock = vi.fn();
vi.mock('@/shared/stores/notificationsStore', () => ({
  useNotificationsStore: () => ({ show: showMock }),
}));

/** An Organization parsed from an organizations-list wire record */
const org = (objid: string, over: Record<string, unknown> = {}): Organization =>
  organizationSchema.parse({
    objid,
    extid: `on_${objid}`,
    display_name: `Org ${objid}`,
    description: null,
    owner_id: 'cust-owner',
    contact_email: null,
    planid: 'free_v1',
    is_default: false,
    is_current_user_default: false,
    current_user_role: 'member',
    created: 1700000000,
    updated: 1700000000,
    ...over,
  });

const i18n = createTestI18n();

let wrapper: VueWrapper | undefined;

beforeEach(() => {
  vi.clearAllMocks();
  getAccount.mockReset().mockResolvedValue({ data: account });
  bootstrapStore.authenticated = true;
  bootstrapStore.has_password.value = true;
  bootstrapStore.i18n_enabled.value = false;
  localeSaveFailure.value = null;
  isCustomRef.value = false;
  organizationStore.organizations = [];
  organizationStore.isListFetched = true;
  organizationStore.isListLoading = false;
  organizationStore.defaultUnconfirmed = false;
  organizationStore.loading = false;
  organizationStore.fetchOrganizations.mockResolvedValue([]);
  organizationStore.setDefaultOrganization.mockReset();
});

afterEach(() => {
  wrapper?.unmount();
  wrapper = undefined;
});

const mountComponent = (attachTo?: HTMLElement) => {
  wrapper = mount(ProfileSettings, {
    attachTo,
    global: {
      provide: { api: { get: getAccount } },
      plugins: [i18n, createTestingPinia({ createSpy: vi.fn, stubActions: false })],
    },
  });
  return wrapper;
};

describe('ProfileSettings', () => {
  describe('On mount', () => {
    it('fetches account info exactly once', async () => {
      mountComponent();
      await flushPromises();

      expect(getAccount).toHaveBeenCalledTimes(1);
      expect(getAccount).toHaveBeenCalledWith('/auth/account');
    });
  });

  const mountWithLanguageNotice = () => {
    bootstrapStore.i18n_enabled.value = true;
    wrapper = mount(
      {
        components: { LocaleLoadNotice, ProfileSettings },
        template: '<div><LocaleLoadNotice /><ProfileSettings /></div>',
      },
      {
        attachTo: document.body,
        global: {
          provide: { api: { get: getAccount } },
          plugins: [i18n, createTestingPinia({ createSpy: vi.fn })],
        },
      }
    );
    return wrapper;
  };

  const alert = '[data-testid="locale-save-notice"]';
  const retry = '[data-testid="locale-save-notice-retry"]';

  it.each(['before', 'after'])(
    'keeps a save failure received %s Profile mounts at the top until a local choice',
    async (timing) => {
      const failure = { locale: 'de', accountExtid: 'account' };
      if (timing === 'before') localeSaveFailure.value = failure;
      const page = mountWithLanguageNotice();
      await flushPromises();
      if (timing === 'after') localeSaveFailure.value = failure;
      await nextTick();

      const profile = page.getComponent(ProfileSettings);
      expect(profile.find('.language-toggle').exists()).toBe(true);
      expect(profile.find(alert).exists()).toBe(false);
      expect(page.findAll(retry)).toHaveLength(1);
    }
  );

  it('puts the single save alert and retry after Language for a local choice', async () => {
    const page = mountWithLanguageNotice();
    await flushPromises();
    const profile = page.getComponent(ProfileSettings);
    const toggle = profile.getComponent({ name: 'LanguageToggle' });
    toggle.vm.$emit('localeSelected', 'de');
    await nextTick();
    localeSaveFailure.value = { locale: 'de', accountExtid: 'account' };
    await nextTick();

    const picker = profile.get<HTMLButtonElement>('.language-toggle').element;
    expect(page.findAll(alert)).toHaveLength(1);
    expect(profile.get(alert).attributes('role')).toBe('alert');
    const position = picker.compareDocumentPosition(profile.get(retry).element);
    expect(position & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();

    // The footer can cover Retry on a short screen. Follow the picker
    // only if it still has focus when the menu finishes closing.
    const target = profile.get(alert).element.parentElement!;
    target.scrollIntoView = vi.fn();
    picker.parentElement!.scrollIntoView = vi.fn();
    picker.focus();
    toggle.vm.$emit('localeChanged', 'de');
    await new Promise(requestAnimationFrame);
    expect(target.scrollIntoView).toHaveBeenCalledWith({ block: 'nearest' });
    expect(document.activeElement).toBe(picker);

    toggle.vm.$emit('localeChanged', 'de');
    profile.get<HTMLButtonElement>(retry).element.focus();
    await new Promise(requestAnimationFrame);
    expect(target.scrollIntoView).toHaveBeenCalledTimes(1);

    bootstrapStore.i18n_enabled.value = false;
    await flushPromises();
    expect(profile.find(alert).exists()).toBe(false);
    expect(page.findAll(alert)).toHaveLength(1);

    bootstrapStore.i18n_enabled.value = true;
    await flushPromises();
    expect(profile.find(retry).exists()).toBe(true);
    expect(page.findAll(alert)).toHaveLength(1);
  });

  describe('Email verification status', () => {
    // green-600 small text on the translucent card is ~3.2:1 and fails the
    // axe color-contrast rule; green-700 (light) / green-400 (dark) pass AA.
    it('renders the verified label with AA-contrast green classes', async () => {
      const profile = mountComponent();
      await flushPromises();
      const label = profile
        .findAll('span.text-sm')
        .find((el) => el.text().includes('web.auth.account.verified'));
      expect(label).toBeDefined();
      expect(label!.classes()).toEqual(
        expect.arrayContaining(['text-green-700', 'dark:text-green-400'])
      );
      expect(label!.classes()).not.toContain('text-green-600');
    });

    it('waits for an explicit false before showing the unverified label', async () => {
      getAccount.mockResolvedValueOnce({ data: { ...account, email_verified: false } });
      const profile = mountComponent();
      expect(profile.text()).not.toContain('web.auth.account.not_verified');
      expect(profile.text()).toContain('web.auth.account.checking_verification');
      await flushPromises();
      expect(profile.text()).toContain('web.auth.account.not_verified');
      expect(profile.text()).not.toContain('web.auth.session.retry');
    });

    it('offers a retry for a response missing the verification flag', async () => {
      getAccount.mockResolvedValueOnce({ data: { ...account, email_verified: undefined } });
      const profile = mountComponent();
      await flushPromises();
      expect(profile.text()).not.toContain('web.auth.account.not_verified');
      expect(profile.text()).toContain('web.auth.account.verification_unavailable');
      expect(profile.text()).toContain('web.auth.session.retry');
    });

    it('retries a failed read once and moves focus to the confirmed status', async () => {
      let finish!: () => void;
      getAccount
        .mockRejectedValueOnce(new Error('Service unavailable'))
        .mockImplementationOnce(() => new Promise((resolve) => {
          finish = () => resolve({ data: account });
        }));
      const profile = mountComponent(document.body);
      await flushPromises();
      expect(profile.text()).not.toContain('web.auth.account.not_verified');
      const status = profile.get('[role="status"]');
      expect(status.text()).toBe('web.auth.account.verification_unavailable');
      const retry = profile.get('section button');
      expect(retry.text()).toBe('web.auth.session.retry');
      (retry.element as HTMLButtonElement).focus();
      await retry.trigger('click');
      expect(status.text()).toBe('web.auth.account.checking_verification');
      expect(retry.attributes('aria-disabled')).toBe('true');
      await retry.trigger('click');
      expect(getAccount).toHaveBeenCalledTimes(2);
      finish();
      await flushPromises();
      expect(status.text()).toBe('web.auth.account.verified');
      expect(document.activeElement).toBe(status.element);
      expect(profile.text()).not.toContain('web.auth.session.retry');
    });

    it('keeps the SSO label without a retry when account details are unavailable', async () => {
      bootstrapStore.has_password.value = false;
      getAccount.mockRejectedValueOnce(new Error('Service unavailable'));
      const profile = mountComponent();
      await flushPromises();
      expect(profile.text()).toContain('web.auth.account.sso_linked');
      expect(profile.text()).not.toContain('web.auth.account.verification_unavailable');
      expect(profile.text()).not.toContain('web.auth.session.retry');
    });
  });
});

// ── Default workspace ───────────────────────────────────────────────────────
// Members who own no organization (invite, tenant SSO) cannot open /orgs, so
// this row is where they choose their default.

const row = () => wrapper!.find('[data-testid="default-workspace-setting"]');
const select = () => wrapper!.find<HTMLSelectElement>('[data-testid="default-workspace-select"]');
const saveButton = () => wrapper!.find('[data-testid="default-workspace-save"]');
const description = () =>
  row()
    .get(`[id="${select().attributes('aria-describedby')}"]`)
    .text();

/** Like a store that saved: the default flag moves to `chosen`. */
const moveDefaultTo = (chosen: Organization) => {
  organizationStore.organizations = organizationStore.organizations.map((o) => ({
    ...o,
    is_current_user_default: o.objid === chosen.objid,
  }));
};

/** setDefaultOrganization that succeeds and moves the flag */
const saveSucceeds = (previous: string | null) =>
  organizationStore.setDefaultOrganization.mockImplementation(async (chosen: Organization) => {
    moveDefaultTo(chosen);
    return { organization_id: chosen.objid, previous_default_organization_id: previous };
  });

const delaySave = () => {
  let finish: () => void;
  const pending = new Promise<void>((resolve) => {
    finish = resolve;
  });
  organizationStore.setDefaultOrganization.mockImplementationOnce(async (chosen: Organization) => {
    await pending;
    moveDefaultTo(chosen);
    return { organization_id: chosen.objid, previous_default_organization_id: 'a' };
  });
  return () => finish();
};

const choose = async (objid: string) => {
  await select().setValue(objid);
  await flushPromises();
};

const save = async () => {
  await saveButton().trigger('click');
  await flushPromises();
};

const mountWith = async (orgs: Organization[]) => {
  organizationStore.organizations = orgs;
  mountComponent();
  await flushPromises();
};

describe('ProfileSettings default workspace', () => {
  it('is hidden for a user in a single organization', async () => {
    await mountWith([org('a', { is_current_user_default: true })]);

    expect(row().exists()).toBe(false);
  });

  it('distinguishes the saved and proposed default without changing option values', async () => {
    await mountWith([
      org('a', { extid: 'on1234', display_name: 'Studio', is_current_user_default: true }),
      org('b', { extid: 'on5678', display_name: 'Studio' }),
    ]);

    expect(select().findAll('option').map((option) => option.text())).toEqual([
      '[1234] Studio',
      '[5678] Studio',
    ]);
    await select().setValue('b');
    expect(description()).toContain('[1234] Studio');
    expect(select().element.value).toBe('b');
  });

  it('lists every organization when the user belongs to more than one', async () => {
    await mountWith([org('a', { is_current_user_default: true }), org('b')]);

    expect(row().exists()).toBe(true);
    expect(row().find('label').text()).toBe('web.settings.default_workspace.title');
    expect(row().find('label').attributes('for')).toBe(select().attributes('id'));
    const options = select().findAll('option');
    expect(options.map((o) => o.text())).toEqual(['Org a', 'Org b']);
    expect(saveButton().text()).toBe('web.COMMON.word_save');
  });

  it("starts on this user's default, not the owner's auto-created workspace", async () => {
    await mountWith([org('a', { is_default: true }), org('b', { is_current_user_default: true })]);

    expect(select().element.value).toBe('b');
    expect(select().text()).not.toContain('web.settings.default_workspace.not_set');
  });

  it('shows a disabled "Not set" placeholder when no default is recorded', async () => {
    await mountWith([org('a'), org('b')]);

    const placeholder = select().find('option[value=""]');
    expect(placeholder.exists()).toBe(true);
    expect(placeholder.text()).toBe('web.settings.default_workspace.not_set');
    expect(placeholder.attributes('disabled')).toBeDefined();
    expect(select().element.value).toBe('');
  });

  // Acceptance: a user who owns no organization (joined both by invitation)
  // chooses between the two here. /orgs stays owner-only (router guard,
  // guards.routes.spec.ts), so this row is their only entry point.
  it('lets a user who owns no organization choose between two joined workspaces', async () => {
    await mountWith([
      org('a', { current_user_role: 'member', is_default: true, owner_id: 'cust-other-a' }),
      org('b', { current_user_role: 'member', is_default: true, owner_id: 'cust-other-b' }),
    ]);
    saveSucceeds(null);

    expect(select().findAll('option:not([disabled])').map((o) => o.text()))
      .toEqual(['Org a', 'Org b']);

    await choose('b');
    await save();

    expect(organizationStore.setDefaultOrganization).toHaveBeenCalledWith(
      expect.objectContaining({ objid: 'b', current_user_role: 'member' })
    );
    expect(select().element.value).toBe('b');
  });

  // On a custom domain the domain picks the workspace, and the endpoint
  // refuses organizations outside the membership's domain scope. The list
  // is not filtered by domain, so the row is not shown (as the switcher).
  it('is hidden on a custom domain', async () => {
    isCustomRef.value = true;
    await mountWith([org('a', { is_current_user_default: true }), org('b')]);

    expect(row().exists()).toBe(false);
  });
});

// WCAG 3.2.2: arrow keys on a closed select fire `change` in some browsers,
// so choosing must not save; the Save button does.
describe('ProfileSettings default workspace: choosing and saving', () => {
  it('does not save when the selection changes', async () => {
    await mountWith([org('a', { is_current_user_default: true }), org('b')]);

    await choose('b');
    await select().trigger('keydown', { key: 'ArrowDown' });
    await flushPromises();

    expect(organizationStore.setDefaultOrganization).not.toHaveBeenCalled();
    expect(select().element.value).toBe('b');
    expect(select().attributes('disabled')).toBeUndefined();
  });

  it('distinguishes the saved default from the pending choice until a retry succeeds', async () => {
    await mountWith([org('a', { is_default: true }), org('b', { is_current_user_default: true })]);
    const errorSpy = vi.spyOn(console, 'error').mockImplementation(() => {});
    organizationStore.setDefaultOrganization.mockRejectedValueOnce(new Error('Save failed'));
    saveSucceeds('b');

    expect(description()).not.toContain('Org b');
    await choose('a');
    await save();
    errorSpy.mockRestore();
    expect(description()).toContain('Org b');
    expect(description()).not.toContain('Org a');

    await save();
    expect(description()).not.toContain('Org b');
    expect(saveButton().attributes('aria-disabled')).toBe('true');
  });

  it('lets the user explicitly save the previous default after an unconfirmed change', async () => {
    await mountWith([org('a', { is_current_user_default: true }), org('b')]);
    const errorSpy = vi.spyOn(console, 'error').mockImplementation(() => {});
    organizationStore.setDefaultOrganization.mockImplementationOnce(async () => {
      organizationStore.defaultUnconfirmed = true;
      throw new Error('No reply');
    });

    await choose('b');
    await save();
    errorSpy.mockRestore();
    expect(select().element.value).toBe('b');
    expect(description()).not.toContain('Org a');
    expect(description()).toContain('web.organizations.make_default_unconfirmed');
    await choose('a');
    expect(saveButton().attributes('aria-disabled')).toBe('false');
    expect(organizationStore.setDefaultOrganization).toHaveBeenCalledTimes(1);

    organizationStore.setDefaultOrganization.mockImplementationOnce(async () => {
      organizationStore.defaultUnconfirmed = false;
      return { organization_id: 'a' };
    });
    await save();
    expect(organizationStore.setDefaultOrganization).toHaveBeenLastCalledWith(
      expect.objectContaining({ objid: 'a' })
    );
    expect(saveButton().attributes('aria-disabled')).toBe('true');
    expect(description()).not.toContain('web.organizations.make_default_unconfirmed');
  });

  it('marks Save unavailable while the choice is the saved default', async () => {
    await mountWith([org('a', { is_current_user_default: true }), org('b')]);

    expect(saveButton().attributes('aria-disabled')).toBe('true');
    // aria-disabled, not disabled, so focus survives a press
    expect(saveButton().attributes('disabled')).toBeUndefined();
    await save();
    expect(organizationStore.setDefaultOrganization).not.toHaveBeenCalled();

    await choose('b');
    expect(saveButton().attributes('aria-disabled')).toBe('false');
    await choose('a');
    expect(saveButton().attributes('aria-disabled')).toBe('true');
  });

  it('saves the chosen organization on Save and reports success', async () => {
    await mountWith([org('a', { is_current_user_default: true }), org('b')]);
    saveSucceeds('a');

    await choose('b');
    await save();

    expect(organizationStore.setDefaultOrganization).toHaveBeenCalledTimes(1);
    expect(organizationStore.setDefaultOrganization).toHaveBeenCalledWith(
      expect.objectContaining({ objid: 'b', extid: 'on_b' })
    );
    expect(select().element.value).toBe('b');
    expect(saveButton().attributes('aria-disabled')).toBe('true');
    expect(showMock).toHaveBeenCalledWith(
      'web.organizations.make_default_success',
      'success',
      'top'
    );
  });

  it('confirms the refreshed label if a new workspace takes the old label during save', async () => {
    const first = org('a', { extid: 'onw1234', display_name: 'Studio' });
    const second = org('b', { extid: 'one5678', display_name: 'Studio' });
    const translate = vi.spyOn(i18n.global, 't');
    organizationStore.setDefaultOrganization.mockImplementationOnce(async () => {
      organizationStore.organizations = [
        first,
        { ...second, is_current_user_default: true },
        org('c', { display_name: '[5678] Studio' }),
      ];
      return { organization_id: 'b' };
    });

    try {
      await mountWith([{ ...first, is_current_user_default: true }, second]);
      await choose('b');
      await save();
      expect(translate).toHaveBeenCalledWith('web.organizations.make_default_success', {
        name: '[e5678] Studio',
      });
    } finally {
      translate.mockRestore();
    }
  });

  it('shows the newer default and keeps the queued choice available for retry', async () => {
    await mountWith([org('a', { is_current_user_default: true }), org('b'), org('c')]);
    organizationStore.setDefaultOrganization.mockImplementationOnce(async () => {
      organizationStore.organizations = [org('a'), org('b'), org('c', { is_current_user_default: true })];
      return { organization_id: 'b', changedElsewhere: true };
    });

    await choose('b');
    await save();

    expect(description()).toContain('Org c');
    expect(select().element.value).toBe('b');
    expect(saveButton().attributes('aria-disabled')).toBe('false');
    expect(showMock).toHaveBeenCalledWith('web.organizations.make_default_changed', 'info', 'top');
  });

  it('keeps a later choice of the old default when another tab saved a third one', async () => {
    const newer = org('c');
    await mountWith([org('a', { is_current_user_default: true }), org('b'), newer]);
    let finish!: () => void;
    const pending = new Promise<void>((resolve) => { finish = resolve; });
    organizationStore.setDefaultOrganization.mockImplementationOnce(async () => {
      await pending;
      moveDefaultTo(newer);
      return { organization_id: 'b', changedElsewhere: true };
    });

    await choose('b');
    await save();
    await choose('a');
    finish();
    await flushPromises();

    expect(select().element.value).toBe('a');
    expect(description()).toContain('Org c');
    expect(saveButton().attributes('aria-disabled')).toBe('false');
  });

  it('marks Save busy and ignores another press while saving', async () => {
    await mountWith([org('a', { is_current_user_default: true }), org('b')]);
    const finish = delaySave();

    await choose('b');
    await save();
    expect(saveButton().attributes('aria-busy')).toBe('true');
    expect(saveButton().attributes('aria-disabled')).toBe('true');
    expect(select().attributes('disabled')).toBeUndefined();
    await save();
    expect(organizationStore.setDefaultOrganization).toHaveBeenCalledTimes(1);

    finish();
    await flushPromises();
    expect(saveButton().attributes('aria-busy')).toBe('false');
  });

  it('keeps the previous default selected if picked again during a save', async () => {
    await mountWith([org('a', { is_current_user_default: true }), org('b')]);
    const finish = delaySave();

    await choose('b');
    await save();
    await choose('a');
    finish();
    await flushPromises();

    expect(select().element.value).toBe('a');
    expect(description()).toContain('Org b');
    expect(saveButton().attributes('aria-disabled')).toBe('false');
    expect(organizationStore.setDefaultOrganization).toHaveBeenCalledTimes(1);

    saveSucceeds('b');
    await save();
    expect(organizationStore.setDefaultOrganization).toHaveBeenLastCalledWith(
      expect.objectContaining({ objid: 'a' })
    );
    expect(saveButton().attributes('aria-disabled')).toBe('true');
  });

  it('explains when the saved workspace is missing from the refreshed list', async () => {
    const saved = org('a', { is_current_user_default: true });
    await mountWith([saved, org('b'), org('c')]);
    organizationStore.setDefaultOrganization.mockImplementationOnce(async () => {
      organizationStore.organizations = [org('c'), saved];
      return { organization_id: 'b', unavailable: true };
    });

    await choose('b');
    await save();

    expect(select().element.value).toBe('a');
    expect(showMock).toHaveBeenCalledExactlyOnceWith(
      'web.organizations.make_default_unavailable',
      'info',
      'top'
    );
  });

  it('follows a refreshed default if the user left the submitted choice alone', async () => {
    const refreshed = org('c');
    await mountWith([org('a', { is_current_user_default: true }), org('b'), refreshed]);
    organizationStore.setDefaultOrganization.mockImplementationOnce(
      async (chosen: Organization) => {
        // The store moves the flag locally before refetching the list.
        moveDefaultTo(chosen);
        await nextTick();
        moveDefaultTo(refreshed);
        return { organization_id: chosen.objid, previous_default_organization_id: 'a' };
      }
    );

    await choose('b');
    await save();

    expect(select().element.value).toBe('c');
    expect(saveButton().attributes('aria-disabled')).toBe('true');
    expect(showMock).not.toHaveBeenCalledWith(
      'web.organizations.make_default_success',
      expect.anything(),
      expect.anything()
    );
  });

  it('replaces the placeholder once a first default is saved', async () => {
    await mountWith([org('a'), org('b')]);
    saveSucceeds(null);

    await choose('a');
    expect(description()).toContain('web.settings.default_workspace.not_set');
    await save();
    expect(description()).not.toContain('web.settings.default_workspace.not_set');

    expect(organizationStore.setDefaultOrganization).toHaveBeenCalledWith(
      expect.objectContaining({ objid: 'a' })
    );
    expect(select().find('option[value=""]').exists()).toBe(false);
    expect(select().element.value).toBe('a');
  });

  it('reports a failure and keeps the choice so Save can be pressed again', async () => {
    await mountWith([org('a', { is_current_user_default: true }), org('b')]);
    organizationStore.setDefaultOrganization.mockRejectedValue(new Error('Invalid organization'));
    const errorSpy = vi.spyOn(console, 'error').mockImplementation(() => {});

    await choose('b');
    await save();

    expect(organizationStore.setDefaultOrganization).toHaveBeenCalledTimes(1);
    expect(select().element.value).toBe('b');
    expect(saveButton().attributes('aria-disabled')).toBe('false');
    expect(showMock).toHaveBeenCalledWith('web.organizations.make_default_error', 'error', 'top');
    expect(showMock).not.toHaveBeenCalledWith(
      'web.organizations.make_default_success',
      expect.anything(),
      expect.anything()
    );
    errorSpy.mockRestore();
  });

  it('stays quiet when a sign-out cancels the change', async () => {
    await mountWith([org('a', { is_current_user_default: true }), org('b')]);
    organizationStore.setDefaultOrganization.mockRejectedValue(new axios.CanceledError());
    const errorSpy = vi.spyOn(console, 'error').mockImplementation(() => {});

    await choose('b');
    await save();

    expect(showMock).not.toHaveBeenCalled();
    expect(errorSpy).not.toHaveBeenCalled();
    errorSpy.mockRestore();
  });
});

describe('ProfileSettings default workspace: following the saved default', () => {
  it('follows a default changed elsewhere (e.g. Make default on /orgs)', async () => {
    await mountWith([org('a', { is_current_user_default: true }), org('b')]);

    moveDefaultTo(organizationStore.organizations[1]);
    await flushPromises();

    expect(select().element.value).toBe('b');
    expect(saveButton().attributes('aria-disabled')).toBe('true');
  });

  it('keeps an unsaved choice when the default changes elsewhere', async () => {
    await mountWith([org('a', { is_current_user_default: true }), org('b'), org('c')]);

    await choose('c');
    moveDefaultTo(organizationStore.organizations[1]);
    await flushPromises();

    expect(select().element.value).toBe('c');
    expect(saveButton().attributes('aria-disabled')).toBe('false');
  });

  it('starts over from the reloaded list after a store reset', async () => {
    await mountWith([org('a', { is_current_user_default: true }), org('b'), org('c')]);
    await choose('c');

    organizationStore.organizations = [];
    await flushPromises();
    expect(row().exists()).toBe(false);

    organizationStore.organizations = [org('a'), org('b', { is_current_user_default: true })];
    await flushPromises();
    expect(select().element.value).toBe('b');
  });
});

describe('ProfileSettings default workspace: loading the organization list', () => {
  it('fetches the list when it has not been loaded', async () => {
    organizationStore.isListFetched = false;
    await mountWith([]);

    expect(organizationStore.fetchOrganizations).toHaveBeenCalledTimes(1);
  });

  it('does not fetch again when the list is loaded', async () => {
    await mountWith([]);

    expect(organizationStore.fetchOrganizations).not.toHaveBeenCalled();
  });

  // OrganizationContextBar (in the layout) usually starts the fetch first;
  // a second call would abort it.
  it('waits while a list fetch is in flight, then fetches if the list is still missing', async () => {
    organizationStore.isListFetched = false;
    organizationStore.isListLoading = true;
    await mountWith([]);
    expect(organizationStore.fetchOrganizations).not.toHaveBeenCalled();

    // that fetch failed or was cancelled; no list arrived
    organizationStore.isListLoading = false;
    await flushPromises();

    expect(organizationStore.fetchOrganizations).toHaveBeenCalledTimes(1);
  });

  // `loading` is shared by every store action, so it is no reason to wait.
  it('does not wait on other store actions', async () => {
    organizationStore.isListFetched = false;
    organizationStore.loading = true;
    await mountWith([]);

    expect(organizationStore.fetchOrganizations).toHaveBeenCalledTimes(1);
  });

  it('does not fetch when the list fetch it waited on brought the list', async () => {
    organizationStore.isListFetched = false;
    organizationStore.isListLoading = true;
    await mountWith([]);

    organizationStore.organizations = [org('a', { is_current_user_default: true }), org('b')];
    organizationStore.isListFetched = true;
    organizationStore.isListLoading = false;
    await flushPromises();

    expect(organizationStore.fetchOrganizations).not.toHaveBeenCalled();
    expect(row().exists()).toBe(true);
  });

  it('leaves the row hidden when the fetch fails, and does not retry', async () => {
    organizationStore.isListFetched = false;
    organizationStore.fetchOrganizations.mockRejectedValue(new Error('Network Error'));
    const errorSpy = vi.spyOn(console, 'error').mockImplementation(() => {});
    await mountWith([]);

    // a later list fetch settling does not start another attempt
    organizationStore.isListLoading = true;
    await flushPromises();
    organizationStore.isListLoading = false;
    await flushPromises();

    expect(organizationStore.fetchOrganizations).toHaveBeenCalledTimes(1);
    expect(row().exists()).toBe(false);
    expect(errorSpy).toHaveBeenCalledTimes(1);
    errorSpy.mockRestore();
  });

  // Signing out resets the store, which clears isListFetched.
  it('does not fetch after sign-out resets the store', async () => {
    await mountWith([org('a'), org('b')]);

    bootstrapStore.authenticated = false;
    organizationStore.organizations = [];
    organizationStore.isListFetched = false;
    await flushPromises();

    expect(organizationStore.fetchOrganizations).not.toHaveBeenCalled();
  });

  it('stays quiet when its fetch is superseded, and uses the list the other fetch brings', async () => {
    organizationStore.isListFetched = false;
    organizationStore.fetchOrganizations.mockRejectedValue(new axios.CanceledError());
    const errorSpy = vi.spyOn(console, 'error').mockImplementation(() => {});
    await mountWith([]);

    expect(row().exists()).toBe(false);
    expect(errorSpy).not.toHaveBeenCalled();

    // the superseding fetch lands
    organizationStore.organizations = [org('a'), org('b')];
    organizationStore.isListFetched = true;
    await flushPromises();

    expect(row().exists()).toBe(true);
    expect(organizationStore.fetchOrganizations).toHaveBeenCalledTimes(1);
    errorSpy.mockRestore();
  });
});
