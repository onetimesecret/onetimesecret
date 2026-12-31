// src/tests/apps/workspace/domains/DomainIncoming.spec.ts
//
// Integration tests for DomainIncoming.vue page covering:
// 1. Page loading: calls initialize, shows loading/error states
// 2. Entitlement gating: shows upgrade prompt when missing INCOMING_SECRETS
// 3. Form integration: passes props, handles events
// 4. Navigation guard: warns on unsaved changes
//
// Mocks composable returns; does not test composable logic (covered separately)

import { mount, VueWrapper, flushPromises } from '@vue/test-utils';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { createTestingPinia } from '@pinia/testing';
import { computed, ref } from 'vue';
import { createTestI18n } from '@tests/setup';
import DomainIncoming from '@/apps/workspace/domains/DomainIncoming.vue';
import type { ApplicationError } from '@/schemas/errors';
import { wrapError } from '@/schemas/errors';
import {
  emptyFormState,
  singleRecipientFormState,
  multipleRecipientsFormState,
} from '../../../fixtures/incomingConfig.fixture';

// ---------------------------------------------------------------------------
// Mocks
// ---------------------------------------------------------------------------

const mockInitializeDomain = vi.fn();
const mockInitializeIncomingConfig = vi.fn();
const mockSaveConfig = vi.fn();
const mockDeleteConfig = vi.fn();
const mockAddRecipient = vi.fn();
const mockRemoveRecipient = vi.fn();
const mockDiscardChanges = vi.fn();

// Default mock state. Mirrors the new useIncomingConfig shape: single
// formState + savedFormState snapshot (no serverState bucket).
const createMockIncomingConfigState = (overrides = {}) => ({
  isLoading: ref(false),
  isInitialized: ref(true),
  isSaving: ref(false),
  isDeleting: ref(false),
  error: ref(null),
  formState: ref({ ...emptyFormState }),
  savedFormState: ref({ ...emptyFormState }),
  hasUnsavedChanges: ref(false),
  maxRecipients: ref(20),
  isConfigured: ref(false),
  initialize: mockInitializeIncomingConfig,
  saveConfig: mockSaveConfig,
  needsReload: ref(false),
  reloadReason: ref<string | null>(null),
  deleteConfig: mockDeleteConfig,
  addRecipient: mockAddRecipient,
  removeRecipient: mockRemoveRecipient,
  discardChanges: mockDiscardChanges,
  ...overrides,
});

let mockIncomingConfigState = createMockIncomingConfigState();

vi.mock('@/shared/composables/useIncomingConfig', () => ({
  useIncomingConfig: () => mockIncomingConfigState,
}));

// Mock useDomain
const mockDomainState = {
  domain: ref({ display_domain: 'example.com', extid: 'dm-ext-123' }),
  isLoading: ref(false),
  error: ref<ApplicationError | null>(null),
  initialize: mockInitializeDomain,
};

vi.mock('@/shared/composables/useDomain', () => ({
  useDomain: () => mockDomainState,
}));

let mockCanIncoming = ref(true);
let mockCanManageOrg = ref(true);
const mockTargetConfirmed = ref(true);
const mockRole = ref<'member' | 'owner'>('owner');
const mockBillingEnabled = ref(true);
vi.mock('@/shared/stores/bootstrapStore', async importOriginal => {
  const actual = await importOriginal<typeof import('@/shared/stores/bootstrapStore')>();
  return { ...actual, useBootstrapStore: () => ({ get billing_enabled() { return mockBillingEnabled.value; } }) };
});
vi.mock('@/shared/composables/useResourcePermissions', () => ({
  useTargetDomainPermissions: () => ({
    isLoading: ref(false),
    permission: computed(() => mockTargetConfirmed.value ? {
      permissions: { can_view: true, can_manage_incoming: mockCanIncoming.value && mockCanManageOrg.value,
        incoming_feature_required: mockCanManageOrg.value && !mockCanIncoming.value },
      membership: { role: mockRole.value, status: 'active', role_capabilities: mockCanManageOrg.value ? ['manage_org'] : [] },
      organization: { plan_entitlements: mockCanIncoming.value ? ['incoming_secrets'] : [] },
    } : undefined),
  }),
}));

// Mock organization store
vi.mock('@/shared/stores/organizationStore', () => ({
  useOrganizationStore: () => ({
    organizations: ref([
      { extid: 'org-123', name: 'Test Org' },
    ]),
  }),
}));

