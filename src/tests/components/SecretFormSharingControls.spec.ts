import { createTestingPinia } from '@pinia/testing';
import { createTestI18n } from '@tests/setup';
import { captureAppLogs, captureConsole } from '@tests/utils/appLogs';
import { flushPromises, mount, type VueWrapper } from '@vue/test-utils';
import { readFileSync } from 'node:fs';
import { setActivePinia } from 'pinia';
import { nextTick, type Plugin } from 'vue';
import { createI18n } from 'vue-i18n';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

import SecretForm from '@/apps/secret/components/form/SecretForm.vue';
import WorkspaceSecretForm from '@/apps/workspace/components/forms/WorkspaceSecretForm.vue';
import type { SharingPolicy } from '@/schemas/contracts/sharing-policy';
import { __resetDomainContextForTesting, useDomainContext } from '@/shared/composables/useDomainContext';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { useNotificationsStore } from '@/shared/stores/notificationsStore';
import { useOrganizationStore } from '@/shared/stores/organizationStore';
import { useSecretStore } from '@/shared/stores/secretStore';
import type { Organization } from '@/types/organization';

const fetchAllPermissions = vi.fn();
vi.mock('@/shared/composables/useResourcePermissions', () => ({
  useResourcePermissions: () => ({ fetchAllPermissions }),
}));
vi.mock('vue-router', async importOriginal => ({
  ...await importOriginal<typeof import('vue-router')>(),
  useRouter: () => ({ push: vi.fn() }),
}));

const unrestricted: SharingPolicy = {
  recipient_email_mode: 'unrestricted', recipient_email_domains: [],
  passphrase_required: false, max_ttl: null,
};

function organization(id: string, policy = unrestricted): Organization {
  return {
    objid: id, extid: id, display_name: id, description: null, contact_email: null,
    is_default: false, is_current_user_default: false, active_subscription: false,
    planid: 'free_v1', created: new Date(), updated: new Date(),
    sharing_policy: policy, limits: { secret_lifetime: -1 },
  };
}

function snapshot(id: string, domains: Record<string, boolean>) {
  return { organizations: [{ extid: id, domains: Object.entries(domains).map(([name, required]) => ({
    extid: name, display_domain: name, served: true, passphrase_required: required,
  })) }] };
}

const passphrase = '[data-testid="secret-passphrase-input"]';
const recipient = '[data-testid="secret-recipient-input"]';
const ttl = '[data-testid="secret-ttl-select"]';
let wrapper: VueWrapper;

function setup(org: Organization, i18n: Plugin = createTestI18n()) {
  const pinia = createTestingPinia({ createSpy: vi.fn });
  setActivePinia(pinia);
  const bootstrap = useBootstrapStore();
  bootstrap.$patch({
    authenticated: true, site_host: 'canonical.example', domain_strategy: 'canonical',
    domains_enabled: true, secret_options: { default_ttl: 3600, ttl_options: [60, 3600] },
  });
  const organizations = useOrganizationStore();
  organizations.currentOrganization = org;
  const global = { plugins: [pinia, i18n], provide: { api: {} } };
  const render = (props: Record<string, unknown> = {}) => {
    wrapper = mount(SecretForm, {
      props: { enabled: true, withRecipient: true, ...props },
      global,
    });
  };
  return { bootstrap, organizations, render, global };
}

beforeEach(() => {
  fetchAllPermissions.mockReset().mockResolvedValue({ organizations: [] });
  sessionStorage.clear();
});

afterEach(() => {
  wrapper.unmount();
  __resetDomainContextForTesting();
});

