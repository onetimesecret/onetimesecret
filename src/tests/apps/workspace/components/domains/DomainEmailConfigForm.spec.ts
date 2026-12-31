// src/tests/apps/workspace/components/domains/DomainEmailConfigForm.spec.ts
//
// Tests for DomainEmailConfigForm.vue covering:
// 1. Sender identity fields rendering
// 2. Event emissions (save, discard, delete)
// 3. Form validation (email format, required fields)
// 4. Delete confirmation flow
// 5. Accessibility attributes
//
// Custom mail sender model: users configure sender identity only.
// Provider credentials are resolved from installation-level configuration.

import { mount, VueWrapper, flushPromises } from '@vue/test-utils';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { createTestingPinia } from '@pinia/testing';
import { createTestI18n } from '@tests/setup';
import DomainEmailConfigForm from '@/apps/workspace/components/domains/DomainEmailConfigForm.vue';
import type { EmailConfigFormState } from '@/shared/composables/useEmailConfig';
import type { TestEmailConfigResponse } from '@/schemas/api/domains/responses/test-email-config';

// ─────────────────────────────────────────────────────────────────────────────
// Mocks
// ─────────────────────────────────────────────────────────────────────────────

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

// ─────────────────────────────────────────────────────────────────────────────
// i18n setup
// ─────────────────────────────────────────────────────────────────────────────

const i18n = createTestI18n();

// ─────────────────────────────────────────────────────────────────────────────
// Test Fixtures
// ─────────────────────────────────────────────────────────────────────────────

const emptyFormState: EmailConfigFormState = {
  from_name: '',
  from_address: '',
  reply_to: '',
  enabled: false,
};

const configuredFormState: EmailConfigFormState = {
  from_name: 'Acme Corp',
  from_address: 'noreply@acme.com',
  reply_to: 'support@acme.com',
  enabled: true,
};

// ─────────────────────────────────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────────────────────────────────