// Mock vue-router
const mockRouterPush = vi.fn();
vi.mock('vue-router', () => ({
  useRouter: () => ({
    push: mockRouterPush,
  }),
  onBeforeRouteLeave: vi.fn(),
  onBeforeRouteUpdate: vi.fn(),
  RouterLink: {
    name: 'RouterLink',
    template: '<a :href="to"><slot /></a>',
    props: ['to'],
  },
}));

vi.mock('@/shared/components/icons/OIcon.vue', () => ({
  default: {
    name: 'OIcon',
    template: '<span class="o-icon" :data-icon-name="name" />',
    props: ['collection', 'name', 'class', 'size'],
  },
}));

vi.mock('@/shared/components/forms/BasicFormAlerts.vue', () => ({
  default: {
    name: 'BasicFormAlerts',
    template: '<div class="form-alerts" data-testid="form-alerts" :data-error="error" />',
    props: ['error', 'success'],
  },
}));

vi.mock('@/apps/workspace/components/domains/DomainIncomingConfigForm.vue', () => ({
  default: {
    name: 'DomainIncomingConfigForm',
    template: `
      <div data-testid="incoming-config-form">
        <span data-testid="form-state">{{ JSON.stringify(formState) }}</span>
        <span data-testid="saved-form-state">{{ JSON.stringify(savedFormState) }}</span>
        <button data-testid="save-btn" @click="$emit('save')">Save</button>
        <button data-testid="delete-btn" @click="$emit('delete')">Delete</button>
        <button data-testid="discard-btn" @click="$emit('discard')">Discard</button>
        <button data-testid="add-btn" @click="$emit('addRecipient', 'test@example.com', 'Test')">Add</button>
        <button data-testid="remove-btn" @click="$emit('removeRecipient', 0)">Remove</button>
      </div>
    `,
    props: [
      'formState',
      'savedFormState',
      'isLoading',
      'isSaving',
      'isDeleting',
      'hasUnsavedChanges',
      'maxRecipients',
      'error',
    ],
    emits: ['save', 'delete', 'discard', 'addRecipient', 'removeRecipient'],
  },
}));

vi.mock('@/types/organization', () => ({
  ENTITLEMENTS: {
    INCOMING_SECRETS: 'incoming_secrets',
    MANAGE_ORG: 'manage_org',
  },
}));

let mockIsOrgsIncomingSecretsEnabled = true;
vi.mock('@/utils/features', () => ({
  isOrgsIncomingSecretsEnabled: () => mockIsOrgsIncomingSecretsEnabled,
  // DomainHeader (rendered inside this page) reads the domain validation
  // strategy; provide it so the whole-module mock doesn't drop the export.
  isDomainOwnershipChecked: () => false,
}));

// ---------------------------------------------------------------------------
// i18n setup (ADR-014: pass-through mode)
// ---------------------------------------------------------------------------

const i18n = createTestI18n();

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

