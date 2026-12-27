// src/tests/apps/workspace/billing/InvoiceList.spec.ts

import { mount, VueWrapper, flushPromises } from '@vue/test-utils';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { createPinia, setActivePinia } from 'pinia';
import InvoiceList from '@/apps/workspace/billing/InvoiceList.vue';
import { createTestI18n } from '@tests/setup';
import { nextTick } from 'vue';

// Mock HeadlessUI components (none used in this component, but keep for consistency)
vi.mock('@headlessui/vue', () => ({}));

// Mock OIcon component
vi.mock('@/shared/components/icons/OIcon.vue', () => ({
  default: {
    name: 'OIcon',
    template: '<span class="o-icon" :data-name="name" />',
    props: ['collection', 'name', 'class'],
  },
}));

// Mock BillingLayout component
vi.mock('@/shared/components/layout/BillingLayout.vue', () => ({
  default: {
    name: 'BillingLayout',
    template: '<div class="billing-layout"><slot /></div>',
  },
}));

// Mock BasicFormAlerts component
vi.mock('@/shared/components/forms/BasicFormAlerts.vue', () => ({
  default: {
    name: 'BasicFormAlerts',
    template: '<div class="form-alerts" data-testid="error-alert">{{ error }}</div>',
    props: ['error', 'success'],
  },
}));

// Mock vue-router with isNavigationFailure for classifyError
vi.mock('vue-router', () => ({
  useRouter: () => ({ push: vi.fn() }),
  useRoute: () => ({
    path: '/billing/org_ext_1/invoices',
    params: { extid: 'org_ext_1' },
    query: {},
  }),
  isNavigationFailure: () => false,
}));

// RouterLink stub component
const RouterLinkStub = {
  name: 'RouterLink',
  template: '<a class="router-link" :data-to="JSON.stringify(to)"><slot /></a>',
  props: ['to'],
};

// Mock BillingService
const mockListInvoices = vi.fn();

vi.mock('@/services/billing.service', () => ({
  BillingService: {
    listInvoices: (...args: unknown[]) => mockListInvoices(...args),
  },
}));

// Mock organizationStore
const mockOrganizations = vi.fn(() => [
  {
    objid: 'org_1', extid: 'org_ext_1', display_name: 'Test Org',
    description: null, owner_id: 'cust_1', contact_email: 'test@example.com',
    planid: 'identity_plus_v1', is_default: true,
    created: new Date('2024-01-01'), updated: new Date('2024-01-01'),
  },
]);
const mockFetchOrganizations = vi.fn();

vi.mock('@/shared/stores/organizationStore', () => ({
  useOrganizationStore: () => ({
    organizations: mockOrganizations(),
    fetchOrganizations: mockFetchOrganizations,
  }),
}));

// Test data
const mockInvoices = [
  {
    id: 'inv_123',
    number: 'INV-001',
    created: 1704067200, // Jan 1, 2024
    amount: 2900,
    currency: 'cad',
    status: 'paid',
    invoice_pdf: 'https://stripe.com/invoices/inv_123.pdf',
    hosted_invoice_url: 'https://invoice.stripe.com/inv_123',
  },
  {
    id: 'inv_456',
    number: 'INV-002',
    created: 1706745600, // Feb 1, 2024
    amount: 9900,
    currency: 'cad',
    status: 'pending',
    invoice_pdf: null,
    hosted_invoice_url: 'https://invoice.stripe.com/inv_456',
  },
  {
    id: 'inv_789',
    number: 'INV-003',
    created: 1709251200, // Mar 1, 2024
    amount: 5000,
    currency: 'cad',
    status: 'failed',
    invoice_pdf: null,
    hosted_invoice_url: null,
  },
];

const i18n = createTestI18n();

