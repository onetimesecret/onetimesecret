// src/tests/apps/admin/DomainConfigsSection.spec.ts

import { flushPromises, mount, VueWrapper } from '@vue/test-utils';
import { AxiosError } from 'axios';
import { createPinia, setActivePinia } from 'pinia';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

/** Build a real AxiosError so the shared classifier extracts `data.error`. */
function axiosError(status: number, data: unknown, message = 'Request failed'): AxiosError {
  const err = new AxiosError(message);
  err.response = { status, data, statusText: '', headers: {}, config: {} as never };
  return err;
}

const mockApi = {
  get: vi.fn(),
  post: vi.fn(),
  put: vi.fn(),
  delete: vi.fn(),
};
vi.mock('@/shared/composables/useApi', () => ({ useApi: () => mockApi }));

const showMock = vi.fn();
vi.mock('@/shared/stores/notificationsStore', () => ({
  useNotificationsStore: () => ({ show: showMock }),
}));

// Deterministic, bootstrap-free date rendering.
vi.mock('@/utils/format', () => ({
  formatDisplayDateTime: (d: Date) => `DT:${d.toISOString()}`,
}));

vi.mock('@/shared/components/icons/OIcon.vue', () => ({
  default: {
    name: 'OIcon',
    template: '<span class="o-icon" :data-name="name" />',
    props: ['collection', 'name', 'class', 'size', 'aria-label'],
  },
}));

// Render the confirm dialog synchronously in jsdom (same shim the kit test uses).
vi.mock('@headlessui/vue', () => ({
  Dialog: {
    name: 'Dialog',
    template: '<div role="dialog" @close="$emit(\'close\')"><slot /></div>',
    props: ['class'],
    emits: ['close'],
  },
  DialogPanel: {
    name: 'DialogPanel',
    template: '<div class="dialog-panel" :data-testid="$attrs[\'data-testid\']"><slot /></div>',
    props: ['class'],
  },
  DialogTitle: { name: 'DialogTitle', template: '<h3><slot /></h3>', props: ['as', 'class'] },
  TransitionRoot: {
    name: 'TransitionRoot',
    template: '<div v-if="show"><slot /></div>',
    props: ['as', 'show'],
  },
  TransitionChild: { name: 'TransitionChild', template: '<div><slot /></div>', props: ['as'] },
}));

import DomainConfigsSection from '@/apps/admin/components/domains/DomainConfigsSection.vue';
import {
  __resetColonelElevationState,
  useColonelElevation,
} from '@/apps/admin/composables/useColonelElevation';
import { useAdminDomains } from '@/apps/admin/stores/useAdminDomains';
import { startElevated } from '@tests/apps/admin/support/elevation';
import { createTestI18n } from '@tests/setup';

const i18n = createTestI18n();

const EXTID = 'cd_abc123';
const CONFIGS_URL = `/api/colonel/domains/${EXTID}/configs`;

/**
 * The composed token the server requires for the per-config verbs (#4326):
 * "<display_domain>:<kind>". The URL carries the extid and the kind, so the
 * hostname is the half a scraped-URL replay does not have. `ensure` is un-gated.
 */
function confirmHeadersFor(kind: string) {
  return { headers: { 'X-OTS-Confirm': encodeURIComponent(`secrets.example.com:${kind}`) } };
}

const ALL_KINDS = ['signin', 'signup', 'homepage', 'api', 'incoming', 'sso', 'mailer'] as const;

function envelopeRecord() {
  return { domain_id: 'cd1', extid: EXTID, display_domain: 'secrets.example.com' };
}

function signinConfig(overrides: Record<string, unknown> = {}) {
  return {
    domain_id: 'cd1',
    enabled: true,
    signin_enabled: true,
    email_auth_enabled: false,
    sso_enabled: false,
    restrict_to: null,
    related_origins: [],
    created: 1700000000,
    updated: 1700003600,
    ...overrides,
  };
}

function homepageConfig() {
  return {
    domain_id: 'cd1',
    enabled: false,
    secrets_mode: 'create',
    disabled_homepage_variant: null,
    created: 1700000000,
    updated: null,
  };
}

function incomingConfig() {
  return {
    domain_id: 'cd1',
    enabled: true,
    ready: false,
    recipients: [{ email: 'security-team@example.com', name: 'Sec' }],
    created: 1700000000,
    updated: null,
  };
}

function ssoConfig() {
  return {
    domain_id: 'cd1',
    enabled: true,
    provider_type: 'oidc',
    display_name: 'Corp SSO',
    issuer: 'https://id.example.com',
    tenant_id: null,
    has_client_id: true,
    has_client_secret: true,
    allowed_domains: ['example.com'],
    enforce_sso_only: false,
    grant_org_scope: false,
    require_verified_email_domain: false,
    created: 1700000000,
    updated: null,
  };
}

/**
 * Default fixture: signin/homepage/incoming/sso exist (in enabled, disabled,
 * enabled-not-ready and view-only flavors), signup/api/mailer are MISSING —
 * so the ensure button shows and both badge families render.
 */
function configsPayload() {
  return {
    shrimp: '',
    record: envelopeRecord(),
    details: {
      configs: {
        signin: { exists: true, config: signinConfig() },
        signup: { exists: false, config: null },
        homepage: { exists: true, config: homepageConfig() },
        api: { exists: false, config: null },
        incoming: { exists: true, config: incomingConfig() },
        sso: { exists: true, config: ssoConfig() },
        mailer: { exists: false, config: null },
      },
    },
  };
}