describe('sharing controls in the creation form', () => {
  it.each([true, false])('labels the minimum length hint as optional only when passphrase required=%s is false', async required => {
    const { bootstrap, render } = setup(organization('org', { ...unrestricted, passphrase_required: required }));
    bootstrap.$patch({ secret_options: {
      default_ttl: 3600, ttl_options: [60, 3600], passphrase: { minimum_length: 4 },
    } });
    render();
    await flushPromises();
    const hint = wrapper.get(passphrase).element.closest('.relative')!.parentElement!.textContent ?? '';
    // The test i18n renders keys. The plain key's English text ends "(Optional)".
    expect(hint.includes('web.secrets.passphraseMinimumLengthRequired')).toBe(required);
    expect(/passphraseMinimumLength(?!Required)/.test(hint)).toBe(!required);
  });

  it('keeps the error banner below page menus and never raises the card over it', async () => {
    const { render } = setup(organization('org'));
    // The action menu exists only when Generate is offered.
    render({ withGenerate: true });
    await flushPromises();
    // jsdom has no layout, so this pins the classes the stacking order relies on.
    const banner = wrapper.get('[data-testid="secret-form-alerts"]');
    expect(banner.classes()).toContain('z-[5]');
    expect(banner.classes()).not.toContain('z-50');
    const toggle = wrapper.get('[data-testid="split-button-dropdown-toggle"]');
    const card = toggle.element.closest('.backdrop-blur-sm')!;
    // A card z-index (even one applied only while the menu is open) paints the
    // card over the sticky banner, so the error shows through the fields.
    const raised = () => [...card.classList].filter((name) => /(^|:)z-/.test(name));
    expect(raised()).toEqual([]);
    await toggle.trigger('click');
    expect(toggle.attributes('aria-expanded')).toBe('true');
  });

  it('drops "(Optional)" from the minimum length hint once an optional passphrase is refused', async () => {
    const { bootstrap, render } = setup(organization('org'));
    bootstrap.$patch({ secret_options: {
      default_ttl: 3600, ttl_options: [60, 3600], passphrase: { minimum_length: 8 },
    } });
    render();
    await flushPromises();
    const hint = () => wrapper.get('[data-testid="secret-passphrase-minimum-hint"]').text();
    // The test i18n renders keys. The plain key's English text ends "(Optional)".
    expect(hint()).toBe('web.secrets.passphraseMinimumLength');

    await wrapper.get('textarea').setValue('draft secret');
    await wrapper.get(passphrase).setValue('short');
    await wrapper.get('form').trigger('submit');
    expect(wrapper.get(passphrase).attributes('aria-invalid')).toBe('true');
    expect(hint()).toBe('web.secrets.passphraseMinimumLengthRequired');
    expect(useSecretStore().conceal).not.toHaveBeenCalled();
  });

  it.each(['fr_FR', 'fr_CA'])(
    'shows the length error, hint and notification in %s for a short passphrase',
    async (locale) => {
      const bundle = (code: string) =>
        JSON.parse(readFileSync(`generated/locales/${code}.json`, 'utf-8'));
      const i18n = createI18n({
        legacy: false,
        locale,
        fallbackLocale: 'en',
        missingWarn: false,
        fallbackWarn: false,
        messages: { en: bundle('en'), [locale]: bundle(locale) },
      });
      const { bootstrap, render } = setup(organization('org'), i18n);
      bootstrap.$patch({ secret_options: { passphrase: { minimum_length: 8 } } });
      render();
      await flushPromises();

      await wrapper.get('textarea').setValue('draft');
      await wrapper.get(passphrase).setValue('short');
      await wrapper.get('form').trigger('submit');
      await flushPromises();

      expect(wrapper.get('[data-testid="secret-form-alerts"]').text()).toContain(
        'La phrase secrète doit contenir au moins 8 caractères'
      );
      expect(wrapper.get('[data-testid="secret-passphrase-minimum-hint"]').text()).toBe(
        'Minimum 8 caractères'
      );
      expect(useNotificationsStore().show).toHaveBeenCalledWith(
        expect.stringContaining('formulaire'),
        'error',
        'top'
      );
      expect(useSecretStore().conceal).not.toHaveBeenCalled();
    }
  );

  it('labels the required marker and the passphrase toggle from locale keys', async () => {
    const { render } = setup(organization('org', { ...unrestricted, passphrase_required: true }));
    render();
    await flushPromises();
    // The test i18n renders keys.
    const label = wrapper.get(passphrase).element.closest('.relative')!.parentElement!;
    expect(label.querySelector('label span')!.getAttribute('aria-label')).toBe('web.LABELS.required');
    const toggle = wrapper.get('[data-testid="secret-toggle-passphrase"]');
    expect(toggle.attributes('aria-label')).toBe('web.LABELS.show_passphrase');
    await toggle.trigger('click');
    expect(toggle.attributes('aria-label')).toBe('web.LABELS.hide_passphrase');
  });

  it('pairs Arabic expiry labels with their exact lifetimes', async () => {
    const i18n = createI18n({
      legacy: false,
      locale: 'ar',
      missingWarn: false,
      messages: { ar: JSON.parse(readFileSync('generated/locales/ar.json', 'utf-8')) },
    });
    const { bootstrap, render } = setup(organization('org'), i18n);
    bootstrap.$patch({
      secret_options: { default_ttl: 1800, ttl_options: [300, 1800, 14400, 43200] },
    });
    render();
    await flushPromises();

    const options = wrapper.get(ttl).findAll('option:enabled');
    expect(options.map((option) => [option.attributes('value'), option.text()])).toEqual([
      ['300', 'ينتهي خلال 5 دقائق'],
      ['1800', 'ينتهي خلال 30 دقيقة'],
      ['14400', 'ينتهي خلال 4 ساعات'],
      ['43200', 'ينتهي خلال 12 ساعة'],
    ]);
  });

  it.each([true, false])('replaces an edited host policy and keeps domain passphrase=%s', async required => {
    const { bootstrap, organizations, render } = setup(organization('host', {
      ...unrestricted, max_ttl: 90, passphrase_required: true, recipient_email_mode: 'disabled',
    }));
    bootstrap.$patch({
      domain_strategy: 'custom', display_domain: 'host.example', link_domains: ['links.example'],
      secret_options: { host_sharing_policy: {
        max_ttl: 90, passphrase_required: true, recipient_email_mode: 'disabled',
        organization_extid: 'host', domain_passphrase_required: required,
      } },
    });
    render();
    await flushPromises();
    expect(wrapper.get(passphrase).attributes('required')).toBeDefined();
    expect(wrapper.find(recipient).exists()).toBe(false);
    expect(wrapper.get<HTMLSelectElement>(ttl).element.value).toBe('90');

    organizations.currentOrganization = organization('host');
    await nextTick();
    expect(wrapper.get(passphrase).attributes('required') !== undefined).toBe(required);
    expect(wrapper.find(recipient).exists()).toBe(true);
    expect(wrapper.get<HTMLInputElement>(recipient).element.multiple).toBe(false);
    expect(wrapper.get<HTMLSelectElement>(ttl).element.value).toBe('90');
    expect(wrapper.find('option[value="3600"]').exists()).toBe(true);
    await wrapper.get('textarea').setValue('draft secret');
    if (required) await wrapper.get(passphrase).setValue('secret passphrase');
    await wrapper.get('form').trigger('submit');
    expect(useSecretStore().conceal).toHaveBeenCalledWith(expect.objectContaining({ ttl: 90 }));
  });

  it('clears the draft recipient when the host and workspace have no common domain', async () => {
    const { bootstrap, organizations, render } = setup(organization('first'));
    bootstrap.$patch({
      domain_strategy: 'custom', display_domain: 'branded.example', link_domains: ['links.example'],
      secret_options: { host_sharing_policy: {
        max_ttl: 3600, passphrase_required: false, recipient_email_mode: 'restricted',
        recipient_email_domains: ['first.example'],
      } },
    });
    render();
    await wrapper.get(recipient).setValue('person@first.example');
    organizations.currentOrganization = organization('second', {
      ...unrestricted, recipient_email_mode: 'restricted', recipient_email_domains: ['second.example'],
    });
    await nextTick();
    expect(wrapper.find(recipient).exists()).toBe(false);
    organizations.currentOrganization = organization('first');
    await nextTick();
    expect(wrapper.get<HTMLInputElement>(recipient).element.value).toBe('');
  });

  it('links each invalid field to its own message as other errors clear', async () => {
    const { bootstrap, render } = setup(
      organization('org', {
        ...unrestricted,
        max_ttl: 30,
        recipient_email_mode: 'restricted',
        recipient_email_domains: ['allowed.example'],
      })
    );
    bootstrap.$patch({ secret_options: { passphrase: { minimum_length: 8 } } });
    render();
    await flushPromises();

    const banner = wrapper.get('[data-testid="secret-form-alerts"]');
    const messageFor = (selector: string, attribute = 'aria-errormessage') => {
      const field = wrapper.get(selector);
      expect(field.attributes('aria-invalid')).toBe('true');
      const id = field.attributes(attribute);
      expect(id).toBeTruthy();
      const messages = banner.findAll(`li[id="${id}"]`);
      expect(messages).toHaveLength(1);
      return messages[0].text();
    };

    await wrapper.get('textarea').setValue('draft');
    await wrapper.get(passphrase).setValue('short');
    await wrapper.get(recipient).setValue('person@other.example');
    await wrapper.get('form').trigger('submit');
    await flushPromises();
    expect(messageFor(passphrase)).toBe('web.secrets.error_passphrase_too_short');
    expect(messageFor(recipient)).toBe('web.secrets.error_recipient_restricted');
    expect(messageFor(ttl, 'aria-describedby')).toBe('web.secrets.error_ttl_below_minimum');

    await wrapper.get(recipient).setValue('person@allowed.example');
    await wrapper.get('form').trigger('submit');
    await flushPromises();
    expect(wrapper.get(recipient).attributes('aria-errormessage')).toBeUndefined();
    expect(banner.findAll('li')).toHaveLength(2);
    expect(messageFor(passphrase)).toBe('web.secrets.error_passphrase_too_short');
    expect(messageFor(ttl, 'aria-describedby')).toBe('web.secrets.error_ttl_below_minimum');

    await wrapper.get(passphrase).setValue('x'.repeat(8));
    expect(wrapper.get(passphrase).attributes('aria-invalid')).toBe('false');
    expect(wrapper.get(passphrase).attributes('aria-errormessage')).toBeUndefined();
    expect(banner.findAll('li')).toHaveLength(1);
    expect(messageFor(ttl, 'aria-describedby')).toBe('web.secrets.error_ttl_below_minimum');
    expect(wrapper.get<HTMLTextAreaElement>('textarea').element.value).toBe('draft');
    expect(useSecretStore().conceal).not.toHaveBeenCalled();
  });

  it('keeps the restored pool domain when the new workspace permissions are slow or fail', async () => {
    const { bootstrap, organizations, render } = setup(organization('first'));
    const alternate = 'alternate.example';
    bootstrap.$patch({ link_domains: ['canonical.example', alternate], domain_context: alternate });
    render();
    await flushPromises();
    await wrapper.get('textarea').setValue('draft');

    let fail!: () => void;
    fetchAllPermissions.mockImplementationOnce(() => new Promise(resolve => {
      fail = () => resolve(null);
    }));
    organizations.currentOrganization = organization('second');
    const conceal = vi.mocked(useSecretStore().conceal);
    await wrapper.get('form').trigger('submit');
    expect.soft(conceal).toHaveBeenNthCalledWith(1, expect.objectContaining({ share_domain: alternate }));

    fail();
    await flushPromises();
    await wrapper.get('form').trigger('submit');
    expect(conceal).toHaveBeenNthCalledWith(2, expect.objectContaining({ share_domain: alternate }));
  });

  it('retires a selected domain before submitting during delayed and failed organization switches', async () => {
    const { organizations, render } = setup(organization('first'));
    fetchAllPermissions.mockResolvedValueOnce(snapshot('first', {
      'locked.example': true, 'open.example': false,
    }));
    render();
    await flushPromises();
    const context = useDomainContext();
    expect(wrapper.get(passphrase).attributes('required')).toBeDefined();
    await context.setContext('open.example', true);
    expect(wrapper.get(passphrase).attributes('required')).toBeUndefined();
    await context.setContext('locked.example', true);
    fetchAllPermissions.mockResolvedValueOnce(null);
    expect(await context.refreshDomains()).toBe(false);
    expect(wrapper.get(passphrase).attributes('required')).toBeDefined();

    await wrapper.get('textarea').setValue('draft secret');
    let finishOldRequest!: (value: ReturnType<typeof snapshot>) => void;
    fetchAllPermissions.mockImplementationOnce(() => new Promise(resolve => { finishOldRequest = resolve; }));
    organizations.currentOrganization = organization('second');
    expect(context.currentContext.value.domain).toBe('canonical.example');
    // Submit in the same turn as the switch, before the permission reply.
    await wrapper.get('form').trigger('submit');
    expect(useSecretStore().conceal).toHaveBeenCalledWith(expect.objectContaining({ share_domain: 'canonical.example' }));

    fetchAllPermissions.mockResolvedValueOnce(null);
    organizations.currentOrganization = organization('third');
    await flushPromises();
    finishOldRequest(snapshot('second', { 'late.example': true }));
    await flushPromises();
    expect(context.availableDomains.value).toEqual(['canonical.example']);
    expect(wrapper.get(passphrase).attributes('required')).toBeUndefined();
    await wrapper.get('form').trigger('submit');
    expect(vi.mocked(useSecretStore().conceal).mock.lastCall?.[0].share_domain).toBe('canonical.example');
  });
});

