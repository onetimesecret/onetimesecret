// src/tests/apps/admin/AdminDomainToolbox.spec.ts

import { AxiosError } from 'axios';
import { createPinia, setActivePinia } from 'pinia';
import { flushPromises, mount, VueWrapper } from '@vue/test-utils';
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
  delete: vi.fn(),
};
vi.mock('@/shared/composables/useApi', () => ({ useApi: () => mockApi }));

const showMock = vi.fn();
vi.mock('@/shared/stores/notificationsStore', () => ({
  useNotificationsStore: () => ({ show: showMock }),
}));

vi.mock('@/utils/format', () => ({
  formatDisplayDateTime: (d: Date) => `DT:${d.toISOString?.() ?? d}`,
}));

vi.mock('@/shared/components/icons/OIcon.vue', () => ({
  default: {
    name: 'OIcon',
    template: '<span class="o-icon" :data-name="name" />',
    props: ['collection', 'name', 'class', 'size', 'aria-label'],
  },
}));

// Render the HeadlessUI dialog markup synchronously (mirrors AdminSessions.spec).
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

import AdminDomainToolbox from '@/apps/admin/views/AdminDomainToolbox.vue';
import { createTestI18n } from '@tests/setup';
import { startElevated } from '@tests/apps/admin/support/elevation';

const i18n = createTestI18n();

const ORPHAN_URL = '/api/colonel/domains/orphaned';
const EXTID = 'cd_ext_1';
const HOSTNAME = 'orphan.example.com';
/**
 * The hostname the server gates the applying toolbox verbs on (#4326). The
 * toolbox is driven by extid alone, so it carries the hostname off the
 * PREVIEW's record — which is why the apply is only reachable behind a preview.
 * The typed-confirm dialog asks the operator for the same hostname, and the
 * header carries what they typed.
 */
const CONFIRM_HEADERS = {
  headers: { 'X-OTS-Confirm': encodeURIComponent(HOSTNAME) },
};

function orphanedPayload(rows = [orphanRow()]) {
  return {
    shrimp: '',
    record: {},
    details: {
      domains: rows,
      pagination: { page: 1, per_page: 50, total_count: rows.length, total_pages: 1 },
    },
  };
}

function orphanRow(overrides: Record<string, unknown> = {}) {
  return {
    domain_id: 'cd_1',
    extid: EXTID,
    display_domain: 'orphan.example.com',
    verification_state: 'pending',
    verified: false,
    created: 1700000000,
    ...overrides,
  };
}

function probePayload() {
  return {
    shrimp: '',
    record: { extid: EXTID, display_domain: 'orphan.example.com' },
    details: {
      timestamp: '2026-07-07T00:00:00Z',
      domain: 'orphan.example.com',
      url: 'https://orphan.example.com',
      http: { status_code: 200, status_message: 'OK', success: true },
      ssl: { valid: true, days_until_expiry: 90, expired: false },
      health: 'healthy',
    },
  };
}

function repairPlanPayload(status = 'planned', issues = ['not in collection']) {
  return {
    shrimp: '',
    record: { domain_id: 'cd_1', extid: EXTID, display_domain: 'orphan.example.com' },
    details: { status, dry_run: status === 'planned', issues, repairs_applied: [] },
  };
}

function transferPlanPayload(status = 'planned') {
  return {
    shrimp: '',
    record: { domain_id: 'cd_1', extid: EXTID, display_domain: 'orphan.example.com' },
    details: {
      status,
      dry_run: status === 'planned',
      from_org_id: 'on_src',
      from_org_name: 'Source Org',
      to_org_id: 'on_dest',
      to_org_name: 'Dest Org',
    },
  };
}

const mountView = (pinia: ReturnType<typeof createPinia>) =>
  mount(AdminDomainToolbox, { global: { plugins: [pinia, i18n] } });

const dialogInput = (w: VueWrapper) => w.find('#admin-confirm-input');
const dialogSubmit = (w: VueWrapper) => w.find('[data-testid="admin-confirm-submit"]');

