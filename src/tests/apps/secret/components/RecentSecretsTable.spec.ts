// src/tests/apps/secret/components/RecentSecretsTable.spec.ts

import { mount, flushPromises } from '@vue/test-utils';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { ref, computed } from 'vue';
import { createTestingPinia } from '@pinia/testing';

import type { RecentSecretRecord } from '@/shared/composables/useRecentSecrets';
import type { LocalReceipt } from '@/types/ui/local-receipt';

// Create mock LocalReceipt for testing
const createMockLocalReceipt = (id: string): LocalReceipt => ({
  id,
  receiptExtid: `receipt-${id}`,
  receiptShortid: `rcpt-${id.slice(0, 4)}`,
  secretExtid: `secret-${id}`,
  secretShortid: `sec-${id.slice(0, 4)}`,
  shareDomain: 'example.com',
  hasPassphrase: false,
  ttl: 604800,
  createdAt: Date.now(),
});

// Create mock RecentSecretRecord from LocalReceipt
const createMockRecord = (id: string): RecentSecretRecord => {
  const message = createMockLocalReceipt(id);
  return {
    id,
    extid: `receipt-${id}`,
    shortid: `short-${id}`,
    secretExtid: `secret-${id}`,
    hasPassphrase: false,
    ttl: 604800,
    createdAt: new Date(),
    shareDomain: 'example.com',
    isPreviewed: false,
    isRevealed: false,
    isBurned: false,
    isExpired: false,
    isDestroyed: false,
    source: 'local',
    originalRecord: message,
  };
};

// Mock state refs
const mockRecords = ref<RecentSecretRecord[]>([createMockRecord('msg-1')]);
const mockHasRecords = computed(() => mockRecords.value.length > 0);
const mockWorkspaceMode = ref(false);
const mockIsLoading = ref(false);
const mockError = ref(null);
const mockIsAuthenticated = ref(false);

const mockToggleWorkspaceMode = vi.fn(() => {
  mockWorkspaceMode.value = !mockWorkspaceMode.value;
});

const mockClear = vi.fn(() => {
  mockRecords.value = [];
});

const mockFetch = vi.fn();
const mockRefreshStatuses = vi.fn();
const mockUpdateMemo = vi.fn();
const mockCurrentScope = computed(() => undefined);
const mockScopeLabel = computed(() => null);

// Mock useRecentSecrets composable
vi.mock('@/shared/composables/useRecentSecrets', () => ({
  useRecentSecrets: vi.fn(() => ({
    records: mockRecords,
    hasRecords: mockHasRecords,
    workspaceMode: mockWorkspaceMode,
    isLoading: mockIsLoading,
    error: mockError,
    isAuthenticated: mockIsAuthenticated,
    toggleWorkspaceMode: mockToggleWorkspaceMode,
    clear: mockClear,
    fetch: mockFetch,
    guestStorageFailed: ref(false),
    guestReadFailed: ref(false),
    guestDismissFailed: ref(false),
    refreshStatuses: mockRefreshStatuses,
    updateMemo: mockUpdateMemo,
    currentScope: mockCurrentScope,
    scopeLabel: mockScopeLabel,
  })),
}));

// Mock vue-i18n
vi.mock('vue-i18n', () => ({
  useI18n: vi.fn(() => ({
    t: vi.fn((key: string, params?: Record<string, unknown>) => {
      if (params) {
        return `${key} ${JSON.stringify(params)}`;
      }
      return key;
    }),
  })),
}));

// Stub SecretLinksTable component
const SecretLinksTableStub = {
  name: 'SecretLinksTable',
  template: '<div class="secret-links-table-stub" data-testid="secret-links-table"></div>',
  props: ['concealedMessages', 'ariaLabelledby'],
};

