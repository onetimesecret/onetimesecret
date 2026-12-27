// src/tests/apps/workspace/components/forms/PrivacyOptionsBar.spec.ts

//
// Note: Workspace mode toggle tests moved to WorkspaceSecretForm.spec.ts
// as the toggle was relocated to be near the Create Link button.

import { createTestingPinia } from '@pinia/testing';
import { flushPromises, mount } from '@vue/test-utils';
import { ref } from 'vue';
import { afterEach, describe, expect, it, vi } from 'vitest';

const isMobile = ref(false);
vi.mock('@vueuse/core', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@vueuse/core')>()),
  useMediaQuery: () => isMobile,
}));

vi.mock('@/shared/composables/useDurationFormat', () => ({
  useDurationFormat: () => ({
    formatDuration: (seconds: number) => {
      if (seconds === 60) return '1 minute';
      if (seconds === 300) return '5 minutes';
      if (seconds === 604800) return '7 days';
      return `${seconds}s`;
    },
  }),
}));

// Mock vue-i18n
vi.mock('vue-i18n', () => ({
  useI18n: vi.fn(() => ({
    t: vi.fn((key: string) => key),
  })),
}));

// Stub OIcon component
const OIconStub = {
  name: 'OIcon',
  template: '<span class="icon-stub"></span>',
  props: ['collection', 'name'],
};

describe('PrivacyOptionsBar', () => {
  afterEach(() => {
    isMobile.value = false;
    vi.clearAllMocks();
  });

  async function mountComponent(props = {}, slots: Record<string, string> = {}) {
    const { default: PrivacyOptionsBar } =
      await import('@/apps/workspace/components/forms/PrivacyOptionsBar.vue');

    return mount(PrivacyOptionsBar, {
      props: {
        currentTtl: 604800,
        currentPassphrase: '',
        ...props,
      },
      slots,
      global: {
        plugins: [
          createTestingPinia({
            createSpy: vi.fn,
            initialState: {
              bootstrap: {
                secret_options: {
                  ttl_options: [60, 300, 604800],
                  passphrase: { minimum_length: 6 },
                },
              },
            },
          }),
        ],
        stubs: {
          OIcon: OIconStub,
          Teleport: true,
        },
        mocks: {
          $t: (key: string) => key,
        },
      },
    });
  }

  // Note: Workspace mode toggle tests removed - toggle moved to WorkspaceSecretForm

  it('shows the remembered lifetime and subsequent choices on the closed mobile button', async () => {
    isMobile.value = true;
    const wrapper = await mountComponent({ currentTtl: 300 });
    const trigger = wrapper.get('button');

    expect(trigger.text()).toContain('web.COMMON.secret_privacy_options');
    expect(trigger.text()).toContain('5 minutes');

    await wrapper.setProps({ currentTtl: 604800 });
    expect(trigger.text()).toContain('7 days');
    expect(trigger.text()).not.toContain('5 minutes');

    await wrapper.setProps({ currentTtl: 60 });
    expect(trigger.text()).toContain('1 minute');
    expect(trigger.text()).not.toContain('7 days');
  });

  describe('TTL dropdown', () => {
    it('displays the formatted TTL value', async () => {
      const wrapper = await mountComponent({ currentTtl: 604800 });
      await flushPromises();

      const buttons = wrapper.findAll('button');
      const ttlButton = buttons[0]; // First button is TTL

      expect(ttlButton.text()).toContain('7 days');
    });

    it('opens dropdown when TTL chip is clicked', async () => {
      const wrapper = await mountComponent();
      await flushPromises();

      // Click to open dropdown (first button is TTL ListboxButton)
      const buttons = wrapper.findAll('button');
      const ttlButton = buttons[0];
      await ttlButton.trigger('click');
      await flushPromises();

      // Headless UI Listbox adds aria-expanded="true" when open
      expect(ttlButton.attributes('aria-expanded')).toBe('true');

      // ListboxOptions should now be visible (has .absolute.bottom-full classes)
      const dropdown = wrapper.find('[role="listbox"]');
      expect(dropdown.exists()).toBe(true);
    });

    it('closes TTL dropdown when passphrase chip is clicked', async () => {
      const wrapper = await mountComponent();
      await flushPromises();

      const buttons = wrapper.findAll('button');
      const ttlButton = buttons[0];
      const passphraseButton = buttons.find((btn) =>
        btn.text().includes('web.COMMON.secret_passphrase')
      );

      // Open TTL dropdown
      await ttlButton.trigger('click');
      await flushPromises();
      expect(ttlButton.attributes('aria-expanded')).toBe('true');

      // Click passphrase to close TTL and open passphrase
      await passphraseButton?.trigger('click');
      await flushPromises();

      // TTL dropdown should be closed (passphrase input opens instead)
      const input = wrapper.find('input[type="password"]');
      expect(input.exists()).toBe(true);
    });
  });

  describe('passphrase chip', () => {
    it('displays passphrase label', async () => {
      const wrapper = await mountComponent();
      await flushPromises();

      const buttons = wrapper.findAll('button');
      const passphraseButton = buttons.find((btn) =>
        btn.text().includes('web.COMMON.secret_passphrase')
      );

      expect(passphraseButton?.exists()).toBe(true);
    });

    it('opens passphrase input when passphrase chip is clicked', async () => {
      const wrapper = await mountComponent();
      await flushPromises();

      // Click passphrase chip to open input
      const buttons = wrapper.findAll('button');
      const passphraseButton = buttons.find((btn) =>
        btn.text().includes('web.COMMON.secret_passphrase')
      );
      await passphraseButton?.trigger('click');
      await flushPromises();

      // Input should now be visible
      const input = wrapper.find('input[type="password"]');
      expect(input.exists()).toBe(true);
    });

    it('shows passphrase visibility toggle button', async () => {
      const wrapper = await mountComponent();
      await flushPromises();

      // Open passphrase input
      const buttons = wrapper.findAll('button');
      const passphraseButton = buttons.find((btn) =>
        btn.text().includes('web.COMMON.secret_passphrase')
      );
      await passphraseButton?.trigger('click');
      await flushPromises();

      // Find the visibility toggle button (it has eye icon)
      const toggleButton = wrapper.find('[aria-label="web.COMMON.show_password"]');
      expect(toggleButton.exists()).toBe(true);
    });
  });

  describe('trailing slot', () => {
    it('renders slot content in its own right-aligned group', async () => {
      const wrapper = await mountComponent(
        {},
        { trailing: '<button data-testid="extra-chip">Extra</button>' }
      );
      await flushPromises();

      const chip = wrapper.find('[data-testid="extra-chip"]');
      expect(chip.exists()).toBe(true);
      expect(chip.element.parentElement?.classList.contains('ml-auto')).toBe(true);
    });

    it('renders no empty group without slot content', async () => {
      const wrapper = await mountComponent();
      await flushPromises();

      expect(wrapper.find('.ml-auto').exists()).toBe(false);
    });
  });
});