/** Every materializable kind present — the ensure button must not render. */
function completePayload() {
  const payload = configsPayload();
  payload.details.configs.signup = {
    exists: true,
    config: {
      domain_id: 'cd1',
      enabled: false,
      signup_enabled: false,
      autoverify: false,
      validation_strategy: 'passthrough',
      allowed_signup_domains: [],
      created: 1700000000,
      updated: null,
    },
  } as never;
  payload.details.configs.api = {
    exists: true,
    config: { domain_id: 'cd1', enabled: false, created: 1700000000, updated: null },
  } as never;
  return payload;
}

function ensureAck(dry_run: boolean) {
  return {
    shrimp: '',
    record: envelopeRecord(),
    details: {
      dry_run,
      created: ['signup', 'api'],
      existing: ['signin', 'homepage', 'incoming'],
      skipped: [
        { kind: 'sso', reason: 'requires_credentials' },
        { kind: 'mailer', reason: 'requires_credentials' },
      ],
    },
  };
}

function upsertAck(kind = 'signin', outcome = 'updated') {
  return {
    shrimp: '',
    record: envelopeRecord(),
    details: { kind, outcome, config: signinConfig() },
  };
}

function deleteAck(kind = 'sso') {
  return {
    shrimp: '',
    record: envelopeRecord(),
    details: { kind, deleted: true },
  };
}

const dialogInput = (w: VueWrapper) => w.find('#admin-confirm-input');
const dialogSubmit = (w: VueWrapper) => w.find('[data-testid="admin-confirm-submit"]');

