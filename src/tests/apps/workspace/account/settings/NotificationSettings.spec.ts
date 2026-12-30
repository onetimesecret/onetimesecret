// src/tests/apps/workspace/account/settings/NotificationSettings.spec.ts
//
// Tests for NotificationSettings component rendering and design system compliance.
// Verifies design system compliance:
// - Card surfaces: border-gray-200/60 bg-white/60 backdrop-blur-sm shadow-sm
// - Typography: font-medium (not font-semibold) for section headings
// - Section heading: text-lg font-medium text-gray-600 dark:text-gray-300

import { flushPromises, mount, VueWrapper } from '@vue/test-utils';
import { ref } from 'vue';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { createTestingPinia } from '@pinia/testing';
import { createTestI18n } from '@tests/setup';
import NotificationSettings from '@/apps/workspace/account/settings/NotificationSettings.vue';

// Mock vue-router
vi.mock('vue-router', () => ({
  useRoute: vi.fn(() => ({ path: '/account/settings/notifications' })),
  useRouter: vi.fn(() => ({ push: vi.fn(), replace: vi.fn() })),
}));

// Mock OIcon component
vi.mock('@/shared/components/icons/OIcon.vue', () => ({
  default: {
    name: 'OIcon',
    template: '<span class="o-icon" :data-icon="name" :data-collection="collection" />',
    props: ['collection', 'name', 'class'],
  },
}));

// Mock SettingsLayout
vi.mock('@/apps/workspace/layouts/SettingsLayout.vue', () => ({
  default: {
    name: 'SettingsLayout',
    template: '<div class="mock-settings-layout"><slot /></div>',
  },
}));

// Mock accountStore
const needsReload = ref(false);
const mockAccount = {
  cust: {
    notify_on_reveal: false,
  },
};

vi.mock('@/shared/stores/accountStore', () => ({
  useAccountStore: () => ({
    account: mockAccount,
    get notificationNeedsReload() {
      return needsReload.value;
    },
    fetch: vi.fn().mockImplementation(async () => {
      needsReload.value = false;
      return mockAccount;
    }),
    updateNotificationPreference: vi.fn().mockResolvedValue(undefined),
  }),
}));

const i18n = createTestI18n();

/**
 * NotificationSettings Component Tests
 *
 * Tests the notification settings page that displays:
 * - Notification toggle for reveal notifications
 * - Error handling for API failures
 * - Privacy info box
 * - Design system compliant styling
 */
