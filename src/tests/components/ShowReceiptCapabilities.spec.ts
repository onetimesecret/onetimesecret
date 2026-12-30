// src/tests/components/ShowReceiptCapabilities.spec.ts

import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { createTestingPinia } from '@pinia/testing';
import { afterEach, describe, it, expect, vi, beforeEach } from 'vitest';
import { nextTick, ref } from 'vue';
import CopyButton from '@/shared/components/ui/CopyButton.vue';
import ShowReceipt from '@/apps/secret/reveal/ShowReceipt.vue';
import BurnButtonForm from '@/apps/secret/components/receipt/BurnButtonForm.vue';
import { hasUnrecoverableContent } from '@/utils/unrecoverableContent';

// Default record/details represent an available (not destroyed/burned/revealed)
// receipt so that `isAvailable` is true and the Burn action section can render.
// Tests that need an unavailable receipt override the record before mounting.
// Every mounted ShowReceipt watches the shared detailsRef below for as long as
// it lives; unmount after each test so a later test sees only its own.
enableAutoUnmount(afterEach);

const recordRef = ref<Record<string, unknown> | null>(null);
const detailsRef = ref<Record<string, unknown> | null>(null);
const isLoadingRef = ref(false);

vi.mock('@/shared/composables/useReceipt', () => ({
  useReceipt: vi.fn(() => ({
    record: recordRef,
    details: detailsRef,
    isLoading: isLoadingRef,
    passphrase: ref(''),
    error: ref(null),
    isUnavailable: ref(false),
    canBurn: ref(true),
    fetch: vi.fn(),
    burn: vi.fn(),
    reset: vi.fn(),
  })),
}));

vi.mock('vue-i18n', () => ({
  useI18n: vi.fn(() => ({
    t: vi.fn((key: string) => key),
  })),
}));

const availableRecord = () => ({
  key: 'testkey',
  is_destroyed: false,
  is_burned: false,
  is_revealed: false,
  is_previewed: false,
});

const burnedRecord = () => ({
  ...availableRecord(),
  is_burned: true,
});

const baseDetails = () => ({
  show_secret: false,
  secret_value: null,
  show_recipients: false,
  has_passphrase: false,
});

const mountReceipt = (
  burnCapability: boolean | undefined,
  record: Record<string, unknown> = availableRecord()
) => {
  recordRef.value = record;
  detailsRef.value = baseDetails();
  isLoadingRef.value = false;

  const capabilities = burnCapability === undefined ? {} : { burn: burnCapability };

  return mount(ShowReceipt, {
    attachTo: document.body,
    props: { receiptIdentifier: 'testkey' },
    global: {
      plugins: [
        createTestingPinia({
          createSpy: vi.fn,
          initialState: {
            bootstrap: {
              ui: { capabilities },
            },
          },
        }),
      ],
      // Stub child components: BurnButtonForm is kept stubbed (not deep-rendered)
      // so the test asserts on the gated section rather than the child's own
      // internals (which call useReceipt and run timers).
      stubs: {
        BurnButtonForm: true,
        StatusBadge: true,
        TimelineDisplay: true,
        ReceiptFAQ: true,
        NeedHelpModal: true,
        OIcon: true,
        ReceiptSkeleton: true,
        UnknownReceipt: true,
      },
    },
  });
};

describe('ShowReceipt - burn capability gating', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  it('hides the Burn action when ui.capabilities.burn is false', async () => {
    const wrapper = mountReceipt(false);
    await nextTick();
    expect(wrapper.findComponent(BurnButtonForm).exists()).toBe(false);
  });

  it('shows the Burn action when ui.capabilities.burn is true', async () => {
    const wrapper = mountReceipt(true);
    await nextTick();
    expect(wrapper.findComponent(BurnButtonForm).exists()).toBe(true);
  });

  it('shows the Burn action when the capability flag is unset (default enabled)', async () => {
    const wrapper = mountReceipt(undefined);
    await nextTick();
    expect(wrapper.findComponent(BurnButtonForm).exists()).toBe(true);
  });

  it('respects server expiry even before the local deadline', async () => {
    const wrapper = mountReceipt(true, { ...availableRecord(), is_expired: true });
    await nextTick();
    expect(wrapper.find('[data-testid="receipt-secret-link"]').exists()).toBe(false);
    expect(wrapper.findComponent(BurnButtonForm).exists()).toBe(false);
  });

  it('keeps the Burn action hidden for an unavailable receipt regardless of capability', async () => {
    const wrapper = mountReceipt(true, burnedRecord());
    await nextTick();
    expect(wrapper.findComponent(BurnButtonForm).exists()).toBe(false);
  });
});

