// src/tests/apps/admin/AdminDomainDetail.spec.ts

import { flushPromises, mount, RouterLinkStub, VueWrapper } from '@vue/test-utils';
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
  delete: vi.fn(),
};
vi.mock('@/shared/composables/useApi', () => ({ useApi: () => mockApi }));

const pushMock = vi.fn();
vi.mock('vue-router', () => ({
  useRouter: () => ({ push: pushMock }),
  useRoute: () => ({ params: { id: 'cd_abc123' } }),
}));

const showMock = vi.fn();
vi.mock('@/shared/stores/notificationsStore', () => ({
  useNotificationsStore: () => ({ show: showMock }),
}));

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

// Render the HeadlessUI confirm dialog synchronously and in place.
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

import {
  __resetColonelElevationState,
  useColonelElevation,
} from '@/apps/admin/composables/useColonelElevation';
import { useAdminDomains } from '@/apps/admin/stores/useAdminDomains';
import AdminDomainDetail from '@/apps/admin/views/AdminDomainDetail.vue';
import { startElevated } from '@tests/apps/admin/support/elevation';
import { createTestI18n } from '@tests/setup';

const i18n = createTestI18n();

const EXTID = 'cd_abc123';
const HOSTNAME = 'secrets.example.com';
/**
 * The hostname the server gates every applying domain verb on (#4326) — an
 * identifier the URL (an extid) does not carry. The typed-confirm dialog asks
 * the operator for the same hostname, and the header carries what they typed.
 */
const CONFIRM_HEADERS = {
  headers: { 'X-OTS-Confirm': encodeURIComponent(HOSTNAME) },
};
const DETAIL_URL = `/api/colonel/domains/${EXTID}`;

function detailPayload(overrides: Record<string, unknown> = {}) {
  return {
    shrimp: '',
    record: {
      domain_id: 'cd1',
      extid: EXTID,
      display_domain: 'secrets.example.com',
      base_domain: 'example.com',
      subdomain: 'secrets',
      trd: 'secrets',
      tld: 'com',
      status: null,
      verification_state: 'pending',
      verified: false,
      resolving: false,
      ready: false,
      is_apex: false,
      txt_validation_host: '_ots.secrets',
      txt_validation_value: 'ots=abc123',
      created: 1700000000,
      updated: 1700003600,
      ...overrides,
    },
    details: { cluster: { proxy_ip: '203.0.113.5', proxy_host: 'proxy.example' } },
  };
}

function verifyAck(current_state = 'pending') {
  return {
    shrimp: '',
    record: {
      domain_id: 'cd1',
      extid: EXTID,
      display_domain: 'secrets.example.com',
      verification_state: current_state,
      verified: current_state === 'verified',
      resolving: current_state !== 'pending',
      ready: current_state === 'verified',
      updated: 1700009999,
    },
    details: {
      previous_state: 'pending',
      current_state,
      changed: true,
      dns_validated: current_state === 'verified',
      ssl_ready: current_state === 'verified',
      is_resolving: current_state !== 'pending',
      error: null,
      message: 'Domain verification completed',
    },
  };
}

function overrideAck(verified: boolean, resolving: boolean) {
  return {
    shrimp: '',
    record: {
      domain_id: 'cd1',
      extid: EXTID,
      display_domain: 'secrets.example.com',
      verification_state: verified ? 'verified' : resolving ? 'resolving' : 'pending',
      verified,
      verified_by_override: false,
      resolving,
      ready: verified && resolving,
      updated: 1700009999,
    },
    details: {
      previous_verified: verified,
      previous_resolving: !resolving,
      current_verified: verified,
      current_resolving: resolving,
      verified_changed: false,
      resolving_changed: true,
      message: 'Domain verification flags overridden',
    },
  };
}

function probeAck() {
  return {
    shrimp: '',
    record: { extid: EXTID, display_domain: 'secrets.example.com' },
    details: {
      timestamp: '2026-07-24T00:00:00Z',
      domain: 'secrets.example.com',
      url: 'https://secrets.example.com',
      http: { status_code: 200, status_message: 'OK', success: true },
      ssl: { valid: true, issuer: "Let's Encrypt", not_after: '2026-10-01', days_until_expiry: 68 },
      health: 'healthy',
    },
  };
}

function removeAck(dry_run: boolean, sender_cleanup: string | null = dry_run ? null : 'deleted') {
  return {
    shrimp: '',
    record: {
      deleted: !dry_run,
      domain_id: 'cd1',
      extid: EXTID,
      display_domain: 'secrets.example.com',
    },
    details: {
      status: dry_run ? 'planned' : 'removed',
      dry_run,
      org_id: 'org1',
      org_name: 'Acme',
      sender_cleanup,
    },
  };
}

function transferAck(dry_run: boolean) {
  return {
    shrimp: '',
    record: { domain_id: 'cd1', extid: EXTID, display_domain: 'secrets.example.com' },
    details: {
      status: dry_run ? 'planned' : 'transferred',
      dry_run,
      from_org_id: 'org1',
      from_org_name: 'Acme',
      to_org_id: 'org_new',
      to_org_name: 'Globex',
    },
  };
}