describe('dashboard link domain after a delayed check', () => {
  const east = 'east.example';
  const west = 'west.example';
  const site = 'canonical.example';
  const submit = '[data-testid="split-button-submit"]';
  const confirm = '[data-testid="confirm-link-domain"]';

  async function startCheck(branded = false) {
    const { global, bootstrap } = setup(organization('org'));
    if (branded) bootstrap.$patch({ domain_strategy: 'custom', display_domain: east });
    fetchAllPermissions.mockResolvedValueOnce(snapshot('org', { [east]: false, [west]: false }));
    wrapper = mount(WorkspaceSecretForm, { global });
    await flushPromises();
    const context = useDomainContext();
    expect(context.currentContext.value.domain).toBe(east);
    let resolve!: (value: ReturnType<typeof snapshot>) => void;
    fetchAllPermissions.mockReturnValueOnce(new Promise(done => { resolve = done; }));
    const check = context.refreshDomains();
    const finish = async (domains = [west]) => {
      resolve(snapshot('org', Object.fromEntries(domains.map(name => [name, false]))));
      expect(await check).toBe(true);
      await flushPromises();
    };
    return { context, finish, store: useSecretStore() };
  }

  it('requires consent before retrying an interrupted request under another domain', async () => {
    const { context, finish, store } = await startCheck();
    const draft = { secret: 'draft', recipient: 'reader@example.test' };
    await wrapper.get('textarea').setValue(draft.secret);
    await wrapper.get('#workspace-recipient').setValue(draft.recipient);
    const logs = captureAppLogs();
    vi.mocked(store.conceal).mockRejectedValueOnce(new Error('Interrupted'));
    await wrapper.get('form').trigger('submit');
    await flushPromises();
    expect(logs.error).toHaveBeenCalledOnce();
    expect(store.conceal).toHaveBeenCalledWith(expect.objectContaining({ ...draft, share_domain: east }));

    await finish();
    expect(context.currentContext.value.domain).toBe(west);
    await wrapper.get('form').trigger('submit');
    expect(store.conceal).toHaveBeenCalledTimes(1);
    expect(wrapper.get(submit).attributes('disabled')).toBeDefined();
    await wrapper.get(confirm).trigger('click');
    expect(store.conceal).toHaveBeenCalledTimes(1);
    expect(wrapper.get(submit).attributes('disabled')).toBeUndefined();
    await wrapper.get('form').trigger('submit');
    expect(store.conceal).toHaveBeenLastCalledWith(expect.objectContaining({ ...draft, share_domain: west }));
  });

  it('accepts a different explicit selection after the fallback', async () => {
    const { context, finish, store } = await startCheck();
    await wrapper.get('textarea').setValue('draft');
    await finish();
    expect(wrapper.find(confirm).exists()).toBe(true);
    await context.setContext(site, true);
    expect(wrapper.find(confirm).exists()).toBe(false);
    await wrapper.get('form').trigger('submit');
    expect(store.conceal).toHaveBeenCalledWith(expect.objectContaining({ share_domain: site }));
  });

  it('starts an empty draft on the current domain when generation finishes after a fallback', async () => {
    const { finish, store } = await startCheck();
    useBootstrapStore().$patch({ ui: { enabled: true, capabilities: { receipt: false } } });
    await wrapper.get('[data-testid="split-button-dropdown-toggle"]').trigger('click');
    await wrapper.get('[data-testid="split-button-option-generate-password"]').trigger('click');
    await wrapper.get('#workspace-recipient').setValue('reader@example.test');

    let complete!: () => void;
    const pending = new Promise<void>(resolve => { complete = resolve; });
    vi.mocked(store.fetchReceipt, { partial: true, deep: true }).mockResolvedValueOnce({
      record: {}, details: { show_secret: false },
    });
    vi.mocked(store.generate, { partial: true, deep: true }).mockImplementationOnce(async () => {
      await pending;
      return {
        record: {
          receipt: { identifier: 'receipt1', shortid: 'r1' },
          secret: { identifier: 'generated1', shortid: 's1', secret_ttl: 3600 },
          share_domain: east,
        },
      };
    });
    await wrapper.get('form').trigger('submit');
    expect(store.generate).toHaveBeenCalledWith(expect.objectContaining({ share_domain: east }));
    await finish();
    expect(wrapper.get(confirm).attributes('disabled')).toBeDefined();

    complete();
    await flushPromises();
    expect(wrapper.get<HTMLInputElement>('#workspace-recipient').element.value).toBe('');
    expect(wrapper.find(confirm).exists()).toBe(false);
    expect(wrapper.get(submit).attributes('disabled')).toBeUndefined();
    await wrapper.get('form').trigger('submit');
    expect(store.generate).toHaveBeenLastCalledWith(expect.objectContaining({ share_domain: west }));
  });

  it('protects a recipient alone even when only the site remains, until cleared', async () => {
    const { finish } = await startCheck();
    await wrapper.get('#workspace-recipient').setValue('reader@example.test');
    await finish([]);
    expect(wrapper.find(confirm).exists()).toBe(true);
    await wrapper.get('#workspace-recipient').setValue('');
    expect(wrapper.find(confirm).exists()).toBe(false);
  });

  it('does not offer an empty hostname when a branded page has no replacement', async () => {
    // The shared picker reports its empty pool during setup and refresh.
    const errors = captureConsole('error');
    const { context, finish, store } = await startCheck(true);
    await wrapper.get('textarea').setValue('draft');
    await finish([]);
    expect(context.availableDomains.value).toEqual([]);
    for (const [message] of errors.mock.calls) {
      expect(message).toContain('no domain and an empty link pool');
    }
    expect(wrapper.text()).toContain('web.dashboard.no_link_domain');
    expect(wrapper.find(confirm).exists()).toBe(false);
    await wrapper.get('form').trigger('submit');
    expect(store.conceal).not.toHaveBeenCalled();
  });

  it('does not treat a second automatic fallback as confirmation', async () => {
    const { context, finish } = await startCheck();
    await wrapper.get('textarea').setValue('draft');
    await finish();
    fetchAllPermissions.mockResolvedValueOnce(snapshot('org', {}));
    await context.refreshDomains();
    expect(context.currentContext.value.domain).toBe(site);
    expect(wrapper.get(submit).attributes('disabled')).toBeDefined();
    await wrapper.get(confirm).trigger('click');
    expect(wrapper.get(submit).attributes('disabled')).toBeUndefined();
  });

  it.each(['empty', 'unchanged', 'explicit'])('keeps the %s case free of prompts', async mode => {
    const { context, finish, store } = await startCheck();
    if (mode !== 'empty') await wrapper.get('textarea').setValue('draft');
    if (mode === 'explicit') await context.setContext(site, true);
    await finish(mode === 'unchanged' ? [east, west] : [west]);
    if (mode === 'empty') await wrapper.get('textarea').setValue('draft');
    expect(wrapper.find(confirm).exists()).toBe(false);
    await wrapper.get('form').trigger('submit');
    const expected = mode === 'empty' ? west : mode === 'explicit' ? site : east;
    expect(store.conceal).toHaveBeenCalledWith(expect.objectContaining({ share_domain: expected }));
  });
});