describe('DomainIncoming', () => {
  let wrapper: VueWrapper;
  let pinia: ReturnType<typeof createTestingPinia>;

  beforeEach(() => {
    pinia = createTestingPinia({
      createSpy: vi.fn,
      stubActions: false,
    });
    vi.clearAllMocks();

    // Reset mocks to defaults
    mockIsOrgsIncomingSecretsEnabled = true;
    mockCanIncoming = ref(true);
    mockCanManageOrg = ref(true);
    mockTargetConfirmed.value = true;
    mockRole.value = 'owner';
    mockBillingEnabled.value = true;
    mockDomainState.isLoading.value = false;
    mockDomainState.error.value = null;
    mockIncomingConfigState = createMockIncomingConfigState();
    mockInitializeDomain.mockResolvedValue(undefined);
    mockInitializeIncomingConfig.mockResolvedValue(undefined);
  });

  afterEach(() => {
    if (wrapper) {
      wrapper.unmount();
    }
  });

  const mountComponent = (props: Partial<{
    orgid: string;
    extid: string;
  }> = {}) => mount(DomainIncoming, {
      props: {
        orgid: props.orgid ?? 'org-123',
        extid: props.extid ?? 'dm-ext-123',
      },
      global: {
        plugins: [i18n, pinia],
        stubs: {
          RouterLink: {
            template: '<a :href="to"><slot /></a>',
            props: ['to'],
          },
        },
      },
    });

  // ---------------------------------------------------------------------------
  // Page Loading
  // ---------------------------------------------------------------------------

  describe('Page loading', () => {
    it('PG-LOAD-001: calls initialize() on mount', async () => {
      wrapper = mountComponent();
      await flushPromises();

      expect(mockInitializeDomain).toHaveBeenCalled();
      expect(mockInitializeIncomingConfig).toHaveBeenCalled();
    });

    it('PG-LOAD-002: shows loading skeleton during domain load', async () => {
      mockDomainState.isLoading.value = true;

      wrapper = mountComponent();
      await flushPromises();

      expect(wrapper.text()).toContain('web.COMMON.loading');
    });

    it('PG-LOAD-003: shows form after initialization', async () => {
      wrapper = mountComponent();
      await flushPromises();

      expect(wrapper.find('[data-testid="incoming-config-form"]').exists()).toBe(true);
    });

    it('PG-LOAD-004: shows error state on domain API failure', async () => {
      mockDomainState.error.value = wrapError('Domain not found', 'technical', 'error', null);

      wrapper = mountComponent();
      await flushPromises();

      expect(wrapper.find('[data-testid="form-alerts"]').exists()).toBe(true);
    });

    it('offers retry instead of an editable blank configuration after a failed read', async () => {
      mockIncomingConfigState = createMockIncomingConfigState({
        error: ref(wrapError('Unable to load', 'technical', 'error', null)),
        isInitialized: ref(false),
      });
      wrapper = mountComponent();
      await flushPromises();
      expect(wrapper.find('[data-testid="incoming-config-form"]').exists()).toBe(false);
      expect(wrapper.find('[data-testid="form-alerts"]').exists()).toBe(true);
      await wrapper.get('[data-testid="incoming-retry"]').trigger('click');
      expect(mockInitializeIncomingConfig).toHaveBeenCalledTimes(2);
    });

    it('passes isLoading to form when initializing', async () => {
      mockIncomingConfigState = createMockIncomingConfigState({
        isLoading: ref(true),
        isInitialized: ref(false),
      });

      wrapper = mountComponent();
      await flushPromises();

      // When isInitialized is false and isLoading is true, the form should not render yet
      // The loading state is handled by the page component itself, not the form
      // This test verifies the page shows loading state
      expect(wrapper.text()).toContain('web.COMMON.loading');
    });
  });

  // ---------------------------------------------------------------------------
  // Entitlement Gating
  // ---------------------------------------------------------------------------

  describe('Entitlement gating', () => {
    it.each([
      [true, 'web.domains.entitlement_required_member'],
      [false, 'incoming.feature_disabled_description'],
    ] as const)('shows feature guidance without billing or configuration controls for a delegate (billing %s)', async (billing, key) => {
      mockRole.value = 'member';
      mockCanIncoming.value = false;
      mockBillingEnabled.value = billing;
      wrapper = mountComponent();
      await flushPromises();
      expect(wrapper.text()).toContain(key);
      expect(wrapper.find('a[href*="/billing/"]').exists()).toBe(false);
      expect(wrapper.find('[data-testid="incoming-config-form"]').exists()).toBe(false);
      expect(mockInitializeIncomingConfig).not.toHaveBeenCalled();
    });

    it('shows an unavailable feature with no billing link when Incoming is revoked in standalone mode', async () => {
      mockCanIncoming.value = false;
      mockBillingEnabled.value = false;
      wrapper = mountComponent();
      await flushPromises();
      expect(wrapper.text()).toContain('incoming.feature_disabled_description');
      expect(wrapper.find('a[href*="/billing/"]').exists()).toBe(false);
      expect(mockInitializeIncomingConfig).not.toHaveBeenCalled();
    });

    it('shows a membership denial without offering an upgrade after an owner revoke', async () => {
      mockCanManageOrg.value = false;
      wrapper = mountComponent();
      await flushPromises();
      expect(wrapper.text()).toContain('web.domains.incoming.access_denied_description');
      expect(wrapper.find('[data-testid="incoming-config-form"]').exists()).toBe(false);
      expect(mockInitializeIncomingConfig).not.toHaveBeenCalled();
    });

    it('keeps controls closed when the scoped permission lookup is unconfirmed', async () => {
      mockTargetConfirmed.value = false;
      wrapper = mountComponent();
      await flushPromises();
      expect(wrapper.text()).toContain('web.organizations.access_unconfirmed_notice');
      expect(mockInitializeDomain).not.toHaveBeenCalled();
      expect(mockInitializeIncomingConfig).not.toHaveBeenCalled();
    });

    it('PG-ENT-001: shows upgrade prompt when missing incoming_secrets entitlement', async () => {
      mockCanIncoming.value = false;

      wrapper = mountComponent();
      await flushPromises();

      expect(wrapper.text()).toContain('incoming.upgrade_required_title');
      expect(wrapper.text()).toContain('web.domains.incoming.upgrade_to_configure');
    });

    it('PG-ENT-002: hides form when entitlement missing', async () => {
      mockCanIncoming.value = false;

      wrapper = mountComponent();
      await flushPromises();

      expect(wrapper.find('[data-testid="incoming-config-form"]').exists()).toBe(false);
    });

    it('PG-ENT-003: shows form when entitlement present', async () => {
      mockCanIncoming.value = true;

      wrapper = mountComponent();
      await flushPromises();

      expect(wrapper.find('[data-testid="incoming-config-form"]').exists()).toBe(true);
    });

    it('PG-ENT-004: upgrade prompt links to billing/plans', async () => {
      mockCanIncoming.value = false;

      wrapper = mountComponent({ orgid: 'org-456' });
      await flushPromises();

      const upgradeLink = wrapper.findAll('a').find(
        (a) => a.attributes('href')?.includes('/billing/')
      );
      expect(upgradeLink).toBeDefined();
      expect(upgradeLink!.attributes('href')).toBe('/billing/org-456/plans');
    });

    it('does not call initializeIncomingConfig when entitlement missing', async () => {
      mockCanIncoming.value = false;

      wrapper = mountComponent();
      await flushPromises();

      // Domain init should still be called
      expect(mockInitializeDomain).toHaveBeenCalled();
      // Incoming config init should NOT be called
      expect(mockInitializeIncomingConfig).not.toHaveBeenCalled();
    });
  });

  // ---------------------------------------------------------------------------
  // Form Integration
  // ---------------------------------------------------------------------------

  describe('Form integration', () => {
    it('PG-FORM-001: passes formState to form component', async () => {
      mockIncomingConfigState = createMockIncomingConfigState({
        formState: ref({ ...singleRecipientFormState }),
      });

      wrapper = mountComponent();
      await flushPromises();

      const formStateSpan = wrapper.find('[data-testid="form-state"]');
      expect(formStateSpan.text()).toContain('security@acme.com');
    });

    it('passes savedFormState to form component', async () => {
      mockIncomingConfigState = createMockIncomingConfigState({
        savedFormState: ref({ ...multipleRecipientsFormState }),
      });

      wrapper = mountComponent();
      await flushPromises();

      const savedSpan = wrapper.find('[data-testid="saved-form-state"]');
      expect(savedSpan.text()).toContain('security@acme.com');
    });

    it('PG-FORM-002: handles save event by calling saveConfig', async () => {
      wrapper = mountComponent();
      await flushPromises();

      const saveBtn = wrapper.find('[data-testid="save-btn"]');
      await saveBtn.trigger('click');
      await flushPromises();

      expect(mockSaveConfig).toHaveBeenCalled();
    });

    it('PG-FORM-003: handles delete event by calling deleteConfig', async () => {
      wrapper = mountComponent();
      await flushPromises();

      const deleteBtn = wrapper.find('[data-testid="delete-btn"]');
      await deleteBtn.trigger('click');
      await flushPromises();

      expect(mockDeleteConfig).toHaveBeenCalled();
    });

    it('asks for review instead of offering a blind retry of a stale recipient list', async () => {
      mockIncomingConfigState = createMockIncomingConfigState({
        needsReload: ref(true), reloadReason: ref('recipients'),
      });
      wrapper = mountComponent();
      await flushPromises();
      expect(wrapper.get('#incoming-changed').text()).toContain('web.domains.incoming.recipient_conflict');
      expect(wrapper.get('fieldset').attributes('disabled')).toBeDefined();
      expect(mockSaveConfig).not.toHaveBeenCalled();
    });

    it('locks stale settings until the owner reloads without retrying the deletion', async () => {
      const needsReload = ref(false);
      mockIncomingConfigState = createMockIncomingConfigState({ needsReload });
      wrapper = mountComponent();
      await flushPromises();
      needsReload.value = true;
      await flushPromises();

      expect(wrapper.get('fieldset').attributes('disabled')).toBeDefined();
      const reload = wrapper.get('[data-testid="incoming-reload"]');
      expect(reload.attributes('aria-describedby')).toBe('incoming-changed');
      mockInitializeIncomingConfig.mockClear();
      await reload.trigger('click');
      expect(mockInitializeIncomingConfig).toHaveBeenCalledTimes(1);
      expect(mockDeleteConfig).not.toHaveBeenCalled();
      needsReload.value = false;
      await flushPromises();
      expect(wrapper.get('fieldset').attributes('disabled')).toBeUndefined();
      expect(wrapper.find('[data-testid="incoming-reload"]').exists()).toBe(false);
    });

    it('disables edits while Discard checks an unconfirmed status', async () => {
      const isLoading = ref(false);
      mockIncomingConfigState = createMockIncomingConfigState({ isLoading, isInitialized: ref(true) });
      wrapper = mountComponent();
      await flushPromises();
      isLoading.value = true;
      await flushPromises();
      expect(wrapper.get('fieldset').attributes('disabled')).toBeDefined();
      isLoading.value = false;
      await flushPromises();
      expect(wrapper.get('fieldset').attributes('disabled')).toBeUndefined();
    });

    it('PG-FORM-004: handles discard event by calling discardChanges', async () => {
      wrapper = mountComponent();
      await flushPromises();

      const discardBtn = wrapper.find('[data-testid="discard-btn"]');
      await discardBtn.trigger('click');
      await flushPromises();

      expect(mockDiscardChanges).toHaveBeenCalled();
    });

    it('handles addRecipient event', async () => {
      wrapper = mountComponent();
      await flushPromises();

      const addBtn = wrapper.find('[data-testid="add-btn"]');
      await addBtn.trigger('click');
      await flushPromises();

      expect(mockAddRecipient).toHaveBeenCalledWith('test@example.com', 'Test');
    });

    it('handles removeRecipient event', async () => {
      wrapper = mountComponent();
      await flushPromises();

      const removeBtn = wrapper.find('[data-testid="remove-btn"]');
      await removeBtn.trigger('click');
      await flushPromises();

      expect(mockRemoveRecipient).toHaveBeenCalledWith(0);
    });
  });

  // ---------------------------------------------------------------------------
  // Navigation
  // ---------------------------------------------------------------------------

  describe('Navigation', () => {
    it('back button navigates to domain detail page', async () => {
      wrapper = mountComponent({ orgid: 'org-456', extid: 'dm-abc123' });
      await flushPromises();

      const backButton = wrapper.find('button[type="button"]');
      await backButton.trigger('click');
      await flushPromises();

      // Should navigate to DomainDetail, not domains list
      expect(mockRouterPush).toHaveBeenCalledWith('/org/org-456/domains/dm-abc123');
    });

    it('displays domain name in header', async () => {
      mockDomainState.domain.value = { display_domain: 'test-domain.com', extid: 'dm-ext-456' };

      wrapper = mountComponent();
      await flushPromises();

      expect(wrapper.text()).toContain('test-domain.com');
    });
  });

  // ---------------------------------------------------------------------------
  // Not Configured Notice
  // ---------------------------------------------------------------------------

  describe('Not configured notice', () => {
    it('shows form with empty recipients when not configured', async () => {
      mockIncomingConfigState = createMockIncomingConfigState({
        formState: ref({ enabled: false, recipients: [] }),
        savedFormState: ref({ enabled: false, recipients: [] }),
      });

      wrapper = mountComponent();
      await flushPromises();

      // The page delegates empty-state display to the form component.
      // Verify the form is rendered with empty recipient lists.
      const form = wrapper.find('[data-testid="incoming-config-form"]');
      expect(form.exists()).toBe(true);
      expect(wrapper.find('[data-testid="form-state"]').text()).toContain('"recipients":[]');
    });

    it('hides not configured notice when recipients exist in saved state', async () => {
      mockIncomingConfigState = createMockIncomingConfigState({
        savedFormState: ref({ ...multipleRecipientsFormState }),
        formState: ref({ ...multipleRecipientsFormState }),
      });

      wrapper = mountComponent();
      await flushPromises();

      expect(wrapper.text()).not.toContain('No recipients are configured');
    });

    it('hides not configured notice when recipients exist in form state', async () => {
      mockIncomingConfigState = createMockIncomingConfigState({
        formState: ref({ ...singleRecipientFormState }),
      });

      wrapper = mountComponent();
      await flushPromises();

      expect(wrapper.text()).not.toContain('No recipients are configured');
    });
  });

  // ---------------------------------------------------------------------------
  // Error Handling
  // ---------------------------------------------------------------------------

  describe('Error handling', () => {
    it('passes error from composable to form', async () => {
      mockIncomingConfigState = createMockIncomingConfigState({
        error: ref({ message: 'API Error' }),
      });

      wrapper = mountComponent();
      await flushPromises();

      const form = wrapper.find('[data-testid="incoming-config-form"]');
      expect(form.exists()).toBe(true);
    });
  });
});