describe('DomainConfigsSection', () => {
  let wrapper: VueWrapper;
  let pinia: ReturnType<typeof createPinia>;

  const mountSection = () =>
    mount(DomainConfigsSection, {
      props: { extid: EXTID, displayDomain: 'secrets.example.com' },
      global: { plugins: [pinia, i18n] },
    });

  beforeEach(() => {
    pinia = createPinia();
    setActivePinia(pinia);
    vi.clearAllMocks();
    // A live step-up window: these examples are about the dialogs, which a
    // tier-1 opener only shows once elevated (see support/elevation.ts).
    startElevated();
    mockApi.get.mockResolvedValue({ data: configsPayload() });
  });
  afterEach(() => wrapper?.unmount());

  describe('load + rows', () => {
    it('fetches the configs subresource and renders all seven rows in order', async () => {
      wrapper = mountSection();
      await flushPromises();

      expect(mockApi.get).toHaveBeenCalledWith(CONFIGS_URL);
      const rowIds = wrapper
        .findAll('[data-testid^="config-row-"]')
        .map((row) => row.attributes('data-testid'));
      expect(rowIds).toEqual(ALL_KINDS.map((kind) => `config-row-${kind}`));
    });

    it('badges each row by its honest state, including enabled-not-ready', async () => {
      wrapper = mountSection();
      await flushPromises();

      expect(wrapper.find('[data-testid="config-status-signin"]').text()).toBe(
        'web.admin.domains.configs.status.enabled'
      );
      expect(wrapper.find('[data-testid="config-status-homepage"]').text()).toBe(
        'web.admin.domains.configs.status.disabled'
      );
      // incoming is enabled but has no ready recipients configuration.
      expect(wrapper.find('[data-testid="config-status-incoming"]').text()).toBe(
        'web.admin.domains.configs.status.enabledNotReady'
      );
    });

    it('shows the missing badge + absent-record note on missing rows', async () => {
      wrapper = mountSection();
      await flushPromises();

      for (const kind of ['signup', 'api', 'mailer'] as const) {
        expect(wrapper.find(`[data-testid="config-status-${kind}"]`).text()).toBe(
          'web.admin.domains.configs.status.missing'
        );
        expect(wrapper.find(`[data-testid="config-missing-note-${kind}"]`).text()).toBe(
          `web.admin.domains.configs.missingNotes.${kind}`
        );
        // Nothing to delete or expand on a missing record.
        expect(wrapper.find(`[data-testid="config-delete-${kind}"]`).exists()).toBe(false);
        expect(wrapper.find(`[data-testid="config-toggle-${kind}"]`).exists()).toBe(false);
      }
      // The upsert creates the record, so the button reads "Create".
      expect(wrapper.find('[data-testid="config-edit-signup"]').text()).toBe(
        'web.admin.domains.configs.edit.createButton'
      );
    });

    it('expands an existing row into the field grid', async () => {
      wrapper = mountSection();
      await flushPromises();

      expect(wrapper.find('[data-testid="config-fields-signin"]').exists()).toBe(false);
      await wrapper.find('[data-testid="config-toggle-signin"]').trigger('click');

      const grid = wrapper.find('[data-testid="config-fields-signin"]');
      expect(grid.exists()).toBe(true);
      expect(wrapper.find('[data-testid="config-field-signin-signin_enabled"]').text()).toContain(
        'web.admin.domains.detail.yes'
      );
      expect(wrapper.find('[data-testid="config-field-signin-restrict_to"]').text()).toContain(
        'web.admin.domains.detail.none'
      );
    });

    it('reads a blank OIDC token endpoint auth method as automatic, a set one verbatim', async () => {
      // The serializer sends null for the gem default; the fixture omits the
      // key entirely (an API that predates it), which must read the same way.
      mockApi.get.mockResolvedValue({ data: configsPayload() });
      wrapper = mountSection();
      await flushPromises();
      await wrapper.find('[data-testid="config-toggle-sso"]').trigger('click');

      expect(
        wrapper.find('[data-testid="config-field-sso-token_endpoint_auth_method"]').text()
      ).toContain('web.admin.domains.configs.values.token_endpoint_auth_method_automatic');
      wrapper.unmount();

      const payload = configsPayload();
      payload.details.configs.sso = {
        exists: true,
        config: { ...ssoConfig(), token_endpoint_auth_method: 'client_secret_post' },
      } as never;
      mockApi.get.mockResolvedValue({ data: payload });
      wrapper = mountSection();
      await flushPromises();
      await wrapper.find('[data-testid="config-toggle-sso"]').trigger('click');

      expect(
        wrapper.find('[data-testid="config-field-sso-token_endpoint_auth_method"]').text()
      ).toContain('client_secret_post');
    });

    it('drops the token endpoint auth method row for a non-oidc sso record', async () => {
      const payload = configsPayload();
      payload.details.configs.sso = {
        exists: true,
        config: {
          ...ssoConfig(),
          provider_type: 'entra_id',
          issuer: null,
          tenant_id: '12345678-1234-1234-1234-123456789abc',
          token_endpoint_auth_method: null,
        },
      } as never;
      mockApi.get.mockResolvedValue({ data: payload });
      wrapper = mountSection();
      await flushPromises();
      await wrapper.find('[data-testid="config-toggle-sso"]').trigger('click');

      expect(wrapper.find('[data-testid="config-fields-sso"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="config-field-sso-tenant_id"]').text()).toContain(
        '12345678-1234-1234-1234-123456789abc'
      );
      expect(
        wrapper.find('[data-testid="config-field-sso-token_endpoint_auth_method"]').exists()
      ).toBe(false);
    });

    it('renders the error state and retries on a network failure', async () => {
      mockApi.get.mockRejectedValue(new Error('Network Error'));
      wrapper = mountSection();
      await flushPromises();

      expect(wrapper.find('[data-testid="configs-error"]').exists()).toBe(true);

      mockApi.get.mockResolvedValue({ data: configsPayload() });
      await wrapper.find('[data-testid="configs-retry"]').trigger('click');
      await flushPromises();
      expect(wrapper.find('[data-testid="config-row-signin"]').exists()).toBe(true);
    });

    it('degrades honestly when the 2xx payload fails the contract', async () => {
      mockApi.get.mockResolvedValue({ data: { shrimp: '', record: {}, details: {} } });
      wrapper = mountSection();
      await flushPromises();

      expect(wrapper.find('[data-testid="configs-degraded"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="configs-error"]').exists()).toBe(false);
    });
  });

  describe('sso/mailer are view/delete only', () => {
    it('offers no edit button and shows the workspace-managed note', async () => {
      wrapper = mountSection();
      await flushPromises();

      expect(wrapper.find('[data-testid="config-edit-sso"]').exists()).toBe(false);
      expect(wrapper.find('[data-testid="config-edit-mailer"]').exists()).toBe(false);
      expect(wrapper.find('[data-testid="config-not-editable-sso"]').text()).toBe(
        'web.admin.domains.configs.notEditable'
      );
      // The existing sso record IS deletable.
      expect(wrapper.find('[data-testid="config-delete-sso"]').exists()).toBe(true);
    });
  });

  describe('ensure (dry-run preview → plain confirm apply)', () => {
    it('previews with dry_run=true, applies with dry_run=false, and refetches', async () => {
      mockApi.post.mockImplementation((_url: string, body: { dry_run: boolean }) =>
        Promise.resolve({ data: ensureAck(body.dry_run) })
      );
      wrapper = mountSection();
      await flushPromises();
      expect(mockApi.get).toHaveBeenCalledTimes(1);

      await wrapper.find('[data-testid="config-ensure"]').trigger('click');
      await flushPromises();

      expect(mockApi.post).toHaveBeenCalledWith(`${CONFIGS_URL}/ensure`, { dry_run: true });
      // Default variant: no typed token, confirm is enabled immediately.
      expect(dialogSubmit(wrapper).attributes('disabled')).toBeUndefined();
      expect(dialogInput(wrapper).exists()).toBe(false);

      await wrapper.find('form').trigger('submit');
      await flushPromises();

      expect(mockApi.post).toHaveBeenCalledWith(`${CONFIGS_URL}/ensure`, { dry_run: false });
      expect(showMock).toHaveBeenCalledWith('web.admin.domains.configs.ensure.success', 'success');
      expect(mockApi.get).toHaveBeenCalledTimes(2);
    });

    it('hides the ensure button when nothing is missing', async () => {
      mockApi.get.mockResolvedValue({ data: completePayload() });
      wrapper = mountSection();
      await flushPromises();

      expect(wrapper.find('[data-testid="config-ensure"]').exists()).toBe(false);
    });

    it('treats exists:true with a null config as missing for rows AND the button', async () => {
      // The one recordPresent() predicate drives both surfaces, so an entry
      // the server flags as existing but whose config failed to hydrate still
      // reads as missing everywhere.
      const payload = completePayload();
      payload.details.configs.signup = { exists: true, config: null } as never;
      mockApi.get.mockResolvedValue({ data: payload });
      wrapper = mountSection();
      await flushPromises();

      expect(wrapper.find('[data-testid="config-status-signup"]').text()).toBe(
        'web.admin.domains.configs.status.missing'
      );
      expect(wrapper.find('[data-testid="config-ensure"]').exists()).toBe(true);
    });

    it('counts a kind whose KEY is absent from a populated map as missing', async () => {
      // The map schema requires all seven keys today, so this state can only
      // arise from contract drift (e.g. the KINDS constant gains an entry
      // before the server ships it). Bypass the HTTP layer and stub the store
      // verb to hand the component a populated map with `signup` deleted
      // outright — the row must read MISSING and the ensure entry point must
      // stay reachable, not be silently skipped (or crash the section).
      const store = useAdminDomains();
      const payload = completePayload();
      const configs = payload.details.configs as Record<string, unknown>;
      delete configs.signup;
      vi.spyOn(store, 'fetchConfigs').mockResolvedValue({ configs } as never);
      wrapper = mountSection();
      await flushPromises();

      expect(wrapper.find('[data-testid="config-status-signup"]').text()).toBe(
        'web.admin.domains.configs.status.missing'
      );
      expect(wrapper.find('[data-testid="config-ensure"]').exists()).toBe(true);
    });

    it('fails the apply inside the dialog when the ack fails the contract', async () => {
      // The apply ack is load-bearing: it is the only proof dry_run was
      // actually applied. A null ack (2xx that failed Zod) must land as an
      // error IN the dialog — never a success toast for an unverified run.
      mockApi.post.mockImplementation((_url: string, body: { dry_run: boolean }) =>
        body.dry_run
          ? Promise.resolve({ data: ensureAck(true) })
          : Promise.resolve({
              data: { shrimp: '', record: envelopeRecord(), details: { bogus: true } },
            })
      );
      wrapper = mountSection();
      await flushPromises();

      await wrapper.find('[data-testid="config-ensure"]').trigger('click');
      await flushPromises();
      await wrapper.find('form').trigger('submit');
      await flushPromises();

      expect(wrapper.find('[data-testid="admin-confirm-dialog"]').text()).toContain(
        'web.admin.domains.configs.degraded'
      );
      expect(showMock).not.toHaveBeenCalled();
      expect(mockApi.get).toHaveBeenCalledTimes(1);
    });

    it('surfaces a degraded preview under the button instead of a dead dialog', async () => {
      // 2xx whose payload fails the Zod contract → the store resolves null;
      // the preview must throw into the button-level error, not silently no-op.
      mockApi.post.mockResolvedValue({ data: { shrimp: '', record: {}, details: {} } });
      wrapper = mountSection();
      await flushPromises();

      await wrapper.find('[data-testid="config-ensure"]').trigger('click');
      await flushPromises();

      expect(wrapper.find('[data-testid="config-ensure-error"]').text()).toBe(
        'web.admin.domains.configs.degraded'
      );
      expect(wrapper.find('[data-testid="admin-confirm-dialog"]').exists()).toBe(false);
      expect(showMock).not.toHaveBeenCalled();
    });

    it('skips the dialog and resyncs when the preview finds nothing missing', async () => {
      // Race: another operator materialized the records between our load and
      // the preview. No confirm dialog — info toast + refetch instead.
      const ack = ensureAck(true);
      ack.details.created = [];
      ack.details.existing = ['signin', 'signup', 'homepage', 'api', 'incoming'];
      mockApi.post.mockResolvedValue({ data: ack });
      wrapper = mountSection();
      await flushPromises();
      expect(mockApi.get).toHaveBeenCalledTimes(1);

      await wrapper.find('[data-testid="config-ensure"]').trigger('click');
      await flushPromises();

      expect(wrapper.find('[data-testid="admin-confirm-dialog"]').exists()).toBe(false);
      expect(showMock).toHaveBeenCalledWith(
        'web.admin.domains.configs.ensure.nothingMissing',
        'info'
      );
      expect(mockApi.get).toHaveBeenCalledTimes(2);
      // Only the dry-run preview ran — never an apply.
      expect(mockApi.post).toHaveBeenCalledTimes(1);
      expect(mockApi.post).toHaveBeenCalledWith(`${CONFIGS_URL}/ensure`, { dry_run: true });
    });

    it('keeps an apply failure inside the dialog and does not toast', async () => {
      mockApi.post.mockImplementation((_url: string, body: { dry_run: boolean }) =>
        body.dry_run
          ? Promise.resolve({ data: ensureAck(true) })
          : Promise.reject(axiosError(422, { error: 'Domain not found' }))
      );
      wrapper = mountSection();
      await flushPromises();

      await wrapper.find('[data-testid="config-ensure"]').trigger('click');
      await flushPromises();
      await wrapper.find('form').trigger('submit');
      await flushPromises();

      expect(wrapper.find('[data-testid="admin-confirm-dialog"]').text()).toContain(
        'Domain not found'
      );
      expect(showMock).not.toHaveBeenCalled();
      expect(mockApi.get).toHaveBeenCalledTimes(1);
    });
  });

  describe('edit modal (parent-owned upsert)', () => {
    it('prefills from the record and PUTs ONLY the changed fields on edit', async () => {
      mockApi.put.mockResolvedValue({ data: upsertAck() });
      wrapper = mountSection();
      await flushPromises();

      await wrapper.find('[data-testid="config-edit-signin"]').trigger('click');
      await flushPromises();

      const modal = wrapper.find('[data-testid="config-edit-modal"]');
      expect(modal.exists()).toBe(true);
      // Prefilled from the current serialized config.
      expect(
        (wrapper.find('[data-testid="config-field-enabled"]').element as HTMLInputElement).checked
      ).toBe(true);
      expect(
        (
          wrapper.find('[data-testid="config-field-email_auth_enabled"]')
            .element as HTMLInputElement
        ).checked
      ).toBe(false);

      await wrapper.find('[data-testid="config-field-email_auth_enabled"]').setValue(true);
      await wrapper.find('[data-testid="config-edit-submit"]').trigger('click');
      await flushPromises();

      // Audit fidelity: only the diff ships, so the server's `changed:[...]`
      // audit detail lists real changes.
      expect(mockApi.put).toHaveBeenCalledWith(
        `${CONFIGS_URL}/signin`,
        { email_auth_enabled: true },
        confirmHeadersFor('signin')
      );
      expect(showMock).toHaveBeenCalledWith('web.admin.domains.configs.edit.success', 'success');
      expect(mockApi.get).toHaveBeenCalledTimes(2);
      expect(wrapper.find('[data-testid="config-edit-modal"]').exists()).toBe(false);
    });

    it('disables submit while nothing has changed on an existing record', async () => {
      wrapper = mountSection();
      await flushPromises();

      await wrapper.find('[data-testid="config-edit-signin"]').trigger('click');
      await flushPromises();

      const submit = wrapper.find('[data-testid="config-edit-submit"]');
      expect(submit.attributes('disabled')).toBeDefined();

      await wrapper.find('[data-testid="config-field-email_auth_enabled"]').setValue(true);
      expect(submit.attributes('disabled')).toBeUndefined();

      // Reverting the change re-disables — the payload would be empty again.
      await wrapper.find('[data-testid="config-field-email_auth_enabled"]').setValue(false);
      expect(submit.attributes('disabled')).toBeDefined();
      expect(mockApi.put).not.toHaveBeenCalled();
    });

    it('PUTs the full writable set when creating a missing record', async () => {
      mockApi.put.mockResolvedValue({ data: upsertAck('signup', 'created') });
      wrapper = mountSection();
      await flushPromises();

      // signup is MISSING in the default fixture — the button reads "Create".
      await wrapper.find('[data-testid="config-edit-signup"]').trigger('click');
      await flushPromises();
      await wrapper.find('[data-testid="config-edit-submit"]').trigger('click');
      await flushPromises();

      expect(mockApi.put).toHaveBeenCalledWith(
        `${CONFIGS_URL}/signup`,
        {
          enabled: false,
          signup_enabled: false,
          autoverify: false,
          validation_strategy: 'passthrough',
          allowed_signup_domains: [],
          allow_base_domain: false,
        },
        confirmHeadersFor('signup')
      );
    });

    it('falls back to passthrough when a legacy record hydrates a null strategy', async () => {
      // Nil-tolerant repair path: the nullable schema lets the record through,
      // the prefill shows a valid choice, and submitting counts the repair as
      // a change (null -> 'passthrough').
      const payload = completePayload();
      (
        payload.details.configs.signup.config as unknown as Record<string, unknown>
      ).validation_strategy = null;
      mockApi.get.mockResolvedValue({ data: payload });
      mockApi.put.mockResolvedValue({ data: upsertAck('signup', 'updated') });
      wrapper = mountSection();
      await flushPromises();

      // The row rendered (no panel-wide degrade) and is editable.
      expect(wrapper.find('[data-testid="configs-degraded"]').exists()).toBe(false);
      await wrapper.find('[data-testid="config-edit-signup"]').trigger('click');
      await flushPromises();

      const select = wrapper.find('[data-testid="config-field-validation_strategy"]');
      expect((select.element as HTMLSelectElement).value).toBe('passthrough');

      await wrapper.find('[data-testid="config-edit-submit"]').trigger('click');
      await flushPromises();
      expect(mockApi.put).toHaveBeenCalledWith(
        `${CONFIGS_URL}/signup`,
        { validation_strategy: 'passthrough' },
        confirmHeadersFor('signup')
      );
    });

    it('still succeeds on an upsert ack that fails the contract, but warns', async () => {
      // Same policy as delete: the PUT landed (a failure would reject), so
      // the modal closes and toasts — with a devtools warning for the Zod
      // regression on the echoed state.
      const warnSpy = vi.spyOn(console, 'warn').mockImplementation(() => {});
      mockApi.put.mockResolvedValue({
        data: { shrimp: '', record: envelopeRecord(), details: { bogus: true } },
      });
      wrapper = mountSection();
      await flushPromises();

      await wrapper.find('[data-testid="config-edit-signin"]').trigger('click');
      await flushPromises();
      await wrapper.find('[data-testid="config-field-email_auth_enabled"]').setValue(true);
      await wrapper.find('[data-testid="config-edit-submit"]').trigger('click');
      await flushPromises();

      expect(showMock).toHaveBeenCalledWith('web.admin.domains.configs.edit.success', 'success');
      expect(warnSpy).toHaveBeenCalledWith(
        expect.stringContaining('upsert ack failed schema validation')
      );
      expect(wrapper.find('[data-testid="config-edit-modal"]').exists()).toBe(false);
      warnSpy.mockRestore();
    });

    it('keeps a 4xx failure inside the modal and does not toast or refetch', async () => {
      mockApi.put.mockRejectedValue(axiosError(422, { error: 'not one of the allowed values' }));
      wrapper = mountSection();
      await flushPromises();

      await wrapper.find('[data-testid="config-edit-signin"]').trigger('click');
      await flushPromises();
      await wrapper.find('[data-testid="config-field-email_auth_enabled"]').setValue(true);
      await wrapper.find('[data-testid="config-edit-submit"]').trigger('click');
      await flushPromises();

      const modal = wrapper.find('[data-testid="config-edit-modal"]');
      expect(modal.exists()).toBe(true);
      expect(modal.text()).toContain('not one of the allowed values');
      expect(showMock).not.toHaveBeenCalled();
      expect(mockApi.get).toHaveBeenCalledTimes(1);
    });
  });

  describe('edit modal: a 422 the server attached to a field (#4421)', () => {
    // The body UpsertDomainConfig answers when related_origins names another
    // organization's custom domain. `error` arrives already localized: the
    // server resolves `error_key` through the en (or request) locale.
    const FOREIGN_ORIGIN_422 = {
      error:
        'These origins belong to another organization and cannot be added: https://vault.rival.example',
      field: 'related_origins',
      error_key: 'api.domains.errors.related_origins_foreign_organization',
    };

    async function submitRelatedOrigins(value: string) {
      wrapper = mountSection();
      await flushPromises();
      await wrapper.find('[data-testid="config-edit-signin"]').trigger('click');
      await flushPromises();
      await wrapper.find('[data-testid="config-field-related_origins"]').setValue(value);
      await wrapper.find('[data-testid="config-edit-submit"]').trigger('click');
      await flushPromises();
      return wrapper.find('[data-testid="config-edit-modal"]');
    }

    it('shows the message against related_origins, not in the general alert', async () => {
      mockApi.put.mockRejectedValue(axiosError(422, FOREIGN_ORIGIN_422));

      const modal = await submitRelatedOrigins('https://vault.rival.example');

      const fieldError = modal.find('[data-testid="config-field-error-related_origins"]');
      expect(fieldError.exists()).toBe(true);
      expect(fieldError.text()).toBe(FOREIGN_ORIGIN_422.error);
      expect(fieldError.attributes('role')).toBe('alert');
      // Exactly one alert, and it is the field's: nothing generic, nothing doubled.
      expect(modal.findAll('[role="alert"]')).toHaveLength(1);
      // The refusal stays in the modal: no toast, no refetch, modal still open.
      expect(showMock).not.toHaveBeenCalled();
      expect(mockApi.get).toHaveBeenCalledTimes(1);
    });

    it('marks the field invalid and ties the message to it for assistive tech', async () => {
      mockApi.put.mockRejectedValue(axiosError(422, FOREIGN_ORIGIN_422));

      const modal = await submitRelatedOrigins('https://vault.rival.example');

      const field = modal.find('[data-testid="config-field-related_origins"]');
      const fieldError = modal.find('[data-testid="config-field-error-related_origins"]');
      expect(field.attributes('aria-invalid')).toBe('true');
      expect(field.attributes('aria-describedby')?.split(' ')).toContain(
        fieldError.attributes('id')
      );
      // The other fields are untouched.
      expect(
        modal.find('[data-testid="config-field-email_auth_enabled"]').attributes('aria-invalid')
      ).toBeUndefined();
    });

    it('moves focus to the refused field', async () => {
      mockApi.put.mockRejectedValue(axiosError(422, FOREIGN_ORIGIN_422));
      wrapper = mount(DomainConfigsSection, {
        props: { extid: EXTID, displayDomain: 'secrets.example.com' },
        global: { plugins: [pinia, i18n] },
        attachTo: document.body,
      });
      await flushPromises();
      await wrapper.find('[data-testid="config-edit-signin"]').trigger('click');
      await flushPromises();
      await wrapper
        .find('[data-testid="config-field-related_origins"]')
        .setValue('https://vault.rival.example');
      await wrapper.find('[data-testid="config-edit-submit"]').trigger('click');
      await flushPromises();

      expect(document.activeElement).toBe(
        wrapper.find('[data-testid="config-field-related_origins"]').element
      );
    });

    it('clears the field error when the next attempt succeeds', async () => {
      mockApi.put.mockRejectedValueOnce(axiosError(422, FOREIGN_ORIGIN_422));
      mockApi.put.mockResolvedValueOnce({ data: upsertAck() });

      const modal = await submitRelatedOrigins('https://vault.rival.example');
      expect(modal.find('[data-testid="config-field-error-related_origins"]').exists()).toBe(true);

      await wrapper
        .find('[data-testid="config-field-related_origins"]')
        .setValue('https://vault.acme.example');
      await wrapper.find('[data-testid="config-edit-submit"]').trigger('click');
      await flushPromises();

      expect(wrapper.find('[data-testid="config-edit-modal"]').exists()).toBe(false);
      expect(showMock).toHaveBeenCalledTimes(1);
    });

    it('falls back to the general alert for a field the modal does not render', async () => {
      mockApi.put.mockRejectedValue(
        axiosError(422, { error: 'Unknown config kind', field: 'kind' })
      );

      const modal = await submitRelatedOrigins('https://vault.acme.example');

      expect(modal.findAll('[role="alert"]')).toHaveLength(1);
      expect(modal.find('[role="alert"]').text()).toBe('Unknown config kind');
      expect(modal.find('[data-testid^="config-field-error-"]').exists()).toBe(false);
    });

    it('tells the operator that related_origins takes origins, not bare domains', async () => {
      wrapper = mountSection();
      await flushPromises();
      await wrapper.find('[data-testid="config-edit-signin"]').trigger('click');
      await flushPromises();

      // Pass-through i18n renders the key (ADR-014).
      const hintId = wrapper
        .find('[data-testid="config-field-related_origins"]')
        .attributes('aria-describedby');
      expect(wrapper.find(`#${hintId}`).text()).toBe('web.admin.domains.configs.edit.originsHint');
    });
  });

  /**
   * Ensure's preview and delete's step-up prompt both end in the ONE shared
   * action dialog. Two openers in flight at once would convert the dialog the
   * first opened into the second's action under the operator (preview pending,
   * Delete clicked, prompt completed, then "ensure" becomes "delete"). One
   * opener at a time; the buttons that start one are held meanwhile.
   */
  describe('one opener of the shared dialog at a time', () => {
    function deferred<T>() {
      let resolve!: (value: T) => void;
      const promise = new Promise<T>((res) => {
        resolve = res;
      });
      return { promise, resolve };
    }

    const ensureButton = () => wrapper.find('[data-testid="config-ensure"]');
    const deleteButton = (kind = 'sso') => wrapper.find(`[data-testid="config-delete-${kind}"]`);
    const dialog = () => wrapper.find('[data-testid="admin-confirm-dialog"]');

    // No live window: the delete opener goes through the prompt, which is
    // what gives it an await to be interrupted in.
    const unelevated = () => __resetColonelElevationState({ statusRead: true });

    it('holds Delete while the ensure preview is in flight, then opens the ensure dialog', async () => {
      unelevated();
      const preview = deferred<{ data: unknown }>();
      mockApi.post.mockReturnValueOnce(preview.promise);
      wrapper = mountSection();
      await flushPromises();
      const elevation = useColonelElevation();

      await ensureButton().trigger('click');
      await flushPromises();
      expect(mockApi.post).toHaveBeenCalledTimes(1);
      expect(deleteButton().attributes('disabled')).toBeDefined();

      // A disabled button swallows the click; the opener is never entered.
      await deleteButton().trigger('click');
      await flushPromises();
      expect(elevation.promptOpen.value).toBe(false);
      // And the opener itself refuses while the hold is up (the row's emit,
      // past the disabled attribute): no prompt for a dead-on-arrival delete.
      wrapper.findComponent({ name: 'DomainConfigRow' }).vm.$emit('delete');
      await flushPromises();
      expect(elevation.promptOpen.value).toBe(false);

      preview.resolve({ data: ensureAck(true) });
      await flushPromises();

      expect(dialog().exists()).toBe(true);
      expect(dialog().text()).toContain('web.admin.domains.configs.ensure.confirmTitle');
      expect(dialogInput(wrapper).exists()).toBe(false);
      expect(elevation.promptOpen.value).toBe(false);
      // Released once the opener finished.
      expect(deleteButton().attributes('disabled')).toBeUndefined();
    });

    it('holds Ensure while the delete prompt is open, then opens the delete dialog', async () => {
      unelevated();
      wrapper = mountSection();
      await flushPromises();
      const elevation = useColonelElevation();

      await deleteButton('sso').trigger('click');
      await flushPromises();
      expect(elevation.promptOpen.value).toBe(true);
      expect(ensureButton().attributes('disabled')).toBeDefined();
      // Other rows' Delete buttons are held too.
      expect(deleteButton('signin').attributes('disabled')).toBeDefined();

      await ensureButton().trigger('click');
      await flushPromises();
      expect(mockApi.post).not.toHaveBeenCalled();
      // The opener itself refuses while the hold is up (the header's emit,
      // past the disabled attribute): no preview request.
      wrapper.findComponent({ name: 'DomainConfigsHeader' }).vm.$emit('ensure');
      await flushPromises();
      expect(mockApi.post).not.toHaveBeenCalled();

      elevation.resolvePrompt(true);
      await flushPromises();

      expect(dialog().exists()).toBe(true);
      expect(dialog().text()).toContain('web.admin.domains.configs.delete.confirmTitle');
      expect(dialogInput(wrapper).exists()).toBe(true);
      expect(mockApi.post).not.toHaveBeenCalled();
      expect(ensureButton().attributes('disabled')).toBeUndefined();
    });

    it('releases the hold when the operator cancels the delete prompt, opening nothing', async () => {
      unelevated();
      wrapper = mountSection();
      await flushPromises();
      const elevation = useColonelElevation();

      await deleteButton('sso').trigger('click');
      await flushPromises();
      elevation.resolvePrompt(false);
      await flushPromises();

      expect(dialog().exists()).toBe(false);
      expect(ensureButton().attributes('disabled')).toBeUndefined();
      expect(deleteButton('sso').attributes('disabled')).toBeUndefined();
    });

    it('releases the hold when the preview fails, opening nothing', async () => {
      unelevated();
      mockApi.post.mockRejectedValueOnce(axiosError(500, { error: 'boom' }));
      wrapper = mountSection();
      await flushPromises();

      await ensureButton().trigger('click');
      await flushPromises();

      expect(dialog().exists()).toBe(false);
      expect(wrapper.find('[data-testid="config-ensure-error"]').exists()).toBe(true);
      expect(deleteButton('sso').attributes('disabled')).toBeUndefined();
    });

    it.each([false, true])(
      'drops a pending delete after the domain changes (returns to original: %s)',
      async (returnToOriginal) => {
        unelevated();
        wrapper = mountSection();
        await flushPromises();
        await deleteButton().trigger('click');
        await flushPromises();
        expect(useColonelElevation().promptOpen.value).toBe(true);

        await wrapper.setProps({ extid: 'cd_other' });
        if (returnToOriginal) await wrapper.setProps({ extid: EXTID });
        useColonelElevation().resolvePrompt(true);
        await flushPromises();

        expect(dialog().exists()).toBe(false);
        expect(deleteButton().attributes('disabled')).toBeUndefined();
        expect(mockApi.delete).not.toHaveBeenCalled();
      }
    );

    it('rechecks the dialog guard when elevation finishes', async () => {
      unelevated();
      wrapper = mountSection();
      await flushPromises();
      await deleteButton('sso').trigger('click');
      await flushPromises();

      wrapper.findComponent({ name: 'DomainConfigActionDialog' }).vm.$emit('update:open', true);
      await flushPromises();
      useColonelElevation().resolvePrompt(true);
      await flushPromises();

      expect(
        wrapper.findComponent({ name: 'DomainConfigActionDialog' }).props('action')
      ).toBeNull();
      expect(mockApi.delete).not.toHaveBeenCalled();
    });

    describe('an already-open dialog', () => {
      it('delete does not convert an open ensure dialog', async () => {
        unelevated();
        mockApi.post.mockResolvedValueOnce({ data: ensureAck(true) });
        wrapper = mountSection();
        await flushPromises();
        const elevation = useColonelElevation();

        await ensureButton().trigger('click');
        await flushPromises();
        expect(dialog().text()).toContain('web.admin.domains.configs.ensure.confirmTitle');

        // The row is clickable in this stubbed render, but canOpen refuses
        // before prompting because the ensure dialog is already open.
        await deleteButton('sso').trigger('click');
        await flushPromises();
        expect(elevation.promptOpen.value).toBe(false);

        expect(dialog().exists()).toBe(true);
        expect(dialog().text()).toContain('web.admin.domains.configs.ensure.confirmTitle');
        expect(dialog().text()).not.toContain('web.admin.domains.configs.delete.confirmTitle');
        expect(dialogInput(wrapper).exists()).toBe(false);
      });

      it('ensure does not convert an open delete dialog', async () => {
        startElevated();
        const preview = deferred<{ data: unknown }>();
        mockApi.post.mockReturnValueOnce(preview.promise);
        wrapper = mountSection();
        await flushPromises();

        await deleteButton('sso').trigger('click');
        await flushPromises();
        expect(dialog().text()).toContain('web.admin.domains.configs.delete.confirmTitle');

        await ensureButton().trigger('click');
        await flushPromises();
        expect(mockApi.post).not.toHaveBeenCalled();
        preview.resolve({ data: ensureAck(true) });
        await flushPromises();

        expect(dialog().text()).toContain('web.admin.domains.configs.delete.confirmTitle');
        expect(dialog().text()).not.toContain('web.admin.domains.configs.ensure.confirmTitle');
        expect(dialogInput(wrapper).exists()).toBe(true);
      });
    });
  });

  describe('delete (typed-confirm, token = the kind slug)', () => {
    it('gates the delete on the retyped kind, then DELETEs and refetches', async () => {
      mockApi.delete.mockResolvedValue({ data: deleteAck('sso') });
      wrapper = mountSection();
      await flushPromises();

      await wrapper.find('[data-testid="config-delete-sso"]').trigger('click');
      await flushPromises();

      expect(dialogSubmit(wrapper).attributes('disabled')).toBeDefined();
      await dialogInput(wrapper).setValue('sso');
      expect(dialogSubmit(wrapper).attributes('disabled')).toBeUndefined();

      await wrapper.find('form').trigger('submit');
      await flushPromises();

      expect(mockApi.delete).toHaveBeenCalledWith(`${CONFIGS_URL}/sso`, confirmHeadersFor('sso'));
      expect(showMock).toHaveBeenCalledWith('web.admin.domains.configs.delete.success', 'success');
      expect(mockApi.get).toHaveBeenCalledTimes(2);
    });

    it('still succeeds on a delete ack that fails the contract, but warns', async () => {
      // Unlike ensure-apply, the DELETE outcome is not ambiguous on a null
      // ack (a failed delete rejects), so the flow completes — but the Zod
      // regression must surface in devtools instead of passing silently.
      const warnSpy = vi.spyOn(console, 'warn').mockImplementation(() => {});
      mockApi.delete.mockResolvedValue({
        data: { shrimp: '', record: envelopeRecord(), details: { bogus: true } },
      });
      wrapper = mountSection();
      await flushPromises();

      await wrapper.find('[data-testid="config-delete-sso"]').trigger('click');
      await flushPromises();
      await dialogInput(wrapper).setValue('sso');
      await wrapper.find('form').trigger('submit');
      await flushPromises();

      expect(showMock).toHaveBeenCalledWith('web.admin.domains.configs.delete.success', 'success');
      expect(warnSpy).toHaveBeenCalledWith(
        expect.stringContaining('delete ack failed schema validation')
      );
      expect(mockApi.get).toHaveBeenCalledTimes(2);
      warnSpy.mockRestore();
    });

    it('keeps a delete failure inside the dialog', async () => {
      mockApi.delete.mockRejectedValue(axiosError(404, { error: 'Config not found' }));
      wrapper = mountSection();
      await flushPromises();

      await wrapper.find('[data-testid="config-delete-signin"]').trigger('click');
      await flushPromises();
      await dialogInput(wrapper).setValue('signin');
      await wrapper.find('form').trigger('submit');
      await flushPromises();

      expect(wrapper.find('[data-testid="admin-confirm-dialog"]').text()).toContain(
        'Config not found'
      );
      expect(showMock).not.toHaveBeenCalled();
    });
  });
});