describe('InvoiceList', () => {
  let wrapper: VueWrapper;
  let pinia: ReturnType<typeof createPinia>;

  beforeEach(() => {
    pinia = createPinia();
    setActivePinia(pinia);
    vi.clearAllMocks();
    mockListInvoices.mockReset();
    mockFetchOrganizations.mockReset();
    mockOrganizations.mockReturnValue([
      {
        objid: 'org_1', extid: 'org_ext_1', display_name: 'Test Org',
        description: null, owner_id: 'cust_1', contact_email: 'test@example.com',
        planid: 'identity_plus_v1', is_default: true,
        created: new Date('2024-01-01'), updated: new Date('2024-01-01'),
      },
    ]);
  });

  afterEach(() => {
    if (wrapper) {
      wrapper.unmount();
    }
  });

  const mountComponent = async (waitForLoad = true) => {
    const component = mount(InvoiceList, {
      attachTo: document.body,
      global: {
        plugins: [i18n, pinia],
        stubs: {
          RouterLink: RouterLinkStub,
        },
      },
    });

    if (waitForLoad) {
      await flushPromises();
    }

    return component;
  };

  describe('Loading State', () => {
    it('renders loading state initially', async () => {
      let resolveInvoices: (value: unknown) => void;
      const pendingPromise = new Promise(resolve => {
        resolveInvoices = resolve;
      });
      mockListInvoices.mockReturnValueOnce(pendingPromise);

      wrapper = await mountComponent(false);
      await nextTick();

      // Should show the loading skeleton (busy status region with sr-only label)
      const skeleton = wrapper.find('[role="status"][aria-busy="true"]');
      expect(skeleton.exists()).toBe(true);
      expect(wrapper.text()).toContain('web.COMMON.loading');

      // Clean up
      resolveInvoices!({ invoices: [] });
      await nextTick();
    });
  });

  describe('Invoice Table Rendering', () => {
    it('displays invoice rows after load', async () => {
      mockListInvoices.mockResolvedValueOnce({ invoices: mockInvoices });
      wrapper = await mountComponent();

      const table = wrapper.find('table');
      expect(table.exists()).toBe(true);

      const rows = wrapper.findAll('tbody tr');
      expect(rows.length).toBe(3);
    });

    it('shows invoice number in table', async () => {
      mockListInvoices.mockResolvedValueOnce({ invoices: mockInvoices });
      wrapper = await mountComponent();

      expect(wrapper.text()).toContain('INV-001');
      expect(wrapper.text()).toContain('INV-002');
      expect(wrapper.text()).toContain('INV-003');
    });
  });

  describe('Empty State', () => {
    it('shows empty state when no invoices', async () => {
      mockListInvoices.mockResolvedValueOnce({ invoices: [] });
      wrapper = await mountComponent();

      expect(wrapper.text()).toContain('web.billing.invoices.no_invoices');
      // Should show the empty state icon
      const emptyIcon = wrapper.find('[data-name="document-text"]');
      expect(emptyIcon.exists()).toBe(true);
    });

    it('shows link to plans in empty state', async () => {
      mockListInvoices.mockResolvedValueOnce({ invoices: [] });
      wrapper = await mountComponent();

      // Check for the router-link element in the empty state
      const link = wrapper.find('a.router-link');
      expect(link.exists()).toBe(true);
      // Verify it links to Billing Plans route
      expect(link.attributes('data-to')).toContain('Billing Plans');
    });
  });

  describe('Currency Formatting', () => {
    it('shows whole yen alongside amounts received in cents', async () => {
      mockListInvoices.mockResolvedValueOnce({
        invoices: [
          { ...mockInvoices[0], currency: 'jpy', amount: 500 },
          { ...mockInvoices[1], currency: 'jpy', amount: 10 },
          { ...mockInvoices[2], currency: 'usd', amount: 500 },
        ],
      });
      wrapper = await mountComponent();

      const amounts = wrapper.findAll('tbody tr').map(row => row.get('td:nth-child(3)').text());
      expect(amounts).toEqual(['¥500', '¥10', '$5.00']);
    });

    it('formats invoice amount correctly', async () => {
      mockListInvoices.mockResolvedValueOnce({ invoices: mockInvoices });
      wrapper = await mountComponent();

      // $29.00 from 2900 cents
      expect(wrapper.text()).toContain('$29.00');
      // $99.00 from 9900 cents
      expect(wrapper.text()).toContain('$99.00');
      // $50.00 from 5000 cents
      expect(wrapper.text()).toContain('$50.00');
    });
  });

  describe('Status Badge Display', () => {
    it('shows invoice status badge with correct styling', async () => {
      mockListInvoices.mockResolvedValueOnce({ invoices: mockInvoices });
      wrapper = await mountComponent();

      // Check that status text is displayed
      expect(wrapper.text()).toContain('web.billing.invoices.paid');
      expect(wrapper.text()).toContain('web.billing.invoices.pending');
      expect(wrapper.text()).toContain('web.billing.invoices.failed');

      // Check for status badge classes
      const badges = wrapper.findAll('span.inline-flex');

      // Find paid badge (green)
      const paidBadge = badges.find(b => b.text() === 'web.billing.invoices.paid');
      expect(paidBadge?.classes()).toContain('bg-green-100');

      // Find pending badge (yellow)
      const pendingBadge = badges.find(b => b.text() === 'web.billing.invoices.pending');
      expect(pendingBadge?.classes()).toContain('bg-yellow-100');

      // Find failed badge (red)
      const failedBadge = badges.find(b => b.text() === 'web.billing.invoices.failed');
      expect(failedBadge?.classes()).toContain('bg-red-100');
    });
  });

  describe('Download Functionality', () => {
    it('shows download button when invoice_pdf is available', async () => {
      mockListInvoices.mockResolvedValueOnce({ invoices: mockInvoices });
      wrapper = await mountComponent();

      const downloadButtons = wrapper.findAll('button').filter(
        btn => btn.text().includes('web.billing.invoices.invoice_download')
      );
      // First two invoices have download URLs
      expect(downloadButtons.length).toBe(2);
    });

    it('shows dash when no download URL available', async () => {
      mockListInvoices.mockResolvedValueOnce({ invoices: mockInvoices });
      wrapper = await mountComponent();

      const rows = wrapper.findAll('tbody tr');
      // Third invoice has no download URL - should show dash
      const thirdRowLastCell = rows[2].findAll('td').at(-1);
      expect(thirdRowLastCell?.text()).toBe('-');
    });

    it('calls window.open when download button is clicked', async () => {
      mockListInvoices.mockResolvedValueOnce({ invoices: mockInvoices });
      const windowOpenSpy = vi.spyOn(window, 'open').mockImplementation(() => null);

      wrapper = await mountComponent();

      const downloadButton = wrapper.findAll('button').find(
        btn => btn.text().includes('web.billing.invoices.invoice_download')
      );
      await downloadButton?.trigger('click');

      expect(windowOpenSpy).toHaveBeenCalledWith(
        'https://stripe.com/invoices/inv_123.pdf',
        '_blank',
        'noopener,noreferrer'
      );

      windowOpenSpy.mockRestore();
    });
  });

  describe('Error Handling', () => {
    it('offers a reload instead of suggesting an upgrade when the request fails', async () => {
      mockListInvoices.mockRejectedValueOnce(new Error('Network error'));
      wrapper = await mountComponent();

      expect(wrapper.text()).not.toContain('web.billing.invoices.no_invoices');
      expect(wrapper.find('a.router-link').exists()).toBe(false);
      expect(wrapper.get('[role="alert"]').text()).toContain('Network error');
      expect(wrapper.get('button').text()).toBe('web.LABELS.reload');
    });

    it('does not treat a missing invoice list as a successful empty response', async () => {
      mockListInvoices.mockResolvedValueOnce({});
      wrapper = await mountComponent();

      expect(wrapper.text()).not.toContain('web.billing.invoices.no_invoices');
      expect(wrapper.get('[role="alert"]').text()).toContain('web.billing.invoices.load_error');
    });

    it('reloads once for the same workspace and focuses the recovered table', async () => {
      let resolveInvoices!: (value: unknown) => void;
      mockListInvoices
        .mockRejectedValueOnce(new Error('Network error'))
        .mockReturnValueOnce(new Promise(resolve => { resolveInvoices = resolve; }));
      wrapper = await mountComponent();

      const reload = wrapper.get<HTMLButtonElement>('button');
      reload.element.focus();
      await reload.trigger('click');
      expect(reload.attributes('aria-disabled')).toBe('true');
      await reload.trigger('click');
      expect(mockListInvoices.mock.calls).toEqual([['org_ext_1'], ['org_ext_1']]);
      expect(wrapper.text()).not.toContain('web.billing.invoices.no_invoices');

      resolveInvoices({ invoices: mockInvoices });
      await flushPromises();
      expect(wrapper.find('[role="alert"]').exists()).toBe(false);
      expect(wrapper.findAll('tbody tr')).toHaveLength(3);
      expect(document.activeElement).toBe(wrapper.get('table').element);
    });

    it('keeps Reload focused on failure, then focuses a confirmed empty result', async () => {
      mockListInvoices
        .mockRejectedValueOnce(new Error('Network error'))
        .mockRejectedValueOnce(new Error('Still unavailable'))
        .mockResolvedValueOnce({ invoices: [] });
      wrapper = await mountComponent();

      const reload = wrapper.get<HTMLButtonElement>('button');
      reload.element.focus();
      await reload.trigger('click');
      await flushPromises();
      expect(wrapper.get('[role="alert"]').text()).toContain('Still unavailable');
      expect(document.activeElement).toBe(reload.element);
      await reload.trigger('click');
      await flushPromises();
      expect(wrapper.find('[role="alert"]').exists()).toBe(false);
      expect(wrapper.get('h3').text()).toBe('web.billing.invoices.no_invoices');
      expect(document.activeElement).toBe(wrapper.get('h3').element);
    });

    it('uses extid from route params for API calls', async () => {
      // Component now uses route.params.extid instead of org store
      // This test verifies the API is called with the URL param
      mockListInvoices.mockResolvedValueOnce({ invoices: mockInvoices });
      wrapper = await mountComponent();

      // API should be called with extid from route params
      expect(mockListInvoices).toHaveBeenCalledWith('org_ext_1');
    });
  });

  describe('API Integration', () => {
    it('calls listInvoices with correct org extid', async () => {
      mockListInvoices.mockResolvedValueOnce({ invoices: mockInvoices });
      wrapper = await mountComponent();

      expect(mockListInvoices).toHaveBeenCalledWith('org_ext_1');
    });
  });
});