describe('ShowReceipt while the one-time generated value is on screen', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  describe('copying the generated password', () => {
    const password = 'sample-generated-password';
    const link = 'https://example.test/secret/sample';
    const manualCopy = 'web.receipt.copy_password_manually';

    afterEach(() => vi.restoreAllMocks());

    const showPassword = async (clipboard?: { writeText: (text: string) => Promise<void> }) => {
      vi.spyOn(window, 'navigator', 'get').mockReturnValue({ clipboard } as unknown as Navigator);
      const wrapper = mountReceipt(false, { ...availableRecord(), share_url: link });
      detailsRef.value = { ...baseDetails(), show_secret: true, secret_value: password };
      await nextTick();
      const [linkButton, passwordButton] = wrapper.findAllComponents(CopyButton);
      const [linkField, passwordField] = wrapper.findAll('textarea');
      return {
        wrapper,
        linkButton: linkButton.get('button'),
        button: passwordButton.get('button'),
        linkField: linkField.element,
        field: passwordField.element,
      };
    };

    it('selects the password and announces manual copy without the clipboard API', async () => {
      const { wrapper, field, button } = await showPassword();
      await button.trigger('click');
      await flushPromises();

      expect(wrapper.text()).toContain(manualCopy);
      expect(document.activeElement).toBe(field);
      expect([field.selectionStart, field.selectionEnd]).toEqual([0, password.length]);
      expect(field.getAttribute('aria-label')).toBe('web.secrets.generated_password_label');
    });

    it('reports a refused password copy after copying the link and clears it on retry', async () => {
      const writeText = vi
        .fn()
        .mockResolvedValueOnce(undefined)
        .mockRejectedValueOnce(new DOMException('Denied', 'NotAllowedError'))
        .mockResolvedValueOnce(undefined);
      const { wrapper, linkButton, button, field } = await showPassword({ writeText });
      await linkButton.trigger('click');
      await flushPromises();
      await button.trigger('click');
      await flushPromises();

      expect(wrapper.findAll('[role="status"]').some((el) => el.text() === manualCopy)).toBe(true);
      expect(linkButton.attributes('aria-label')).toBe('web.STATUS.copied');
      expect(button.attributes('aria-label')).not.toContain('web.STATUS.copied');
      expect(document.activeElement).toBe(field);
      expect([field.selectionStart, field.selectionEnd]).toEqual([0, password.length]);

      await button.trigger('click');
      await flushPromises();

      expect(writeText.mock.calls).toEqual([[link], [password], [password]]);
      expect(wrapper.text()).not.toContain(manualCopy);
      expect(linkButton.attributes('aria-label')).toBe('web.LABELS.copy_to_clipboard');
      expect(button.attributes('aria-label')).toContain('web.STATUS.copied');
    });

    it('preserves a later selection in the link when the password write fails', async () => {
      let rejectWrite!: (reason: Error) => void;
      const pending = new Promise<void>((_, reject) => {
        rejectWrite = reject;
      });
      const { wrapper, button, linkField } = await showPassword({ writeText: () => pending });
      button.element.focus();
      await button.trigger('click');
      linkField.focus();
      linkField.setSelectionRange(1, 5);
      rejectWrite(new DOMException('Denied', 'NotAllowedError'));
      await flushPromises();

      expect(wrapper.text()).toContain(manualCopy);
      expect(document.activeElement).toBe(linkField);
      expect([linkField.selectionStart, linkField.selectionEnd]).toEqual([1, 5]);
    });
  });

  // The server consumes the display of a generated value once, so an automatic
  // reload of this page (src/utils/preloadError.ts on a failed lazy chunk)
  // would lose it. The page marks itself for as long as the value is shown.
  it('refuses automatic reloads while the value is shown, until the page unmounts', () => {
    const wrapper = mountReceipt(true);
    expect(hasUnrecoverableContent()).toBe(false);

    detailsRef.value = { ...baseDetails(), show_secret: true, secret_value: 'generated-value' };
    expect(hasUnrecoverableContent()).toBe(true);

    detailsRef.value = baseDetails();
    expect(hasUnrecoverableContent()).toBe(false);

    detailsRef.value = { ...baseDetails(), show_secret: true, secret_value: 'generated-value' };
    wrapper.unmount();
    expect(hasUnrecoverableContent()).toBe(false);
  });

  // The receipt fetch is what consumes the one-time display server-side, so
  // the mark must be up while that request is in flight, before any value is
  // on screen.
  it('refuses automatic reloads while the receipt fetch is in flight', () => {
    mountReceipt(true);
    expect(hasUnrecoverableContent()).toBe(false);

    isLoadingRef.value = true;
    expect(hasUnrecoverableContent()).toBe(true);

    // Settled without a value to show: nothing to protect.
    isLoadingRef.value = false;
    expect(hasUnrecoverableContent()).toBe(false);
  });
});