/**
 * Fill the typed-confirm input as an operator has to. The dialog asks for the
 * hostname. The extid the operator typed into the form a moment ago does not
 * pass; the hostname does. What passes here is what the request sends in
 * X-OTS-Confirm.
 */
async function typeHostname(w: VueWrapper): Promise<void> {
  expect(dialogInput(w).attributes('placeholder')).toBe(HOSTNAME);
  expect(dialogSubmit(w).attributes('disabled')).toBeDefined();
  await dialogInput(w).setValue(EXTID);
  expect(dialogSubmit(w).attributes('disabled')).toBeDefined();
  await dialogInput(w).setValue(HOSTNAME);
  expect(dialogSubmit(w).attributes('disabled')).toBeUndefined();
}

describe('AdminDomainToolbox (orphaned + probe + repair + transfer — ticket #43)', () => {
  let wrapper: VueWrapper;
  let pinia: ReturnType<typeof createPinia>;

  beforeEach(() => {
    pinia = createPinia();
    setActivePinia(pinia);
    vi.clearAllMocks();
    // A live step-up window: these examples are about the dialogs, which a
    // tier-1 opener only shows once elevated (see support/elevation.ts).
    startElevated();
    // Default: the orphaned-scan GET on mount succeeds.
    mockApi.get.mockImplementation((url: string) =>
      url === ORPHAN_URL
        ? Promise.resolve({ data: orphanedPayload() })
        : Promise.resolve({ data: probePayload() })
    );
  });
  afterEach(() => {
    wrapper?.unmount();
  });

  // ---- Orphaned scan --------------------------------------------------------

  it('fetches the orphaned scan on mount and renders a row', async () => {
    wrapper = mountView(pinia);
    await flushPromises();

    expect(mockApi.get).toHaveBeenCalledWith(ORPHAN_URL, {
      params: { page: 1, per_page: 50 },
    });
    const table = wrapper.find('[data-testid="orphaned-table"]');
    expect(table.exists()).toBe(true);
    expect(table.text()).toContain('orphan.example.com');
  });

  it('shows the orphaned error banner + retry on a network failure', async () => {
    mockApi.get.mockRejectedValueOnce(new Error('Network Error'));
    wrapper = mountView(pinia);
    await flushPromises();
    expect(wrapper.find('[data-testid="orphaned-error"]').exists()).toBe(true);
  });

  // ---- Probe (read-only) ----------------------------------------------------

  it('probes a domain and renders the health badge', async () => {
    wrapper = mountView(pinia);
    await flushPromises();

    await wrapper.find('[data-testid="probe-extid-input"]').setValue(EXTID);
    await wrapper.find('[data-testid="probe-run"]').trigger('click');
    await flushPromises();

    expect(mockApi.get).toHaveBeenCalledWith(`/api/colonel/domains/${EXTID}/probe`);
    expect(wrapper.find('[data-testid="probe-health"]').text()).toBe('healthy');
  });

  it('seeds the probe + repair extid from an orphaned row action', async () => {
    wrapper = mountView(pinia);
    await flushPromises();

    await wrapper.find(`[data-testid="orphaned-repair-${EXTID}"]`).trigger('click');
    expect(
      (wrapper.find('[data-testid="repair-extid-input"]').element as HTMLInputElement).value
    ).toBe(EXTID);
  });

  // ---- Repair (guarded: dry-run preview → typed-confirm apply) --------------

  describe('re-verify', () => {
    const VERIFY_URL = `/api/colonel/domains/${EXTID}/verify`;

    function verifyAck(current_state: string, detailOverrides: Record<string, unknown> = {}) {
      return {
        shrimp: '',
        record: {
          domain_id: 'cd1',
          extid: EXTID,
          display_domain: 'orphan.example.com',
          verification_state: current_state,
          verified: current_state === 'verified',
          resolving: current_state !== 'pending',
          ready: current_state === 'verified',
          updated: 1700009999,
        },
        details: {
          previous_state: 'verified',
          current_state,
          changed: false,
          dns_validated: current_state === 'verified',
          ssl_ready: true,
          is_resolving: true,
          error: null,
          message: 'Domain verification completed',
          ...detailOverrides,
        },
      };
    }

    async function reverify(data: unknown) {
      mockApi.post.mockImplementation((url: string) =>
        url === VERIFY_URL ? Promise.resolve({ data }) : Promise.reject(new Error(`unexpected ${url}`))
      );
      wrapper = mountView(pinia);
      await flushPromises();
      await wrapper.find('[data-testid="probe-extid-input"]').setValue(EXTID);
      await wrapper.find('[data-testid="reverify-run"]').trigger('click');
      await flushPromises();
    }

    it('reports a verified result as a success', async () => {
      await reverify(verifyAck('verified', { dns_outcome: 'validated' }));

      expect(mockApi.post).toHaveBeenCalledWith(VERIFY_URL);
      expect(showMock).toHaveBeenCalledTimes(1);
      expect(showMock.mock.calls[0][0]).toContain('web.admin.domains.verify.success.verified');
      expect(showMock.mock.calls[0][1]).toBe('success');
    });

    // Every completed call used to read "re-verification completed" as a
    // success, whatever the check had found.
    it.each([
      ['indeterminate', 'verified', 'web.admin.domains.verify.success.indeterminate'],
      ['confirmation_expired', 'resolving', 'web.admin.domains.verify.success.confirmationExpired'],
      ['override_held', 'verified', 'web.admin.domains.verify.success.overrideHeld'],
    ])('reports %s as a warning, with an unknown (null) status', async (dns_outcome, state, key) => {
      await reverify(verifyAck(state, { dns_outcome, ssl_ready: null, is_resolving: null }));

      expect(showMock).toHaveBeenCalledTimes(1);
      expect(showMock.mock.calls[0][0]).toContain(key);
      expect(showMock.mock.calls[0][1]).toBe('warning');
    });

    // This page lists the domains without an organization, and a check of one
    // looks nothing up and saves nothing.
    it('says that a domain without an organization was not checked', async () => {
      await reverify(
        verifyAck('verified', { dns_outcome: 'skipped', dns_validated: false, persisted: false, ssl_ready: null })
      );

      expect(showMock).toHaveBeenCalledTimes(1);
      expect(showMock.mock.calls[0][0]).toContain('web.admin.domains.verify.success.skipped');
      expect(showMock.mock.calls[0][1]).toBe('warning');
    });

    it('does not claim success for a domain that could not be verified', async () => {
      await reverify(verifyAck('unverified', { dns_outcome: 'failed', is_resolving: false }));

      expect(showMock.mock.calls[0][0]).toContain('web.admin.domains.verify.success.unverified');
      expect(showMock.mock.calls[0][1]).toBe('info');
    });

    it('falls back to the neutral completion notice when the response does not parse', async () => {
      await reverify({ shrimp: '', record: {}, details: {} });

      expect(showMock).toHaveBeenCalledTimes(1);
      expect(showMock.mock.calls[0][0]).toContain('web.admin.domaintoolbox.reverify.success');
      expect(showMock.mock.calls[0][1]).toBe('info');
    });
  });

  describe('repair', () => {
    it('previews a repair plan (dry_run) and lists the issues', async () => {
      wrapper = mountView(pinia);
      await flushPromises();

      mockApi.post.mockResolvedValueOnce({ data: repairPlanPayload() });
      await wrapper.find('[data-testid="repair-extid-input"]').setValue(EXTID);
      await wrapper.find('[data-testid="repair-preview"]').trigger('click');
      await flushPromises();

      expect(mockApi.post).toHaveBeenCalledWith(`/api/colonel/domains/${EXTID}/repair`, {
        dry_run: true,
      });
      expect(wrapper.find('[data-testid="repair-status"]').text()).toBe('planned');
      expect(wrapper.find('[data-testid="repair-plan"]').text()).toContain('not in collection');
    });

    it('applies the repair behind a typed-confirmation gate', async () => {
      wrapper = mountView(pinia);
      await flushPromises();

      mockApi.post.mockResolvedValueOnce({ data: repairPlanPayload() });
      await wrapper.find('[data-testid="repair-extid-input"]').setValue(EXTID);
      await wrapper.find('[data-testid="repair-preview"]').trigger('click');
      await flushPromises();

      // Open the confirm dialog; submit is gated until the hostname is typed.
      await wrapper.find('[data-testid="repair-apply"]').trigger('click');
      await dialogInput(wrapper).setValue('wrong');
      expect(dialogSubmit(wrapper).attributes('disabled')).toBeDefined();
      await typeHostname(wrapper);

      mockApi.post.mockResolvedValueOnce({ data: repairPlanPayload('repaired', []) });
      await wrapper.find('form').trigger('submit');
      await flushPromises();

      // Apply POST carries dry_run:false.
      expect(mockApi.post).toHaveBeenLastCalledWith(
        `/api/colonel/domains/${EXTID}/repair`,
        { dry_run: false },
        CONFIRM_HEADERS
      );
      expect(showMock).toHaveBeenCalledWith('web.admin.domaintoolbox.repair.success', 'success');
    });

    it('surfaces a 4xx in the repair dialog and stays open', async () => {
      wrapper = mountView(pinia);
      await flushPromises();

      mockApi.post.mockResolvedValueOnce({ data: repairPlanPayload() });
      await wrapper.find('[data-testid="repair-extid-input"]').setValue(EXTID);
      await wrapper.find('[data-testid="repair-preview"]').trigger('click');
      await flushPromises();

      await wrapper.find('[data-testid="repair-apply"]').trigger('click');
      await typeHostname(wrapper);
      mockApi.post.mockRejectedValueOnce(axiosError(404, { error: 'Domain not found' }));
      await wrapper.find('form').trigger('submit');
      await flushPromises();

      expect(wrapper.find('[role="alert"]').text()).toContain('Domain not found');
      expect(showMock).not.toHaveBeenCalled();
    });
  });

  // ---- Transfer (guarded) ---------------------------------------------------

  describe('transfer', () => {
    async function preview(w: VueWrapper) {
      mockApi.post.mockResolvedValueOnce({ data: transferPlanPayload() });
      await w.find('[data-testid="transfer-extid-input"]').setValue(EXTID);
      await w.find('[data-testid="transfer-toorg-input"]').setValue('on_dest');
      await w.find('[data-testid="transfer-preview"]').trigger('click');
      await flushPromises();
    }

    it('previews a transfer plan (dry_run) with from/to orgs', async () => {
      wrapper = mountView(pinia);
      await flushPromises();
      await preview(wrapper);

      expect(mockApi.post).toHaveBeenCalledWith(`/api/colonel/domains/${EXTID}/transfer`, {
        dry_run: true,
        to_org: 'on_dest',
      });
      const plan = wrapper.find('[data-testid="transfer-plan"]');
      expect(plan.text()).toContain('Dest Org');
      expect(plan.text()).toContain('Source Org');
    });

    it('applies the transfer behind a typed-confirmation gate', async () => {
      wrapper = mountView(pinia);
      await flushPromises();
      await preview(wrapper);

      await wrapper.find('[data-testid="transfer-apply"]').trigger('click');
      await typeHostname(wrapper);

      mockApi.post.mockResolvedValueOnce({ data: transferPlanPayload('transferred') });
      await wrapper.find('form').trigger('submit');
      await flushPromises();

      expect(mockApi.post).toHaveBeenLastCalledWith(
        `/api/colonel/domains/${EXTID}/transfer`,
        { dry_run: false, to_org: 'on_dest' },
        CONFIRM_HEADERS
      );
      expect(showMock).toHaveBeenCalledWith('web.admin.domaintoolbox.transfer.success', 'success');
    });
  });
});