describe('RecentSecretsTable', () => {
  beforeEach(() => {
    mockRecords.value = [createMockRecord('msg-1')];
    mockWorkspaceMode.value = false;
    mockIsLoading.value = false;
    mockError.value = null;
    mockIsAuthenticated.value = false;
    mockToggleWorkspaceMode.mockClear();
    mockClear.mockClear();
    mockFetch.mockClear();
    mockRefreshStatuses.mockClear();
    mockUpdateMemo.mockClear();
  });

  afterEach(() => {
    vi.clearAllMocks();
  });

  async function mountComponent(props = {}, bootstrap = {}) {
    vi.resetModules();

    // Re-mock with current state
    vi.doMock('@/shared/composables/useRecentSecrets', () => ({
      useRecentSecrets: vi.fn(() => ({
        records: mockRecords,
        hasRecords: mockHasRecords,
        workspaceMode: mockWorkspaceMode,
        isLoading: mockIsLoading,
        error: mockError,
        isAuthenticated: mockIsAuthenticated,
        toggleWorkspaceMode: mockToggleWorkspaceMode,
        clear: mockClear,
        fetch: mockFetch,
        guestStorageFailed: ref(false),
        guestReadFailed: ref(false),
        guestDismissFailed: ref(false),
        refreshStatuses: mockRefreshStatuses,
        updateMemo: mockUpdateMemo,
        currentScope: mockCurrentScope,
        scopeLabel: mockScopeLabel,
      })),
    }));

    const { default: RecentSecretsTable } = await import(
      '@/apps/secret/components/RecentSecretsTable.vue'
    );

    return mount(RecentSecretsTable, {
      props: {
        ...props,
      },
      global: {
        plugins: [createTestingPinia({ createSpy: vi.fn, initialState: { bootstrap } })],
        stubs: {
          SecretLinksTable: SecretLinksTableStub,
        },
        mocks: {
          $t: (key: string) => key,
        },
      },
    });
  }

  describe('initialization', () => {
    it('calls fetch on mount', async () => {
      await mountComponent();
      await flushPromises();

      expect(mockFetch).toHaveBeenCalledOnce();
    });
  });

  describe('showWorkspaceModeToggle prop', () => {
    it('defaults to true', async () => {
      const wrapper = await mountComponent();
      await flushPromises();

      const checkbox = wrapper.find('input[type="checkbox"]');
      expect(checkbox.exists()).toBe(true);
    });

    it('shows checkbox when showWorkspaceModeToggle is true', async () => {
      const wrapper = await mountComponent({ showWorkspaceModeToggle: true });
      await flushPromises();

      const checkbox = wrapper.find('input[type="checkbox"]');
      expect(checkbox.exists()).toBe(true);
    });

    it('hides checkbox when showWorkspaceModeToggle is false', async () => {
      const wrapper = await mountComponent({ showWorkspaceModeToggle: false });
      await flushPromises();

      const checkbox = wrapper.find('input[type="checkbox"]');
      expect(checkbox.exists()).toBe(false);
    });

    it('hides workspace mode controls when showWorkspaceModeToggle is false', async () => {
      const wrapper = await mountComponent({ showWorkspaceModeToggle: false });
      await flushPromises();

      const labels = wrapper.findAll('label');
      const workspaceModeLabel = labels.find((l) =>
        l.text().includes('web.secrets.workspace_mode')
      );
      expect(workspaceModeLabel).toBeUndefined();
    });

    it('shows the workspace mode label when toggle is visible', async () => {
      const wrapper = await mountComponent({ showWorkspaceModeToggle: true });
      await flushPromises();

      const label = wrapper.find('label');
      expect(label.exists()).toBe(true);
      expect(label.text()).toContain('web.secrets.workspace_mode');
    });
  });

  // Creators then stay on the page either way, so the choice does nothing.
  it('hides the workspace mode toggle while the receipt page is turned off', async () => {
    const wrapper = await mountComponent(
      { showWorkspaceModeToggle: true },
      { ui: { enabled: true, capabilities: { receipt: false } } }
    );
    await flushPromises();

    expect(wrapper.find('input[type="checkbox"]').exists()).toBe(false);
    expect(wrapper.find('[data-testid="secret-links-table"]').exists()).toBe(true);
  });

  describe('checkbox functionality', () => {
    it('calls toggleWorkspaceMode when checkbox is changed', async () => {
      const wrapper = await mountComponent({ showWorkspaceModeToggle: true });
      await flushPromises();

      const checkbox = wrapper.find('input[type="checkbox"]');
      expect(checkbox.exists()).toBe(true);

      await checkbox.trigger('change');

      expect(mockToggleWorkspaceMode).toHaveBeenCalledOnce();
    });

    it('has title attribute for accessibility on label', async () => {
      const wrapper = await mountComponent({ showWorkspaceModeToggle: true });
      await flushPromises();

      const label = wrapper.find('label');
      expect(label.attributes('title')).toBe(
        'web.secrets.workspace_mode_description'
      );
    });

    it('checkbox reflects false workspaceMode state', async () => {
      mockWorkspaceMode.value = false;
      const wrapper = await mountComponent({ showWorkspaceModeToggle: true });
      await flushPromises();

      const checkbox = wrapper.find('input[type="checkbox"]');
      expect((checkbox.element as HTMLInputElement).checked).toBe(false);
    });
  });

  describe('section rendering', () => {
    it('renders section with proper aria-labelledby', async () => {
      const wrapper = await mountComponent();
      await flushPromises();

      const section = wrapper.find('section');
      expect(section.exists()).toBe(true);
      expect(section.attributes('aria-labelledby')).toBe('recent-secrets-heading');
    });

    it('renders heading with correct text', async () => {
      const wrapper = await mountComponent();
      await flushPromises();

      const heading = wrapper.find('h2');
      expect(heading.exists()).toBe(true);
      expect(heading.text()).toContain('web.LABELS.receipts');
    });

    it('shows items count when records exist', async () => {
      const wrapper = await mountComponent();
      await flushPromises();

      const html = wrapper.html();
      expect(html).toContain('web.LABELS.items_count');
    });

    it('renders dismiss button when not authenticated', async () => {
      mockIsAuthenticated.value = false;
      const wrapper = await mountComponent();
      await flushPromises();

      const dismissButton = wrapper.find('button[type="button"]');
      expect(dismissButton.exists()).toBe(true);
    });

    it('hides dismiss button when authenticated', async () => {
      mockIsAuthenticated.value = true;
      const wrapper = await mountComponent();
      await flushPromises();

      const dismissButton = wrapper.find('button[type="button"]');
      expect(dismissButton.exists()).toBe(false);
    });

    it('calls clear when dismiss button is clicked', async () => {
      mockIsAuthenticated.value = false;
      const wrapper = await mountComponent();
      await flushPromises();

      const dismissButton = wrapper.find('button[type="button"]');
      await dismissButton.trigger('click');

      expect(mockClear).toHaveBeenCalledOnce();
    });

    // In a live region every change inside a row would be read out.
    it('renders the child table outside any live region', async () => {
      const wrapper = await mountComponent();
      await flushPromises();

      const table = wrapper.get('[data-testid="secret-links-table"]');
      expect(table.element.closest('[aria-live], [role="status"]')).toBeNull();
      expect(wrapper.find('[aria-live]').exists()).toBe(false);
    });

    it('announces a changed item count from one status element', async () => {
      const wrapper = await mountComponent();
      await flushPromises();

      const status = wrapper.get('p.sr-only[role="status"][data-testid="recent-count-status"]');
      expect(status.text()).toBe('');

      mockRecords.value = [createMockRecord('msg-2'), createMockRecord('msg-1')];
      await flushPromises();
      expect(status.text()).toBe('web.LABELS.items_count {"count":2}');

      mockRecords.value = [];
      await flushPromises();
      // The same element: a status element has to exist before its text changes.
      expect(wrapper.get('[data-testid="recent-count-status"]').element).toBe(status.element);
      expect(status.text()).toBe('web.LABELS.items_count {"count":0}');
    });

    it('does not announce the list that arrives with the first load', async () => {
      mockRecords.value = [];
      // The first load fills the list while the mount hook is still waiting.
      mockFetch.mockImplementationOnce(async () => {
        mockRecords.value = [createMockRecord('msg-1'), createMockRecord('msg-2')];
      });
      const wrapper = await mountComponent();
      await flushPromises();

      expect(mockFetch).toHaveBeenCalledTimes(1);
      expect(wrapper.get('[data-testid="recent-count-status"]').text()).toBe('');
    });
  });

  describe('empty state', () => {
    it('still shows section heading when no records exist', async () => {
      mockRecords.value = [];

      const wrapper = await mountComponent();
      await flushPromises();

      // The heading is always visible regardless of record count
      const heading = wrapper.find('h2');
      expect(heading.exists()).toBe(true);
    });

    it('still renders the table container when empty', async () => {
      mockRecords.value = [];

      const wrapper = await mountComponent();
      await flushPromises();

      expect(wrapper.find('div[id^="recent-secrets-"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="secret-links-table"]').exists()).toBe(true);
    });
  });

  describe('data source filtering', () => {
    it('handles mixed source records without crashing', async () => {
      // Add API source record
      const apiRecord: RecentSecretRecord = {
        id: 'api-1',
        extid: 'api-receipt-1',
        shortid: 'api-short-1',
        secretExtid: 'api-secret-1',
        hasPassphrase: true,
        ttl: 3600,
        createdAt: new Date(),
        shareDomain: 'api.example.com',
        isPreviewed: true,
        isRevealed: false,
        isBurned: false,
        isExpired: false,
        isDestroyed: false,
        source: 'api',
        originalRecord: {} as LocalReceipt, // API records have receipt data
      };

      mockRecords.value = [createMockRecord('local-1'), apiRecord];

      const wrapper = await mountComponent();
      await flushPromises();

      expect(wrapper.find('[data-testid="secret-links-table"]').exists()).toBe(true);
    });
  });
});