describe('DomainEmailConfigForm', () => {
  let wrapper: VueWrapper;
  let pinia: ReturnType<typeof createTestingPinia>;

  beforeEach(() => {
    pinia = createTestingPinia({
      createSpy: vi.fn,
      stubActions: false,
    });
    vi.clearAllMocks();
  });

  afterEach(() => {
    if (wrapper) {
      wrapper.unmount();
    }
  });

  const mountComponent = (props: Partial<{
    formState: EmailConfigFormState;
    isConfigured: boolean;
    isSaving: boolean;
    isDeleting: boolean;
    isTesting: boolean;
    hasUnsavedChanges: boolean;
    provider: string;
    testResult: TestEmailConfigResponse | null;
    testError: string;
    error: string;
    displayDomain: string;
    flexibleFromDomain: boolean;
  }> = {}) => mount(DomainEmailConfigForm, {
      props: {
        formState: props.formState ?? emptyFormState,
        isConfigured: props.isConfigured ?? false,
        isSaving: props.isSaving ?? false,
        isDeleting: props.isDeleting ?? false,
        isTesting: props.isTesting ?? false,
        hasUnsavedChanges: props.hasUnsavedChanges ?? false,
        provider: props.provider,
        testResult: props.testResult ?? null,
        testError: props.testError,
        error: props.error,
        displayDomain: props.displayDomain,
        flexibleFromDomain: props.flexibleFromDomain,
      },
      global: {
        plugins: [i18n, pinia],
      },
    });

  // The primary Save button now lives in the page header (DomainHeader). The
  // form no longer renders it; instead it emits `can-save` whenever save-ability
  // changes (valid + dirty + not busy). Assert on the latest emitted value.
  const lastCanSave = (w: VueWrapper): boolean | undefined =>
    w.emitted('can-save')?.at(-1)?.[0] as boolean | undefined;

  // ─────────────────────────────────────────────────────────────────────────
  // Sender identity fields
  // ─────────────────────────────────────────────────────────────────────────

  it('offers a read-only retry instead of acting on an unconfirmed sender', async () => {
    wrapper = mountComponent({
      formState: configuredFormState,
      isConfigured: true,
      hasUnsavedChanges: true,
    });
    await wrapper.setProps({ needsSaveCheck: true });
    expect(lastCanSave(wrapper)).toBe(false);
    await wrapper.get('form').trigger('submit');
    expect(wrapper.emitted('save')).toBeUndefined();
    const retry = wrapper.get('button[aria-describedby="sender-save-status"]');
    await retry.trigger('click');
    expect(wrapper.emitted('retry-save-check')).toHaveLength(1);
    await wrapper.setProps({ isSaving: true });
    expect(retry.attributes('disabled')).toBeDefined();
    await wrapper.setProps({ isSaving: false, needsSaveCheck: false });
    expect(lastCanSave(wrapper)).toBe(true);
  });

  describe('Sender identity fields', () => {
    it('renders all sender identity fields', () => {
      wrapper = mountComponent();

      const fromNameInput = wrapper.find('#email-from-name');
      const fromAddressInput = wrapper.find('#email-from-address');
      const replyToInput = wrapper.find('#email-reply-to');

      expect(fromNameInput.exists()).toBe(true);
      expect(fromAddressInput.exists()).toBe(true);
      expect(replyToInput.exists()).toBe(true);
    });

    it('populates sender fields from formState', () => {
      wrapper = mountComponent({ formState: configuredFormState });

      const fromNameInput = wrapper.find('#email-from-name');
      const fromAddressInput = wrapper.find('#email-from-address');
      const replyToInput = wrapper.find('#email-reply-to');

      expect((fromNameInput.element as HTMLInputElement).value).toBe('Acme Corp');
      expect((fromAddressInput.element as HTMLInputElement).value).toBe('noreply@acme.com');
      expect((replyToInput.element as HTMLInputElement).value).toBe('support@acme.com');
    });

    it('emits update:formState when from_name input changes', async () => {
      wrapper = mountComponent({ formState: configuredFormState });

      const fromNameInput = wrapper.find('#email-from-name');
      await fromNameInput.trigger('input');
      await flushPromises();

      expect(wrapper.emitted('update:formState')).toBeTruthy();
    });

    it('emits update:formState when from_address input changes', async () => {
      wrapper = mountComponent({ formState: configuredFormState });

      const fromAddressInput = wrapper.find('#email-from-address');
      await fromAddressInput.trigger('input');
      await flushPromises();

      expect(wrapper.emitted('update:formState')).toBeTruthy();
    });

    it('emits update:formState when reply_to input changes', async () => {
      wrapper = mountComponent({ formState: configuredFormState });

      const replyToInput = wrapper.find('#email-reply-to');
      await replyToInput.trigger('input');
      await flushPromises();

      expect(wrapper.emitted('update:formState')).toBeTruthy();
    });
  });

  // ─────────────────────────────────────────────────────────────────────────
  // Form events
  // ─────────────────────────────────────────────────────────────────────────

  describe('Form events', () => {
    it('emits save event on form submission when form is valid', async () => {
      wrapper = mountComponent({
        formState: configuredFormState,
        hasUnsavedChanges: true,
      });

      const form = wrapper.find('form');
      await form.trigger('submit.prevent');
      await flushPromises();

      expect(wrapper.emitted('save')).toBeTruthy();
    });

    it('does not emit save when form is invalid (missing required fields)', async () => {
      wrapper = mountComponent({
        formState: emptyFormState,
        hasUnsavedChanges: true,
      });

      const form = wrapper.find('form');
      await form.trigger('submit.prevent');
      await flushPromises();

      expect(wrapper.emitted('save')).toBeFalsy();
    });

    it('emits discard event when discard button is clicked', async () => {
      wrapper = mountComponent({
        formState: configuredFormState,
        hasUnsavedChanges: true,
      });

      const buttons = wrapper.findAll('button[type="button"]');
      const discardButton = buttons.find((b) => b.text().includes('web.domains.email.discard_changes'));
      expect(discardButton).toBeDefined();

      await discardButton!.trigger('click');

      expect(wrapper.emitted('discard')).toBeTruthy();
    });

    it('emits delete event after confirmation', async () => {
      wrapper = mountComponent({
        formState: configuredFormState,
        isConfigured: true,
      });

      // Click remove button to show confirmation
      const buttons = wrapper.findAll('button[type="button"]');
      const removeButton = buttons.find((b) => b.text().includes('web.COMMON.remove'));
      expect(removeButton).toBeDefined();
      await removeButton!.trigger('click');
      await flushPromises();

      // Click confirm delete button
      const confirmButtons = wrapper.findAll('button[type="button"]');
      const confirmButton = confirmButtons.find((b) => b.text().includes('web.COMMON.yes_delete'));
      expect(confirmButton).toBeDefined();
      await confirmButton!.trigger('click');
      await flushPromises();

      expect(wrapper.emitted('delete')).toBeTruthy();
    });

    it('emits update:formState when enabled toggle is clicked', async () => {
      wrapper = mountComponent({ formState: configuredFormState });

      const toggle = wrapper.find('[role="switch"]');
      await toggle.trigger('click');
      await flushPromises();

      const emitted = wrapper.emitted('update:formState');
      expect(emitted).toBeTruthy();
      // The toggle should flip the enabled value
      expect(emitted![0][0]).toMatchObject({ enabled: false });
    });
  });

  // ─────────────────────────────────────────────────────────────────────────
  // Form validation
  // ─────────────────────────────────────────────────────────────────────────

  describe('Form validation', () => {
    it('form is invalid when from_name is empty', async () => {
      wrapper = mountComponent({
        formState: {
          from_name: '',
          from_address: 'valid@example.com',
          reply_to: '',
          enabled: true,
        },
        hasUnsavedChanges: true,
      });

      const form = wrapper.find('form');
      await form.trigger('submit.prevent');
      await flushPromises();

      expect(wrapper.emitted('save')).toBeFalsy();
    });

    it('form is invalid when from_address is empty', async () => {
      wrapper = mountComponent({
        formState: {
          from_name: 'Acme Corp',
          from_address: '',
          reply_to: '',
          enabled: true,
        },
        hasUnsavedChanges: true,
      });

      const form = wrapper.find('form');
      await form.trigger('submit.prevent');
      await flushPromises();

      expect(wrapper.emitted('save')).toBeFalsy();
    });

    it('form is invalid when from_address is not a valid email', async () => {
      wrapper = mountComponent({
        formState: {
          from_name: 'Acme Corp',
          from_address: 'not-an-email',
          reply_to: '',
          enabled: true,
        },
        hasUnsavedChanges: true,
      });

      const form = wrapper.find('form');
      await form.trigger('submit.prevent');
      await flushPromises();

      expect(wrapper.emitted('save')).toBeFalsy();
    });

    it('form is invalid when reply_to is provided but not a valid email', async () => {
      wrapper = mountComponent({
        formState: {
          from_name: 'Acme Corp',
          from_address: 'valid@example.com',
          reply_to: 'invalid-reply',
          enabled: true,
        },
        hasUnsavedChanges: true,
      });

      const form = wrapper.find('form');
      await form.trigger('submit.prevent');
      await flushPromises();

      expect(wrapper.emitted('save')).toBeFalsy();
    });

    it('form is valid when reply_to is empty (optional field)', async () => {
      wrapper = mountComponent({
        formState: {
          from_name: 'Acme Corp',
          from_address: 'valid@example.com',
          reply_to: '',
          enabled: true,
        },
        hasUnsavedChanges: true,
      });

      const form = wrapper.find('form');
      await form.trigger('submit.prevent');
      await flushPromises();

      expect(wrapper.emitted('save')).toBeTruthy();
    });
  });

  // ─────────────────────────────────────────────────────────────────────────
  // Button states
  // ─────────────────────────────────────────────────────────────────────────

  describe('Button states', () => {
    it('can-save is false when there are no unsaved changes', () => {
      wrapper = mountComponent({
        formState: configuredFormState,
        hasUnsavedChanges: false,
      });

      expect(lastCanSave(wrapper)).toBe(false);
    });

    it('can-save is false when isSaving is true', () => {
      wrapper = mountComponent({
        formState: configuredFormState,
        hasUnsavedChanges: true,
        isSaving: true,
      });

      expect(lastCanSave(wrapper)).toBe(false);
    });

    it('can-save is true when there are valid unsaved changes', () => {
      wrapper = mountComponent({
        formState: configuredFormState,
        hasUnsavedChanges: true,
      });

      expect(lastCanSave(wrapper)).toBe(true);
    });

    it('discard button is hidden when no unsaved changes', () => {
      wrapper = mountComponent({
        formState: configuredFormState,
        hasUnsavedChanges: false,
      });

      const buttons = wrapper.findAll('button[type="button"]');
      const discardButton = buttons.find((b) => b.text().includes('web.domains.email.discard_changes'));
      expect(discardButton).toBeUndefined();
    });

    it('discard button is visible when there are unsaved changes', () => {
      wrapper = mountComponent({
        formState: configuredFormState,
        hasUnsavedChanges: true,
      });

      const buttons = wrapper.findAll('button[type="button"]');
      const discardButton = buttons.find((b) => b.text().includes('web.domains.email.discard_changes'));
      expect(discardButton).toBeDefined();
    });

    it('remove button is hidden when not configured', () => {
      wrapper = mountComponent({
        formState: configuredFormState,
        isConfigured: false,
      });

      const buttons = wrapper.findAll('button[type="button"]');
      const removeButton = buttons.find((b) => b.text().includes('web.COMMON.remove'));
      expect(removeButton).toBeUndefined();
    });

    it('remove button is visible when configured', () => {
      wrapper = mountComponent({
        formState: configuredFormState,
        isConfigured: true,
      });

      const buttons = wrapper.findAll('button[type="button"]');
      const removeButton = buttons.find((b) => b.text().includes('web.COMMON.remove'));
      expect(removeButton).toBeDefined();
    });
  });

  // ─────────────────────────────────────────────────────────────────────────
  // Delete confirmation
  // ─────────────────────────────────────────────────────────────────────────

  describe('Delete confirmation', () => {
    const action = (key: string) =>
      wrapper.findAll('button').find((button) => button.text().includes(`web.COMMON.${key}`))!;

    it('blocks header Update and form submission until removal is cancelled', async () => {
      wrapper = mountComponent({
        formState: configuredFormState,
        isConfigured: true,
        hasUnsavedChanges: true,
      });

      await action('remove').trigger('click');
      expect(lastCanSave(wrapper)).toBe(false);
      await wrapper.get('form').trigger('submit');
      expect(wrapper.emitted('save')).toBeUndefined();

      await action('word_cancel').trigger('click');
      expect(lastCanSave(wrapper)).toBe(true);
      await wrapper.get('form').trigger('submit');
      expect(wrapper.emitted('save')).toHaveLength(1);
    });

    it('disables an open confirmation if an update starts', async () => {
      wrapper = mountComponent({ formState: configuredFormState, isConfigured: true });
      await action('remove').trigger('click');
      await wrapper.setProps({ isSaving: true });

      expect(action('yes_delete').attributes('disabled')).toBeDefined();
      await action('yes_delete').trigger('click');
      expect(wrapper.emitted('delete')).toBeUndefined();
    });

    it.each([false, true])(
      'locks sender edits only during removal (flexible From address: %s)',
      async (flexibleFromDomain) => {
        wrapper = mountComponent({
          formState: configuredFormState,
          isConfigured: true,
          displayDomain: 'acme.com',
          flexibleFromDomain,
        });
        const fields = ['#email-from-name', '#email-from-address', '#email-reply-to', '#email-enabled'];
        const expectLocked = (locked: boolean) => {
          for (const field of fields) {
            expect(wrapper.get(field).element.matches(':disabled'), field).toBe(locked);
          }
        };

        await action('remove').trigger('click');
        expectLocked(false);
        await action('yes_delete').trigger('click');
        await wrapper.setProps({ isDeleting: true });
        expectLocked(true);
        expect(action('processing').attributes('disabled')).toBeDefined();

        await wrapper.setProps({ isDeleting: false });
        expectLocked(false);
        await wrapper.setProps({ isSaving: true });
        expectLocked(false);
      }
    );

    it('ignores form submission while removal is pending', async () => {
      wrapper = mountComponent({
        formState: configuredFormState,
        isConfigured: true,
        hasUnsavedChanges: true,
        isDeleting: true,
      });

      await wrapper.get('form').trigger('submit');
      expect(wrapper.emitted('save')).toBeUndefined();
    });

    it('shows confirmation text after clicking remove', async () => {
      wrapper = mountComponent({
        formState: configuredFormState,
        isConfigured: true,
      });

      const buttons = wrapper.findAll('button[type="button"]');
      const removeButton = buttons.find((b) => b.text().includes('web.COMMON.remove'));
      await removeButton!.trigger('click');
      await flushPromises();

      expect(wrapper.text()).toContain('web.domains.are_you_sure_you_want_to_remove_this_domain');
    });

    it('shows cancel button in confirmation state', async () => {
      wrapper = mountComponent({
        formState: configuredFormState,
        isConfigured: true,
      });

      const buttons = wrapper.findAll('button[type="button"]');
      const removeButton = buttons.find((b) => b.text().includes('web.COMMON.remove'));
      await removeButton!.trigger('click');
      await flushPromises();

      const cancelButton = wrapper.findAll('button[type="button"]').find((b) => b.text().includes('web.COMMON.word_cancel'));
      expect(cancelButton).toBeDefined();
    });

    it('hides confirmation after clicking cancel', async () => {
      wrapper = mountComponent({
        formState: configuredFormState,
        isConfigured: true,
      });

      // Show confirmation
      const buttons = wrapper.findAll('button[type="button"]');
      const removeButton = buttons.find((b) => b.text().includes('web.COMMON.remove'));
      await removeButton!.trigger('click');
      await flushPromises();

      // Click cancel
      const cancelButton = wrapper.findAll('button[type="button"]').find((b) => b.text().includes('web.COMMON.word_cancel'));
      await cancelButton!.trigger('click');
      await flushPromises();

      expect(wrapper.text()).not.toContain('web.domains.are_you_sure_you_want_to_remove_this_domain');
    });
  });

  // ─────────────────────────────────────────────────────────────────────────
  // Enabled toggle
  // ─────────────────────────────────────────────────────────────────────────

  describe('Enabled toggle', () => {
    it('renders the enabled toggle switch', () => {
      wrapper = mountComponent({ formState: configuredFormState });

      const toggle = wrapper.find('[role="switch"]');
      expect(toggle.exists()).toBe(true);
    });

    it('reflects the enabled state via aria-checked', () => {
      wrapper = mountComponent({
        formState: { ...configuredFormState, enabled: true },
      });

      const toggle = wrapper.find('[role="switch"]');
      expect(toggle.attributes('aria-checked')).toBe('true');
    });

    it('reflects the disabled state via aria-checked', () => {
      wrapper = mountComponent({
        formState: { ...configuredFormState, enabled: false },
      });

      const toggle = wrapper.find('[role="switch"]');
      expect(toggle.attributes('aria-checked')).toBe('false');
    });
  });

  // ─────────────────────────────────────────────────────────────────────────
  // Fields always editable (enabled toggle does not disable inputs)
  // ─────────────────────────────────────────────────────────────────────────

  describe('Fields always editable', () => {
    it('does not show a disabled notice banner when enabled is false', () => {
      wrapper = mountComponent({
        formState: { ...emptyFormState, enabled: false },
      });

      // The disabled-state banner (.bg-blue-50) was removed; fields are always editable
      const banner = wrapper.find('.bg-blue-50');
      expect(banner.exists()).toBe(false);
    });

    it('form inputs are never disabled regardless of enabled toggle', () => {
      wrapper = mountComponent({
        formState: { ...emptyFormState, enabled: false },
      });

      const fromNameInput = wrapper.find('#email-from-name');
      const fromAddressInput = wrapper.find('#email-from-address');
      const replyToInput = wrapper.find('#email-reply-to');

      expect(fromNameInput.attributes('disabled')).toBeUndefined();
      expect(fromAddressInput.attributes('disabled')).toBeUndefined();
      expect(replyToInput.attributes('disabled')).toBeUndefined();
    });

    it('does not apply opacity styling to form container', () => {
      wrapper = mountComponent({
        formState: { ...emptyFormState, enabled: false },
      });

      const formFieldsContainer = wrapper.find('.opacity-60');
      expect(formFieldsContainer.exists()).toBe(false);
    });

    it('toggle remains interactive when enabled is false', async () => {
      wrapper = mountComponent({
        formState: { ...emptyFormState, enabled: false },
      });

      const toggle = wrapper.find('[role="switch"]');
      await toggle.trigger('click');
      await flushPromises();

      const emitted = wrapper.emitted('update:formState');
      expect(emitted).toBeTruthy();
      // Should flip enabled to true
      expect(emitted![0][0]).toMatchObject({ enabled: true });
    });
  });

  // ─────────────────────────────────────────────────────────────────────────
  // Error display
  // ─────────────────────────────────────────────────────────────────────────

  describe('Error display', () => {
    it('shows error alert when error prop is provided', () => {
      wrapper = mountComponent({
        formState: configuredFormState,
        error: 'Something went wrong',
      });

      const alerts = wrapper.find('[data-testid="form-alerts"]');
      expect(alerts.exists()).toBe(true);
      expect(alerts.attributes('data-error')).toBe('Something went wrong');
    });

    it('hides error alert when no error prop', () => {
      wrapper = mountComponent({ formState: configuredFormState });

      const alerts = wrapper.find('[data-testid="form-alerts"]');
      expect(alerts.exists()).toBe(false);
    });
  });

  // ─────────────────────────────────────────────────────────────────────────
  // Accessibility
  // ─────────────────────────────────────────────────────────────────────────

  describe('Accessibility', () => {
    it('sender input fields have associated labels', () => {
      wrapper = mountComponent({ formState: configuredFormState });

      expect(wrapper.find('label[for="email-from-name"]').exists()).toBe(true);
      expect(wrapper.find('label[for="email-from-address"]').exists()).toBe(true);
      expect(wrapper.find('label[for="email-reply-to"]').exists()).toBe(true);
    });

    it('required fields are marked with asterisk', () => {
      wrapper = mountComponent({ formState: configuredFormState });

      const fromNameLabel = wrapper.find('label[for="email-from-name"]');
      const fromAddressLabel = wrapper.find('label[for="email-from-address"]');

      expect(fromNameLabel.text()).toContain('*');
      expect(fromAddressLabel.text()).toContain('*');
    });

    it('reply_to label does not have asterisk (optional field)', () => {
      wrapper = mountComponent({ formState: configuredFormState });

      const replyToLabel = wrapper.find('label[for="email-reply-to"]');
      expect(replyToLabel.text()).not.toContain('*');
    });

    it('enabled toggle has aria-describedby', () => {
      wrapper = mountComponent({ formState: configuredFormState });

      const toggle = wrapper.find('[role="switch"]');
      expect(toggle.attributes('aria-describedby')).toBe('email-enabled-hint');
    });

    it('has live region for status announcements', () => {
      wrapper = mountComponent({ formState: configuredFormState });

      const liveRegion = wrapper.find('[aria-live="polite"]');
      expect(liveRegion.exists()).toBe(true);
    });
  });

  // ─────────────────────────────────────────────────────────────────────────
  // Split input / flexible_from_domain entitlement
  // ─────────────────────────────────────────────────────────────────────────

  describe('Split input / flexible_from_domain', () => {
    it('shows split input when flexibleFromDomain=false and displayDomain is set', () => {
      wrapper = mountComponent({
        formState: { ...configuredFormState, from_address: 'sales@example.com' },
        displayDomain: 'example.com',
        flexibleFromDomain: false,
      });

      // The split container should render with the @domain suffix
      const domainSuffix = wrapper.findAll('span').find((s) => s.text().includes('@example.com'));
      expect(domainSuffix).toBeDefined();

      // No type="email" input should exist for from_address
      const emailInput = wrapper.find('#email-from-address');
      expect(emailInput.exists()).toBe(true);
      expect(emailInput.attributes('type')).toBe('text');
    });

    it('renders the pre-filled no-reply default as the split-input local part', () => {
      // End-to-end for the B1 default: buildDomainEmailDefaults produces
      // `no-reply@<domain>`, and the split-input getter surfaces just the local
      // part — so an operator sees "no-reply" ready to save, not the full address.
      wrapper = mountComponent({
        formState: { ...configuredFormState, from_address: 'no-reply@example.com' },
        displayDomain: 'example.com',
        flexibleFromDomain: false,
      });

      const localPartInput = wrapper.find('#email-from-address');
      expect((localPartInput.element as HTMLInputElement).value).toBe('no-reply');
    });

    it('shows full email input when flexibleFromDomain=true', () => {
      wrapper = mountComponent({
        formState: configuredFormState,
        displayDomain: 'example.com',
        flexibleFromDomain: true,
      });

      const fromAddressInput = wrapper.find('#email-from-address');
      expect(fromAddressInput.exists()).toBe(true);
      expect(fromAddressInput.attributes('type')).toBe('email');

      // No @example.com suffix span should exist
      const domainSuffix = wrapper.findAll('span').find((s) => s.text().includes('@example.com'));
      expect(domainSuffix).toBeUndefined();
    });

    it('shows full email input when displayDomain is empty', () => {
      wrapper = mountComponent({
        formState: configuredFormState,
        displayDomain: '',
        flexibleFromDomain: false,
      });

      const fromAddressInput = wrapper.find('#email-from-address');
      expect(fromAddressInput.exists()).toBe(true);
      expect(fromAddressInput.attributes('type')).toBe('email');
    });

    it('extracts local part from existing from_address in split mode', () => {
      wrapper = mountComponent({
        formState: {
          from_name: 'Test',
          from_address: 'hello@example.com',
          reply_to: '',
          enabled: true,
        },
        displayDomain: 'example.com',
        flexibleFromDomain: false,
      });

      const fromAddressInput = wrapper.find('#email-from-address');
      expect((fromAddressInput.element as HTMLInputElement).value).toBe('hello');
    });

    it('emits correct full email on split input change', async () => {
      wrapper = mountComponent({
        formState: {
          from_name: 'Test',
          from_address: '',
          reply_to: '',
          enabled: true,
        },
        displayDomain: 'example.com',
        flexibleFromDomain: false,
      });

      const fromAddressInput = wrapper.find('#email-from-address');
      // Simulate typing 'support' into the local part input
      const inputEl = fromAddressInput.element as HTMLInputElement;
      inputEl.value = 'support';
      await fromAddressInput.trigger('input');
      await flushPromises();

      const emitted = wrapper.emitted('update:formState');
      expect(emitted).toBeTruthy();
      // Find the emission with from_address (may not be first if other fields emit)
      const lastEmission = emitted![emitted!.length - 1][0] as EmailConfigFormState;
      expect(lastEmission.from_address).toBe('support@example.com');
    });

    it('save button is disabled when split mode local part is empty', () => {
      wrapper = mountComponent({
        formState: {
          from_name: 'Test',
          from_address: '',
          reply_to: '',
          enabled: true,
        },
        displayDomain: 'example.com',
        flexibleFromDomain: false,
        hasUnsavedChanges: true,
      });

      expect(lastCanSave(wrapper)).toBe(false);
    });

    const mountSplitForm = () => mountComponent({
      formState: { ...configuredFormState, from_address: 'sales@example.com' },
      displayDomain: 'example.com',
      hasUnsavedChanges: true,
    });

    // Mirror the page passing the edited address back to the form.
    const enterAddress = async (value: string, blur = true) => {
      const input = wrapper.get<HTMLInputElement>('#email-from-address');
      await input.setValue(value);
      const state = wrapper.emitted<[EmailConfigFormState]>('update:formState')!.at(-1)![0];
      await wrapper.setProps({ formState: state });
      if (blur) await input.trigger('blur');
      return { input, state };
    };

    it.each(['News+team@example.com', ' News+team@EXAMPLE.COM '])(
      'saves a complete matching address once when entering %s',
      async (value) => {
        wrapper = mountSplitForm();

        const { input, state } = await enterAddress(value);
        expect(state.from_address).toBe('News+team@example.com');
        expect(input.element.value).toBe('News+team');
        expect(lastCanSave(wrapper)).toBe(true);
        await wrapper.get('form').trigger('submit');
        expect(wrapper.emitted('save')).toHaveLength(1);
      }
    );

    it.each(['news@other.com', 'bad@part@example.com', 'news@example.com.au', 'news@'])(
      'keeps %s visible and blocks submission until corrected',
      async (value) => {
        wrapper = mountSplitForm();

        const { input, state } = await enterAddress(value);
        expect(state.from_address).toBe(value);
        expect(input.element.value).toBe(value);
        expect(input.attributes('aria-invalid')).toBe('true');
        expect(wrapper.get('#' + input.attributes('aria-describedby')).text()).toBe(
          'web.domains.email.from_address_domain_hint'
        );
        expect(lastCanSave(wrapper)).toBe(false);
        await wrapper.get('form').trigger('submit');
        expect(wrapper.emitted('save')).toBeUndefined();

        const corrected = await enterAddress('news');
        expect(corrected.state.from_address).toBe('news@example.com');
        expect(input.attributes('aria-invalid')).not.toBe('true');
        expect(lastCanSave(wrapper)).toBe(true);
      }
    );

    it('does not turn typing a longer domain into a change of prefix', async () => {
      wrapper = mountSplitForm();

      const { input } = await enterAddress('news@example.com', false);
      expect(input.element.value).toBe('news@example.com');
      expect(wrapper.find('#email-from-suffix').exists()).toBe(false);

      const longer = await enterAddress(input.element.value + '.au');
      expect(longer.state.from_address).toBe('news@example.com.au');
      expect(lastCanSave(wrapper)).toBe(false);
    });

    it('does not silently remove a space while typing the prefix', async () => {
      wrapper = mountSplitForm();

      const { input } = await enterAddress('news ');
      expect(input.element.value).toBe('news ');
      expect(lastCanSave(wrapper)).toBe(false);
    });

    it('shows a saved sender from another domain until it is corrected', () => {
      wrapper = mountComponent({
        formState: configuredFormState,
        displayDomain: 'example.com',
        hasUnsavedChanges: true,
      });

      expect(wrapper.get<HTMLInputElement>('#email-from-address').element.value).toBe(
        configuredFormState.from_address
      );
      expect(wrapper.find('#email-from-suffix').exists()).toBe(false);
      expect(lastCanSave(wrapper)).toBe(false);
    });

    it('save button is enabled when split mode local part is valid', () => {
      wrapper = mountComponent({
        formState: {
          from_name: 'Test',
          from_address: 'noreply@example.com',
          reply_to: '',
          enabled: true,
        },
        displayDomain: 'example.com',
        flexibleFromDomain: false,
        hasUnsavedChanges: true,
      });

      expect(lastCanSave(wrapper)).toBe(true);
    });

    // The following four cases exercise the emailSchema.safeParse path introduced
    // in the isFormValid refactor. The old guard only rejected empty or @-containing
    // local parts; the new guard rejects any local part that makes the composed
    // address fail z.string().email().

    it('save button is disabled when split mode local part contains a space', () => {
      wrapper = mountComponent({
        formState: {
          from_name: 'Test',
          from_address: 'hello world@example.com',
          reply_to: '',
          enabled: true,
        },
        displayDomain: 'example.com',
        flexibleFromDomain: false,
        hasUnsavedChanges: true,
      });

      expect(lastCanSave(wrapper)).toBe(false);
    });

    it('save button is disabled when split mode local part has a leading dot', () => {
      wrapper = mountComponent({
        formState: {
          from_name: 'Test',
          from_address: '.hello@example.com',
          reply_to: '',
          enabled: true,
        },
        displayDomain: 'example.com',
        flexibleFromDomain: false,
        hasUnsavedChanges: true,
      });

      // composed address '.hello@example.com' fails z.string().email()
      expect(lastCanSave(wrapper)).toBe(false);
    });

    it('save button is disabled when split mode local part has consecutive dots', () => {
      wrapper = mountComponent({
        formState: {
          from_name: 'Test',
          from_address: 'he..llo@example.com',
          reply_to: '',
          enabled: true,
        },
        displayDomain: 'example.com',
        flexibleFromDomain: false,
        hasUnsavedChanges: true,
      });

      // composed address 'he..llo@example.com' fails z.string().email()
      expect(lastCanSave(wrapper)).toBe(false);
    });

    it('save button is disabled when split mode local part has a trailing dot', () => {
      wrapper = mountComponent({
        formState: {
          from_name: 'Test',
          from_address: 'hello.@example.com',
          reply_to: '',
          enabled: true,
        },
        displayDomain: 'example.com',
        flexibleFromDomain: false,
        hasUnsavedChanges: true,
      });

      // composed address 'hello.@example.com' fails z.string().email()
      expect(lastCanSave(wrapper)).toBe(false);
    });
  });
});