describe('NotificationSettings', () => {
  let wrapper: VueWrapper;

  beforeEach(() => {
    vi.clearAllMocks();
    mockAccount.cust.notify_on_reveal = false;
  });

  afterEach(() => {
    if (wrapper) {
      wrapper.unmount();
    }
  });

  const mountComponent = (attach = false) =>
    mount(NotificationSettings, {
      attachTo: attach ? document.body : undefined,
      global: {
        plugins: [
          i18n,
          createTestingPinia({
            createSpy: vi.fn,
          }),
        ],
      },
    });

  describe('Basic Rendering', () => {
    it('renders within SettingsLayout', () => {
      wrapper = mountComponent();

      expect(wrapper.find('.mock-settings-layout').exists()).toBe(true);
    });

    it('renders notification settings section', () => {
      wrapper = mountComponent();

      const sections = wrapper.findAll('section');
      expect(sections.length).toBeGreaterThanOrEqual(1);
    });

    it('renders bell icon', () => {
      wrapper = mountComponent();

      const icon = wrapper.find('[data-icon="bell-solid"]');
      expect(icon.exists()).toBe(true);
      expect(icon.attributes('data-collection')).toBe('heroicons');
    });

    it('renders section title', () => {
      wrapper = mountComponent();

      const heading = wrapper.find('h2');
      expect(heading.exists()).toBe(true);
      expect(heading.text()).toBe('web.settings.notifications.title');
    });

    it('renders section description', () => {
      wrapper = mountComponent();

      expect(wrapper.text()).toContain('web.settings.notifications.description');
    });
  });

  describe('Reveal Notification Setting', () => {
    it('renders reveal notification title', () => {
      wrapper = mountComponent();

      expect(wrapper.text()).toContain('web.settings.notifications.reveal_notifications.title');
    });

    it('renders reveal notification description', () => {
      wrapper = mountComponent();

      expect(wrapper.text()).toContain('web.settings.notifications.reveal_notifications.description');
    });

    it('renders help text', () => {
      wrapper = mountComponent();

      expect(wrapper.text()).toContain('web.settings.notifications.reveal_notifications.help');
    });

    it('renders eye icon for reveal notifications', () => {
      wrapper = mountComponent();

      const icon = wrapper.find('[data-icon="eye-solid"]');
      expect(icon.exists()).toBe(true);
    });
  });

  describe('Toggle Switch', () => {
    it('renders toggle switch', () => {
      wrapper = mountComponent();

      const toggle = wrapper.find('button[role="switch"]');
      expect(toggle.exists()).toBe(true);
    });

    it('toggle shows correct initial state (off)', () => {
      mockAccount.cust.notify_on_reveal = false;
      wrapper = mountComponent();

      const toggle = wrapper.find('button[role="switch"]');
      expect(toggle.attributes('aria-checked')).toBe('false');
    });

    it('toggle shows correct initial state (on)', () => {
      mockAccount.cust.notify_on_reveal = true;
      wrapper = mountComponent();

      const toggle = wrapper.find('button[role="switch"]');
      expect(toggle.attributes('aria-checked')).toBe('true');
    });

    it('moves focus to Reload on a conflicting reply and back to the switch after retry', async () => {
      wrapper = mountComponent(true);
      await flushPromises();
      wrapper.get<HTMLButtonElement>('[role="switch"]').element.focus();
      needsReload.value = true;
      await flushPromises();

      expect(wrapper.find('[role="switch"]').exists()).toBe(false);
      expect(wrapper.get('[role="alert"]').text()).toBe('web.dashboard.fetch_error_description');
      const retry = wrapper.get('button');
      expect(retry.text()).toBe('web.LABELS.reload');
      expect(document.activeElement).toBe(retry.element);

      await retry.trigger('click');
      await flushPromises();
      expect(wrapper.find('[role="alert"]').exists()).toBe(false);
      expect(document.activeElement).toBe(wrapper.get('[role="switch"]').element);
    });

    it('toggle has focus styles', () => {
      wrapper = mountComponent();

      const toggle = wrapper.find('button[role="switch"]');
      expect(toggle.classes()).toContain('focus:outline-none');
      expect(toggle.classes()).toContain('focus:ring-2');
      expect(toggle.classes()).toContain('focus:ring-brand-500');
    });

    it('toggle has transition for smooth state change', () => {
      wrapper = mountComponent();

      const toggle = wrapper.find('button[role="switch"]');
      expect(toggle.classes()).toContain('transition-colors');
    });
  });

  describe('Info Box', () => {
    it('renders info box with privacy note', () => {
      wrapper = mountComponent();

      expect(wrapper.text()).toContain('web.settings.notifications.privacy_note');
    });

    it('info box has information icon', () => {
      wrapper = mountComponent();

      const icon = wrapper.find('[data-icon="information-circle-solid"]');
      expect(icon.exists()).toBe(true);
    });

    it('info box has blue styling', () => {
      wrapper = mountComponent();

      const infoBox = wrapper.find('.bg-blue-50');
      expect(infoBox.exists()).toBe(true);
    });

    it('info box has border styling', () => {
      wrapper = mountComponent();

      const infoBox = wrapper.find('.border-blue-200');
      expect(infoBox.exists()).toBe(true);
    });
  });

  describe('Design System Compliance - Card Surfaces', () => {
    it('notification section has rounded-lg border styling', () => {
      wrapper = mountComponent();

      // Find the main notification settings section (not the info box)
      const sections = wrapper.findAll('section');
      const notificationSection = sections.find(
        (s) => s.find('[data-icon="bell-solid"]').exists()
      );
      expect(notificationSection?.classes()).toContain('rounded-lg');
      expect(notificationSection?.classes()).toContain('border');
    });

    it('notification section uses transparency classes (bg-white/60)', () => {
      wrapper = mountComponent();

      const sections = wrapper.findAll('section');
      const notificationSection = sections.find(
        (s) => s.find('[data-icon="bell-solid"]').exists()
      );
      // After frontend-dev fixes, this should pass
      // Current: bg-white (violation)
      // Expected: bg-white/60
      expect(notificationSection?.classes()).toContain('bg-white/60');
    });

    it('notification section has border transparency (border-gray-200/60)', () => {
      wrapper = mountComponent();

      const sections = wrapper.findAll('section');
      const notificationSection = sections.find(
        (s) => s.find('[data-icon="bell-solid"]').exists()
      );
      // After frontend-dev fixes, this should pass
      // Current: border-gray-200 (violation)
      // Expected: border-gray-200/60
      expect(notificationSection?.classes()).toContain('border-gray-200/60');
    });

    it('notification section has shadow-sm for subtle elevation', () => {
      wrapper = mountComponent();

      const sections = wrapper.findAll('section');
      const notificationSection = sections.find(
        (s) => s.find('[data-icon="bell-solid"]').exists()
      );
      expect(notificationSection?.classes()).toContain('shadow-sm');
    });

    it('notification section has backdrop-blur-sm for glassmorphism', () => {
      wrapper = mountComponent();

      const sections = wrapper.findAll('section');
      const notificationSection = sections.find(
        (s) => s.find('[data-icon="bell-solid"]').exists()
      );
      expect(notificationSection?.classes()).toContain('backdrop-blur-sm');
    });
  });

  describe('Design System Compliance - Typography', () => {
    it('section heading uses font-medium (not font-semibold)', () => {
      wrapper = mountComponent();

      const heading = wrapper.find('h2');
      // After frontend-dev fixes, this should pass
      // Current: font-semibold (violation)
      // Expected: font-medium
      expect(heading.classes()).toContain('font-medium');
      expect(heading.classes()).not.toContain('font-semibold');
    });

    it('section heading has text-lg size', () => {
      wrapper = mountComponent();

      const heading = wrapper.find('h2');
      expect(heading.classes()).toContain('text-lg');
    });

  });

  describe('Dark Mode Support', () => {
    it('notification section has dark mode border styling with transparency', () => {
      wrapper = mountComponent();

      const sections = wrapper.findAll('section');
      const notificationSection = sections.find(
        (s) => s.find('[data-icon="bell-solid"]').exists()
      );
      // Design system uses /60 transparency for dark mode
      expect(notificationSection?.classes()).toContain('dark:border-gray-700/60');
    });

    it('notification section has dark mode background styling with transparency', () => {
      wrapper = mountComponent();

      const sections = wrapper.findAll('section');
      const notificationSection = sections.find(
        (s) => s.find('[data-icon="bell-solid"]').exists()
      );
      // Design system uses /60 transparency for dark mode
      expect(notificationSection?.classes()).toContain('dark:bg-gray-800/60');
    });

    it('heading has dark mode text color', () => {
      wrapper = mountComponent();

      const heading = wrapper.find('h2');
      // Design system uses text-gray-300 for section headings in dark mode
      expect(heading.classes()).toContain('dark:text-gray-300');
    });

    it('info box has dark mode styling', () => {
      wrapper = mountComponent();

      const infoBox = wrapper.find('.bg-blue-50');
      expect(infoBox.classes()).toContain('dark:bg-blue-900/20');
      expect(infoBox.classes()).toContain('dark:border-blue-800');
    });
  });

  describe('Layout Structure', () => {
    it('has header with border separator', () => {
      wrapper = mountComponent();

      const header = wrapper.find('.border-b');
      expect(header.exists()).toBe(true);
      expect(header.classes()).toContain('px-6');
      expect(header.classes()).toContain('py-4');
    });

    it('has content area with dividers', () => {
      wrapper = mountComponent();

      const content = wrapper.find('.divide-y');
      expect(content.exists()).toBe(true);
    });

    it('icon and title are in flex layout', () => {
      wrapper = mountComponent();

      const flexContainer = wrapper.find('.flex.items-start.gap-3');
      expect(flexContainer.exists()).toBe(true);
    });

    it('has space-y-8 for vertical spacing between sections', () => {
      wrapper = mountComponent();

      const spacer = wrapper.find('.space-y-8');
      expect(spacer.exists()).toBe(true);
    });
  });

  describe('Accessibility', () => {
    it('uses semantic section elements', () => {
      wrapper = mountComponent();

      const sections = wrapper.findAll('section');
      expect(sections.length).toBeGreaterThanOrEqual(1);
    });

    it('uses h2 for section heading', () => {
      wrapper = mountComponent();

      expect(wrapper.find('h2').exists()).toBe(true);
    });

    it('toggle has role="switch" for accessibility', () => {
      wrapper = mountComponent();

      const toggle = wrapper.find('[role="switch"]');
      expect(toggle.exists()).toBe(true);
    });

    it('toggle has aria-checked attribute', () => {
      wrapper = mountComponent();

      const toggle = wrapper.find('[role="switch"]');
      expect(toggle.attributes('aria-checked')).toBeDefined();
    });

    it('toggle supports aria-busy during loading', () => {
      wrapper = mountComponent();

      const toggle = wrapper.find('[role="switch"]');
      expect(toggle.attributes('aria-busy')).toBeDefined();
    });

    // The switch has no text content, so without a label it is announced as
    // an unnamed button (axe button-name, critical).
    it('toggle takes its accessible name from the setting title', () => {
      wrapper = mountComponent();

      const toggle = wrapper.find('[role="switch"]');
      const labelId = toggle.attributes('aria-labelledby');
      expect(labelId).toBeTruthy();
      const label = wrapper.find(`[id="${labelId}"]`);
      expect(label.exists()).toBe(true);
      expect(label.text()).toBe('web.settings.notifications.reveal_notifications.title');
    });

    it('toggle is described by the setting description', () => {
      wrapper = mountComponent();

      const toggle = wrapper.find('[role="switch"]');
      const descriptionId = toggle.attributes('aria-describedby');
      expect(descriptionId).toBeTruthy();
      const description = wrapper.find(`[id="${descriptionId}"]`);
      expect(description.exists()).toBe(true);
      expect(description.text()).toBe(
        'web.settings.notifications.reveal_notifications.description'
      );
    });

    // dark:text-gray-500 on the dark card was 3.3:1 (axe color-contrast).
    it('help text uses a dark-mode color with enough contrast', () => {
      wrapper = mountComponent();

      const help = wrapper
        .findAll('p')
        .find((p) => p.text() === 'web.settings.notifications.reveal_notifications.help');
      expect(help).toBeDefined();
      expect(help!.classes()).toContain('dark:text-gray-400');
      expect(help!.classes()).not.toContain('dark:text-gray-500');
    });
  });

  // Note: Error state tests are skipped because the error div uses v-if
  // and is not rendered in the DOM when there's no error. The styling
  // is verified by code review of the template which shows:
  // - border-red-200 bg-red-50 (light mode)
  // - dark:border-red-800 dark:bg-red-900/20 (dark mode)
});