function repairAck(dry_run: boolean) {
  return {
    shrimp: '',
    record: { domain_id: 'cd1', extid: EXTID, display_domain: 'secrets.example.com' },
    details: {
      status: 'planned',
      dry_run,
      issues: ['organization is missing the domain in its relation set'],
      repairs_applied: dry_run ? [] : ['reattached domain to organization'],
    },
  };
}

const dialogInput = (w: VueWrapper) => w.find('#admin-confirm-input');
const dialogSubmit = (w: VueWrapper) => w.find('[data-testid="admin-confirm-submit"]');

/**
 * Fill the typed-confirm input as an operator has to. The dialog asks for the
 * hostname; the public id the URL already carries does not pass; the hostname
 * does. What passes here is what the request sends in X-OTS-Confirm.
 */
async function typeHostname(w: VueWrapper): Promise<void> {
  expect(dialogInput(w).attributes('placeholder')).toBe(HOSTNAME);
  await dialogInput(w).setValue(EXTID);
  expect(dialogSubmit(w).attributes('disabled')).toBeDefined();
  await dialogInput(w).setValue(HOSTNAME);
  expect(dialogSubmit(w).attributes('disabled')).toBeUndefined();
}

describe('AdminDomainDetail', () => {
  let wrapper: VueWrapper;
  let pinia: ReturnType<typeof createPinia>;

  const mountView = () =>
    mount(AdminDomainDetail, {
      props: { id: EXTID },
      global: {
        plugins: [pinia, i18n],
        // DomainConfigsSection owns its own /configs fetch and has its own
        // spec (DomainConfigsSection.spec.ts); stub it here so this spec's
        // request-count assertions stay about the detail read.
        stubs: { RouterLink: RouterLinkStub, DomainConfigsSection: true },
      },
    });

  beforeEach(() => {
    pinia = createPinia();
    setActivePinia(pinia);
    vi.clearAllMocks();
    // A live step-up window: these examples are about the dialogs, which a
    // tier-1 opener only shows once elevated (see support/elevation.ts).
    startElevated();
    mockApi.get.mockResolvedValue({ data: detailPayload() });
  });
  afterEach(() => wrapper?.unmount());

  describe('opener lifetime and concurrency', () => {
    beforeEach(() => __resetColonelElevationState({ statusRead: true }));

    async function requestRemove(): Promise<void> {
      wrapper = mountView();
      await flushPromises();
      mockApi.delete.mockResolvedValue({ data: removeAck(true) });
      await wrapper.find('[data-testid="remove-preview"]').trigger('click');
      await flushPromises();
      await wrapper.find('[data-testid="remove-button"]').trigger('click');
      await flushPromises();
      expect(useColonelElevation().promptOpen.value).toBe(true);
      mockApi.delete.mockClear();
    }

    it.each([false, true])(
      'drops the remove opener after a resource switch (return: %s)',
      async (returnToOriginal) => {
        await requestRemove();
        await wrapper.setProps({ id: 'cd_other' });
        if (returnToOriginal) await wrapper.setProps({ id: EXTID });
        await flushPromises();
        useColonelElevation().resolvePrompt(true);
        await flushPromises();

        expect(dialogInput(wrapper).exists()).toBe(false);
        expect(mockApi.delete).not.toHaveBeenCalled();
      }
    );

    it('rejects competing actions during elevation and while the dialog is open', async () => {
      await requestRemove();
      const verify = wrapper.find('[data-testid="verify-button"]');
      expect(verify.attributes('disabled')).toBeDefined();
      verify.element.dispatchEvent(new MouseEvent('click', { bubbles: true }));
      await flushPromises();
      expect(dialogSubmit(wrapper).exists()).toBe(false);

      useColonelElevation().resolvePrompt(true);
      await flushPromises();
      await dialogInput(wrapper).setValue(HOSTNAME);
      verify.element.dispatchEvent(new MouseEvent('click', { bubbles: true }));
      await flushPromises();
      expect(dialogInput(wrapper).exists()).toBe(true);
      expect((dialogInput(wrapper).element as HTMLInputElement).value).toBe(HOSTNAME);
      expect(mockApi.post).not.toHaveBeenCalled();
    });

    it('rechecks the remove preview after elevation', async () => {
      await requestRemove();
      const noPlan = removeAck(true);
      noPlan.details.status = 'removed';
      mockApi.delete.mockResolvedValue({ data: noPlan });
      await wrapper.find('[data-testid="remove-preview"]').trigger('click');
      await flushPromises();
      useColonelElevation().resolvePrompt(true);
      await flushPromises();

      expect(dialogInput(wrapper).exists()).toBe(false);
    });

    it('opens a tier-2 repair without prompting', async () => {
      wrapper = mountView();
      await flushPromises();
      mockApi.post.mockResolvedValue({ data: repairAck(true) });
      await wrapper.find('[data-testid="repair-preview"]').trigger('click');
      await flushPromises();
      await wrapper.find('[data-testid="repair-apply"]').trigger('click');

      expect(useColonelElevation().promptOpen.value).toBe(false);
      expect(dialogInput(wrapper).exists()).toBe(true);
    });
  });

  describe('load states', () => {
    it('fetches the domain by public id and renders the read-out', async () => {
      wrapper = mountView();
      await flushPromises();

      expect(mockApi.get).toHaveBeenCalledWith(DETAIL_URL, undefined);
      const content = wrapper.find('[data-testid="detail-content"]');
      expect(content.exists()).toBe(true);
      expect(content.text()).toContain('secrets.example.com');
      // Identity fields + the reused DNS panel both render.
      expect(wrapper.find('[data-testid="profile-publicId"]').text()).toContain(EXTID);
      expect(wrapper.find('[data-testid="dns-details"]').exists()).toBe(true);
    });

    it('renders the not-found state for a 404', async () => {
      mockApi.get.mockRejectedValue(axiosError(404, { error: 'Domain not found' }));
      wrapper = mountView();
      await flushPromises();

      expect(wrapper.find('[data-testid="detail-not-found"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="detail-content"]').exists()).toBe(false);
    });

    it('renders the error state and retries on a network failure', async () => {
      mockApi.get.mockRejectedValue(new Error('Network Error'));
      wrapper = mountView();
      await flushPromises();

      const banner = wrapper.find('[data-testid="detail-error"]');
      expect(banner.exists()).toBe(true);

      mockApi.get.mockResolvedValue({ data: detailPayload() });
      await banner.find('button').trigger('click');
      await flushPromises();
      expect(wrapper.find('[data-testid="detail-content"]').exists()).toBe(true);
    });
  });

  // Caddy's cert_failed event, recorded on the domain and dumped as
  // certificate_issuance_failure.
  describe('certificate issuance', () => {
    it('shows the last failure with the reason', async () => {
      mockApi.get.mockResolvedValue({
        data: detailPayload({
          certificate_issuance_failure: {
            failed_at: 1700000000,
            reason: 'rate_limited',
            error: 'urn:ietf:params:acme:error:rateLimited: too many certificates',
            issuers: '[acme-v02.api.letsencrypt.org-directory]',
            renewal: false,
            failures: 4,
          },
        }),
      });
      wrapper = mountView();
      await flushPromises();

      const notice = wrapper.find('[data-testid="certificate-failure"]');
      expect(notice.exists()).toBe(true);
      expect(notice.text()).toContain('web.admin.domains.certificate.issuanceFailed');
      expect(wrapper.find('[data-testid="certificate-failure-reason"]').text()).toBe(
        'urn:ietf:params:acme:error:rateLimited: too many certificates'
      );
      expect(wrapper.find('[data-testid="certificate-failure-issuers"]').exists()).toBe(true);
    });

    it('shows nothing when there is no current failure', async () => {
      wrapper = mountView();
      await flushPromises();

      expect(wrapper.find('[data-testid="certificate-failure"]').exists()).toBe(false);
    });
  });

  describe('owning organization', () => {
    function organizationLink(w: VueWrapper) {
      return w
        .findAllComponents(RouterLinkStub)
        .find((link) => link.attributes('data-testid') === 'organization-link');
    }

    it('links to the organization by its public id when the list row is cached', async () => {
      const store = useAdminDomains();
      // The store's row cache carries the owner over from the list the
      // operator navigated from.
      store.rowIndex[EXTID] = {
        extid: EXTID,
        org_id: 'org_internal_1',
        org_extid: 'on_acme',
        org_name: 'Acme',
      } as never;

      wrapper = mountView();
      await flushPromises();

      const link = organizationLink(wrapper);
      expect(link).toBeDefined();
      expect(link!.props('to')).toEqual({
        name: 'AdminOrganizationDetail',
        params: { id: 'on_acme' },
      });
      const section = wrapper.find('[data-testid="organization-section"]').text();
      expect(section).toContain('Acme');
      expect(section).toContain('on_acme');
      // The internal org id is neither linked nor shown.
      expect(section).not.toContain('org_internal_1');
      expect(wrapper.find('[data-testid="organization-unknown"]').exists()).toBe(false);
    });

    it('links to the organization on a cold deep link from the detail record', async () => {
      mockApi.get.mockResolvedValue({
        data: detailPayload({
          org_id: 'org_internal_2',
          org_extid: 'on_globex',
          org_name: 'Globex',
        }),
      });

      wrapper = mountView();
      await flushPromises();

      expect(organizationLink(wrapper)!.props('to')).toEqual({
        name: 'AdminOrganizationDetail',
        params: { id: 'on_globex' },
      });
    });

    it('does not link by the internal org id when no public id is known', async () => {
      const store = useAdminDomains();
      store.rowIndex[EXTID] = { extid: EXTID, org_id: 'org_internal_3', org_name: 'Acme' } as never;

      wrapper = mountView();
      await flushPromises();

      expect(organizationLink(wrapper)).toBeUndefined();
      expect(wrapper.find('[data-testid="organization-unknown"]').exists()).toBe(true);
    });

    it('says so honestly when the owner is unknown', async () => {
      wrapper = mountView();
      await flushPromises();

      expect(wrapper.find('[data-testid="organization-unknown"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="organization-link"]').exists()).toBe(false);
    });
  });

  describe('verify', () => {
    it('confirms in one click, reports the honest state, and refreshes', async () => {
      mockApi.post.mockResolvedValue({ data: verifyAck('pending') });
      wrapper = mountView();
      await flushPromises();
      expect(mockApi.get).toHaveBeenCalledTimes(1);

      await wrapper.find('[data-testid="verify-button"]').trigger('click');
      await flushPromises();

      // Reversible verb: no typed token, so confirm is enabled immediately.
      expect(dialogSubmit(wrapper).attributes('disabled')).toBeUndefined();
      await wrapper.find('form').trigger('submit');
      await flushPromises();

      expect(mockApi.post).toHaveBeenCalledWith(`${DETAIL_URL}/verify`);
      // A pending result is surfaced as info, never faked as success.
      expect(showMock).toHaveBeenCalledTimes(1);
      expect(showMock.mock.calls[0][1]).toBe('info');
      expect(mockApi.get).toHaveBeenCalledTimes(2);
    });

    it('keeps a 4xx failure inside the dialog and does not toast', async () => {
      mockApi.post.mockRejectedValue(axiosError(422, { error: 'DNS lookup failed' }));
      wrapper = mountView();
      await flushPromises();

      await wrapper.find('[data-testid="verify-button"]').trigger('click');
      await flushPromises();
      await wrapper.find('form').trigger('submit');
      await flushPromises();

      expect(wrapper.find('[data-testid="admin-confirm-dialog"]').text()).toContain(
        'DNS lookup failed'
      );
      expect(showMock).not.toHaveBeenCalled();
    });
  });

  describe('override verification', () => {
    it('requires the hostname before applying an override and allows cancellation', async () => {
      mockApi.post.mockResolvedValue({ data: overrideAck(true, false) });
      wrapper = mountView();
      await flushPromises();

      await wrapper.find('[data-testid="override-button"]').trigger('click');
      await wrapper.find('[data-testid="override-form"] input[type="checkbox"]').setValue(true);
      await wrapper.find('[data-testid="override-apply"]').trigger('click');
      await flushPromises();

      expect(mockApi.post).not.toHaveBeenCalled();
      expect(dialogSubmit(wrapper).attributes('disabled')).toBeDefined();
      await wrapper.find('form').trigger('submit');
      expect(mockApi.post).not.toHaveBeenCalled();
      await dialogInput(wrapper).setValue(EXTID);
      await wrapper.find('form').trigger('submit');
      expect(mockApi.post).not.toHaveBeenCalled();

      await dialogInput(wrapper).setValue(HOSTNAME);
      await wrapper.find('[data-testid="admin-confirm-cancel"]').trigger('click');
      await flushPromises();
      expect(mockApi.post).not.toHaveBeenCalled();
      expect(wrapper.find('[data-testid="override-form"]').exists()).toBe(true);
      expect(dialogInput(wrapper).exists()).toBe(false);

      await wrapper.find('[data-testid="override-apply"]').trigger('click');
      await flushPromises();
      expect((dialogInput(wrapper).element as HTMLInputElement).value).toBe('');
      expect(dialogSubmit(wrapper).attributes('disabled')).toBeDefined();
    });

    it.each([true, false])(
      'applies changed verification flags after confirmation (verified=%s)',
      async (verified) => {
        mockApi.get.mockResolvedValue({
          data: detailPayload({ verified, resolving: verified }),
        });
        mockApi.post.mockResolvedValue({ data: overrideAck(!verified, !verified) });
        wrapper = mountView();
        await flushPromises();

        await wrapper.find('[data-testid="override-button"]').trigger('click');
        const checkboxes = wrapper
          .find('[data-testid="override-form"]')
          .findAll('input[type="checkbox"]');
        await checkboxes[0].setValue(!verified);
        await checkboxes[1].setValue(!verified);
        await wrapper.find('[data-testid="override-apply"]').trigger('click');
        await flushPromises();

        expect(mockApi.post).not.toHaveBeenCalled();
        await typeHostname(wrapper);
        await wrapper.find('form').trigger('submit');
        await flushPromises();

        expect(mockApi.post).toHaveBeenCalledExactlyOnceWith(
          `${DETAIL_URL}/override`,
          { verified: !verified, resolving: !verified },
          CONFIRM_HEADERS
        );
        expect(showMock).toHaveBeenCalledWith('web.admin.domains.override.success', 'success');
        expect(wrapper.find('[data-testid="override-form"]').exists()).toBe(false);
      }
    );

    it('keeps a failed override in the confirmation dialog for retry', async () => {
      mockApi.post.mockRejectedValueOnce(axiosError(422, { error: 'Override refused' }));
      wrapper = mountView();
      await flushPromises();

      await wrapper.find('[data-testid="override-button"]').trigger('click');
      await wrapper.find('[data-testid="override-form"] input[type="checkbox"]').setValue(true);
      await wrapper.find('[data-testid="override-apply"]').trigger('click');
      await flushPromises();
      await typeHostname(wrapper);
      await wrapper.find('form').trigger('submit');
      await flushPromises();

      expect(wrapper.find('[role="dialog"]').text()).toContain('Override refused');
      expect(wrapper.find('[data-testid="override-form"]').exists()).toBe(true);
      expect(mockApi.get).toHaveBeenCalledTimes(1);
      expect(showMock).not.toHaveBeenCalled();

      mockApi.post.mockResolvedValueOnce({ data: overrideAck(true, false) });
      await wrapper.find('form').trigger('submit');
      await flushPromises();

      expect(mockApi.post).toHaveBeenCalledTimes(2);
      expect(mockApi.post).toHaveBeenLastCalledWith(
        `${DETAIL_URL}/override`,
        { verified: true },
        CONFIRM_HEADERS
      );
      expect(mockApi.get).toHaveBeenCalledTimes(2);
      expect(wrapper.find('[data-testid="override-form"]').exists()).toBe(false);
    });

    it('omits verified when changing only resolving on an already-verified domain', async () => {
      mockApi.get.mockResolvedValue({
        data: detailPayload({
          verification_state: 'verified',
          verified: true,
          verified_by_override: false,
          resolving: false,
        }),
      });
      mockApi.post.mockResolvedValue({ data: overrideAck(true, true) });
      wrapper = mountView();
      await flushPromises();

      await wrapper.find('[data-testid="override-button"]').trigger('click');
      const checkboxes = wrapper
        .find('[data-testid="override-form"]')
        .findAll('input[type="checkbox"]');
      expect((checkboxes[0].element as HTMLInputElement).checked).toBe(true);
      await checkboxes[1].setValue(true);
      await wrapper.find('[data-testid="override-apply"]').trigger('click');
      await flushPromises();
      expect(mockApi.post).not.toHaveBeenCalled();
      await typeHostname(wrapper);
      await wrapper.find('form').trigger('submit');
      await flushPromises();

      expect(mockApi.post).toHaveBeenCalledWith(
        `${DETAIL_URL}/override`,
        { resolving: true },
        CONFIRM_HEADERS
      );
    });

    // The checkboxes show the flags from when the form was opened. After a
    // verify the untouched "verified" box would count as a change back to false.
    it('starts again from the refreshed flags after a verify', async () => {
      wrapper = mountView();
      await flushPromises();
      const overrideForm = () => wrapper.find('[data-testid="override-form"]');
      await wrapper.find('[data-testid="override-button"]').trigger('click');
      expect(overrideForm().exists()).toBe(true);

      mockApi.post.mockResolvedValueOnce({ data: verifyAck('verified') });
      mockApi.get.mockResolvedValue({
        data: detailPayload({ verification_state: 'verified', verified: true, resolving: false }),
      });
      await wrapper.find('[data-testid="verify-button"]').trigger('click');
      await flushPromises();
      await wrapper.find('form').trigger('submit');
      await flushPromises();

      const closedByRefresh = !overrideForm().exists();
      if (closedByRefresh) {
        await wrapper.find('[data-testid="override-button"]').trigger('click');
      }
      mockApi.post.mockClear();
      mockApi.post.mockResolvedValueOnce({ data: overrideAck(true, true) });
      await overrideForm().findAll('input[type="checkbox"]')[1].setValue(true);
      await wrapper.find('[data-testid="override-apply"]').trigger('click');
      await flushPromises();
      await typeHostname(wrapper);
      await wrapper.find('form').trigger('submit');
      await flushPromises();

      expect(mockApi.post).toHaveBeenCalledExactlyOnceWith(
        `${DETAIL_URL}/override`,
        { resolving: true },
        CONFIRM_HEADERS
      );
      expect(closedByRefresh).toBe(true);
    });

    it('cannot be applied while the record is being read again', async () => {
      wrapper = mountView();
      await flushPromises();
      await wrapper.find('[data-testid="override-button"]').trigger('click');
      await wrapper.find('[data-testid="override-form"] input[type="checkbox"]').setValue(true);

      mockApi.post.mockResolvedValueOnce({ data: verifyAck('pending') });
      let respond!: (response: unknown) => void;
      mockApi.get.mockReturnValueOnce(new Promise((resolve) => (respond = resolve)));
      await wrapper.find('[data-testid="verify-button"]').trigger('click');
      await flushPromises();
      await wrapper.find('form').trigger('submit');
      await flushPromises();

      const apply = wrapper.find<HTMLButtonElement>('[data-testid="override-apply"]').element;
      expect(apply.disabled).toBe(true);
      // The handler refuses as well, for a click that got there first.
      apply.disabled = false;
      apply.click();
      await flushPromises();
      expect(dialogInput(wrapper).exists()).toBe(false);

      respond({ data: detailPayload() });
      await flushPromises();
      expect(wrapper.find('[data-testid="override-form"]').exists()).toBe(false);
    });

    it('does not submit an unchanged verified domain', async () => {
      mockApi.get.mockResolvedValue({
        data: detailPayload({
          verification_state: 'verified',
          verified: true,
          verified_by_override: false,
          resolving: true,
        }),
      });
      wrapper = mountView();
      await flushPromises();

      await wrapper.find('[data-testid="override-button"]').trigger('click');
      await wrapper.find('[data-testid="override-apply"]').trigger('click');
      await flushPromises();

      expect(mockApi.post).not.toHaveBeenCalled();
      expect(dialogInput(wrapper).exists()).toBe(false);
      expect(showMock).toHaveBeenCalledWith('web.admin.domains.override.noChange', 'info');
      expect(showMock).not.toHaveBeenCalledWith('web.admin.domains.override.success', 'success');
    });

    // #4734: under passthrough a verified domain proves no email domain until
    // a Colonel override. Ticking "Ownership verified" on a domain that is
    // already verified finds nothing to change, so the form offers a separate
    // control that sends verified: true.
    it('sends verified when accepting ownership of a domain verified but not by override', async () => {
      mockApi.get.mockResolvedValue({
        data: detailPayload({
          verification_state: 'verified',
          verified: true,
          verified_by_override: false,
          resolving: true,
        }),
      });
      mockApi.post.mockResolvedValue({ data: overrideAck(true, true) });
      wrapper = mountView();
      await flushPromises();

      await wrapper.find('[data-testid="override-button"]').trigger('click');
      const accept = wrapper.find('[data-testid="override-accept-ownership"]');
      expect(accept.exists()).toBe(true);
      await accept.find('input[type="checkbox"]').setValue(true);
      await wrapper.find('[data-testid="override-apply"]').trigger('click');
      await flushPromises();
      expect(mockApi.post).not.toHaveBeenCalled();
      await typeHostname(wrapper);
      await wrapper.find('form').trigger('submit');
      await flushPromises();

      expect(mockApi.post).toHaveBeenCalledWith(
        `${DETAIL_URL}/override`,
        { verified: true },
        CONFIRM_HEADERS
      );
    });

    it('does not offer the accept control once the domain is verified by override', async () => {
      mockApi.get.mockResolvedValue({
        data: detailPayload({
          verification_state: 'verified',
          verified: true,
          verified_by_override: true,
          resolving: true,
        }),
      });
      wrapper = mountView();
      await flushPromises();

      await wrapper.find('[data-testid="override-button"]').trigger('click');

      expect(wrapper.find('[data-testid="override-accept-ownership"]').exists()).toBe(false);
    });

    it('does not offer the accept control for an unverified domain', async () => {
      mockApi.get.mockResolvedValue({ data: detailPayload() });
      wrapper = mountView();
      await flushPromises();

      await wrapper.find('[data-testid="override-button"]').trigger('click');

      expect(wrapper.find('[data-testid="override-accept-ownership"]').exists()).toBe(false);
    });
  });

  describe('probe', () => {
    it('runs a read-only probe and renders the health classification', async () => {
      mockApi.get.mockImplementation((url: string) =>
        Promise.resolve({
          data: url.endsWith('/probe') ? probeAck() : detailPayload(),
        })
      );
      wrapper = mountView();
      await flushPromises();

      await wrapper.find('[data-testid="probe-button"]').trigger('click');
      await flushPromises();

      expect(mockApi.get).toHaveBeenCalledWith(`${DETAIL_URL}/probe`, undefined);
      expect(wrapper.find('[data-testid="probe-health"]').text()).toBe('healthy');
      // No confirmation and no toast: a probe mutates nothing.
      expect(showMock).not.toHaveBeenCalled();
    });
  });

  describe('remove (typed-confirm)', () => {
    it('previews with dry_run=true before anything destructive is offered', async () => {
      mockApi.delete.mockResolvedValue({ data: removeAck(true) });
      wrapper = mountView();
      await flushPromises();

      await wrapper.find('[data-testid="remove-preview"]').trigger('click');
      await flushPromises();

      // A preview is EXEMPT server-side, so it sends no confirmation header.
      expect(mockApi.delete).toHaveBeenCalledWith(`${DETAIL_URL}?dry_run=true`, undefined);
      const plan = wrapper.find('[data-testid="remove-plan"]');
      expect(plan.exists()).toBe(true);
      expect(plan.text()).toContain('Acme');
    });

    // The apply must not be reachable cold: the typed-confirm dialog would ask
    // for the hostname without ever naming the org that loses the domain.
    it('offers no apply button until a preview says planned', async () => {
      wrapper = mountView();
      await flushPromises();

      expect(wrapper.find('[data-testid="remove-button"]').exists()).toBe(false);
      expect(mockApi.delete).not.toHaveBeenCalled();
    });

    // A dry run always answers `planned`; `removed` here means the ack drifted
    // from the request, which is not a licence to offer the apply.
    it('keeps the apply button hidden when the preview is not planned', async () => {
      const drifted = removeAck(true);
      drifted.details.status = 'removed';
      mockApi.delete.mockResolvedValue({ data: drifted });
      wrapper = mountView();
      await flushPromises();

      await wrapper.find('[data-testid="remove-preview"]').trigger('click');
      await flushPromises();

      expect(wrapper.find('[data-testid="remove-plan"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="remove-button"]').exists()).toBe(false);
    });

    it('gates the apply on the retyped hostname, then deletes and returns to the list', async () => {
      mockApi.delete.mockImplementation((url: string) =>
        Promise.resolve({ data: removeAck(url.includes('dry_run=true')) })
      );
      wrapper = mountView();
      await flushPromises();

      // Preview first — the apply button only exists behind a `planned` plan.
      await wrapper.find('[data-testid="remove-preview"]').trigger('click');
      await flushPromises();

      await wrapper.find('[data-testid="remove-button"]').trigger('click');
      await flushPromises();

      expect(dialogSubmit(wrapper).attributes('disabled')).toBeDefined();
      await typeHostname(wrapper);

      await wrapper.find('form').trigger('submit');
      await flushPromises();

      // The apply MUST say dry_run=false — the endpoint defaults it to true.
      expect(mockApi.delete).toHaveBeenCalledWith(`${DETAIL_URL}?dry_run=false`, CONFIRM_HEADERS);
      expect(showMock).toHaveBeenCalledWith('web.admin.domains.actions.remove.success', 'success');
      expect(pushMock).toHaveBeenCalledWith({ name: 'AdminDomains' });
    });

    // The record is gone, so the view still returns to the list, but it must
    // not toast a clean removal while the provider sender identity may remain.
    it('warns instead of reporting success when the sender cleanup failed', async () => {
      mockApi.delete.mockImplementation((url: string) => {
        const dryRun = url.includes('dry_run=true');
        return Promise.resolve({ data: removeAck(dryRun, dryRun ? null : 'failed') });
      });
      wrapper = mountView();
      await flushPromises();

      await wrapper.find('[data-testid="remove-preview"]').trigger('click');
      await flushPromises();
      await wrapper.find('[data-testid="remove-button"]').trigger('click');
      await flushPromises();
      await dialogInput(wrapper).setValue(HOSTNAME);
      await wrapper.find('form').trigger('submit');
      await flushPromises();

      expect(showMock).toHaveBeenCalledWith(
        'web.admin.domains.actions.remove.senderCleanupFailed',
        'warning'
      );
      expect(showMock).not.toHaveBeenCalledWith(
        'web.admin.domains.actions.remove.success',
        'success'
      );
      expect(pushMock).toHaveBeenCalledWith({ name: 'AdminDomains' });
    });
  });

  describe('transfer (preview then typed-confirm)', () => {
    it('previews with dry_run=true and applies with dry_run=false', async () => {
      mockApi.post.mockImplementation((_url: string, body: { dry_run: boolean }) =>
        Promise.resolve({ data: transferAck(body.dry_run) })
      );
      wrapper = mountView();
      await flushPromises();

      await wrapper.find('[data-testid="transfer-toorg-input"]').setValue('org_new');
      await wrapper.find('[data-testid="transfer-preview"]').trigger('click');
      await flushPromises();

      expect(mockApi.post).toHaveBeenCalledWith(
        `${DETAIL_URL}/transfer`,
        { dry_run: true, to_org: 'org_new' },
        undefined
      );
      expect(wrapper.find('[data-testid="transfer-plan"]').text()).toContain('Globex');

      await wrapper.find('[data-testid="transfer-apply"]').trigger('click');
      await flushPromises();
      await typeHostname(wrapper);
      await wrapper.find('form').trigger('submit');
      await flushPromises();

      expect(mockApi.post).toHaveBeenCalledWith(
        `${DETAIL_URL}/transfer`,
        { dry_run: false, to_org: 'org_new' },
        CONFIRM_HEADERS
      );
      expect(showMock).toHaveBeenCalledWith(
        'web.admin.domains.actions.transfer.success',
        'success'
      );
    });
  });

  describe('repair (preview then typed-confirm)', () => {
    it('previews the plan and only offers the apply when repairs are planned', async () => {
      mockApi.post.mockImplementation((_url: string, body: { dry_run: boolean }) =>
        Promise.resolve({ data: repairAck(body.dry_run) })
      );
      wrapper = mountView();
      await flushPromises();

      expect(wrapper.find('[data-testid="repair-apply"]').exists()).toBe(false);

      await wrapper.find('[data-testid="repair-preview"]').trigger('click');
      await flushPromises();

      expect(mockApi.post).toHaveBeenCalledWith(
        `${DETAIL_URL}/repair`,
        { dry_run: true },
        undefined
      );
      expect(wrapper.find('[data-testid="repair-status"]').text()).toBe('planned');

      await wrapper.find('[data-testid="repair-apply"]').trigger('click');
      await flushPromises();
      await typeHostname(wrapper);
      await wrapper.find('form').trigger('submit');
      await flushPromises();

      expect(mockApi.post).toHaveBeenCalledWith(
        `${DETAIL_URL}/repair`,
        { dry_run: false },
        CONFIRM_HEADERS
      );
      expect(showMock).toHaveBeenCalledWith('web.admin.domains.actions.repair.success', 'success');
    });

    it('passes the org id only when the operator supplied one', async () => {
      mockApi.post.mockResolvedValue({ data: repairAck(true) });
      wrapper = mountView();
      await flushPromises();

      await wrapper.find('[data-testid="repair-orgid-input"]').setValue('org_rescue');
      await wrapper.find('[data-testid="repair-preview"]').trigger('click');
      await flushPromises();

      expect(mockApi.post).toHaveBeenCalledWith(
        `${DETAIL_URL}/repair`,
        { dry_run: true, org_id: 'org_rescue' },
        undefined
      );
    });
  });

  describe('validation strategy (preview then typed-confirm)', () => {
    function validation(overrides: Record<string, unknown> = {}) {
      return {
        strategy: {
          effective: 'approximated',
          source: 'install',
          override: null,
          stored: null,
          stored_ignored: false,
          install: 'approximated',
          install_allows_override: true,
          choices: ['approximated', 'caddy_on_demand'],
          ...overrides,
        },
        ownership: { verified: true, by_override: false, txt_pass_at: 1700000000 },
        routing: { resolving: true, vhost_status: null, vhost_fetch_failed_at: null },
        certificate: { ready: true },
      };
    }

    function payloadWithValidation(strategyOverrides: Record<string, unknown> = {}) {
      const payload = detailPayload({ verified: true, verification_state: 'verified' });
      return {
        ...payload,
        details: { ...payload.details, validation: validation(strategyOverrides) },
      };
    }

    function strategyAck(
      dryRun: boolean,
      status = dryRun ? 'planned' : 'changed',
      refused = false
    ) {
      return {
        shrimp: '',
        record: detailPayload().record,
        details: {
          status,
          refused,
          previous: null,
          requested: 'caddy_on_demand',
          effective_before: 'approximated',
          effective_after: 'caddy_on_demand',
          install_strategy: 'approximated',
          dry_run: dryRun,
        },
      };
    }

    it('renders the validation section above the DNS section', async () => {
      mockApi.get.mockResolvedValue({ data: payloadWithValidation() });
      wrapper = mountView();
      await flushPromises();

      const html = wrapper.html();
      const section = html.indexOf('data-testid="validation-section"');
      expect(section).toBeGreaterThan(-1);
      expect(section).toBeLessThan(html.indexOf('data-testid="dns-section"'));
    });

    it('previews with dry_run=true and applies with dry_run=false behind the typed token', async () => {
      mockApi.get.mockResolvedValue({ data: payloadWithValidation() });
      mockApi.post.mockImplementation((_url: string, body: { dry_run: boolean }) =>
        Promise.resolve({ data: strategyAck(body.dry_run) })
      );
      wrapper = mountView();
      await flushPromises();

      await wrapper.find('[data-testid="strategy-select"]').setValue('caddy_on_demand');
      await wrapper.find('[data-testid="strategy-preview"]').trigger('click');
      await flushPromises();

      expect(mockApi.post).toHaveBeenCalledWith(
        `${DETAIL_URL}/strategy`,
        { strategy: 'caddy_on_demand', dry_run: true },
        undefined
      );

      await wrapper.find('[data-testid="strategy-apply"]').trigger('click');
      await flushPromises();
      expect(dialogSubmit(wrapper).attributes('disabled')).toBeDefined();
      await typeHostname(wrapper);
      await wrapper.find('form').trigger('submit');
      await flushPromises();

      expect(mockApi.post).toHaveBeenCalledWith(
        `${DETAIL_URL}/strategy`,
        { strategy: 'caddy_on_demand', dry_run: false },
        CONFIRM_HEADERS
      );
      expect(showMock).toHaveBeenCalledWith(
        'web.admin.domains.validation.change.success',
        'success'
      );
      expect(wrapper.find('[data-testid="strategy-changed"]').exists()).toBe(true);
    });

    it('reports a refused apply as a warning, not a success', async () => {
      mockApi.get.mockResolvedValue({ data: payloadWithValidation() });
      mockApi.post.mockImplementation((_url: string, body: { dry_run: boolean }) =>
        Promise.resolve({
          data: body.dry_run ? strategyAck(true) : strategyAck(false, 'unconfirmed', true),
        })
      );
      wrapper = mountView();
      await flushPromises();

      await wrapper.find('[data-testid="strategy-select"]').setValue('caddy_on_demand');
      await wrapper.find('[data-testid="strategy-preview"]').trigger('click');
      await flushPromises();
      await wrapper.find('[data-testid="strategy-apply"]').trigger('click');
      await flushPromises();
      await dialogInput(wrapper).setValue(HOSTNAME);
      await wrapper.find('form').trigger('submit');
      await flushPromises();

      expect(showMock).toHaveBeenCalledWith(
        'web.admin.domains.validation.change.refusedShown',
        'warning'
      );
      expect(wrapper.find('[data-testid="strategy-changed"]').exists()).toBe(false);
      // The section keeps the refusal, in words, with the control that allows it.
      expect(wrapper.find('[data-testid="strategy-plan-message"]').text()).toBe(
        'web.admin.domains.validation.change.refusal.unconfirmed'
      );
      expect(wrapper.find('[data-testid="strategy-allow-unconfirmed"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="strategy-apply"]').exists()).toBe(false);
    });

    it('confirms a change of the stored value only in its own words', async () => {
      mockApi.get.mockResolvedValue({ data: payloadWithValidation() });
      mockApi.post.mockResolvedValue({
        data: {
          ...strategyAck(true),
          details: {
            ...strategyAck(true).details,
            requested: 'approximated',
            effective_after: 'approximated',
          },
        },
      });
      wrapper = mountView();
      await flushPromises();

      await wrapper.find('[data-testid="strategy-select"]').setValue('approximated');
      await wrapper.find('[data-testid="strategy-preview"]').trigger('click');
      await flushPromises();
      await wrapper.find('[data-testid="strategy-apply"]').trigger('click');
      await flushPromises();

      expect(wrapper.text()).toContain(
        'web.admin.domains.validation.change.confirmDescriptionStored'
      );
    });
  });
});
