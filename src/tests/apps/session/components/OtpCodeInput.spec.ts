import OtpCodeInput from '@/apps/session/components/OtpCodeInput.vue';
import OtpSetupWizard from '@/apps/session/components/OtpSetupWizard.vue';
import { createTestingPinia } from '@pinia/testing';
import { createTestI18n } from '@tests/setup';
import { mount } from '@vue/test-utils';
import { describe, expect, it, vi } from 'vitest';
import { ref } from 'vue';

const enableMfa = vi.fn();
vi.mock('@/shared/composables/useMfa', () => ({
  useMfa: () => ({
    setupMfa: vi.fn(),
    enableMfa,
    setupData: ref({ otp_setup: 'sample', qr_code: 'data:,' }),
    recoveryCodes: ref([]),
    revealingRecoveryCodes: ref(false),
    isLoading: ref(false),
    error: ref(null),
  }),
}));
vi.mock('@/shared/composables/useClipboard', () => ({
  useClipboard: () => ({ copyToClipboard: vi.fn() }),
}));
vi.mock('@/shared/composables/useUnrecoverableContent', () => ({
  useUnrecoverableContent: vi.fn(),
}));

const paste = (text: string) => ({ clipboardData: { getData: () => text } });

describe('OTP replacement', () => {
  it('removes previous digits beyond a partial paste', async () => {
    const wrapper = mount(OtpCodeInput, { global: { plugins: [createTestI18n()] } });
    const digits = wrapper.findAll('input');
    await digits[0].trigger('paste', paste('123 456'));
    expect(wrapper.emitted('complete')).toEqual([['123456']]);

    await digits[0].trigger('paste', paste('78'));
    expect.soft(digits.map((digit) => digit.element.value)).toEqual(['7', '8', '', '', '', '']);
    expect.soft(wrapper.emitted('input')?.at(-1)).toEqual(['78']);
    expect.soft(wrapper.emitted('complete')).toHaveLength(1);
    wrapper.unmount();
  });

  it('ignores a paste without digits instead of completing again', async () => {
    const wrapper = mount(OtpCodeInput, { global: { plugins: [createTestI18n()] } });
    const first = wrapper.get('input');
    await first.trigger('paste', paste('123456'));
    await first.trigger('paste', paste('sample'));
    expect(wrapper.emitted('complete')).toEqual([['123456']]);
    wrapper.unmount();
  });

  it('treats several digits from a single input event as a replacement', async () => {
    const wrapper = mount(OtpCodeInput, { global: { plugins: [createTestI18n()] } });
    const first = wrapper.get('input');
    await first.trigger('paste', paste('123456'));
    await first.setValue('78');
    expect.soft(wrapper.emitted('input')?.at(-1)).toEqual(['78']);
    expect(wrapper.emitted('complete')).toEqual([['123456']]);
    wrapper.unmount();
  });

  it.each(['', 'x'])('disables setup after replacing one digit with %j', async (value) => {
    enableMfa.mockClear();
    const wrapper = mount(OtpSetupWizard, {
      global: { plugins: [createTestI18n(), createTestingPinia({ createSpy: vi.fn })] },
    });
    await wrapper.get('#mfa-password').setValue('synthetic');
    const first = wrapper.get('[data-testid="otp-digit-1"]');
    await first.trigger('paste', paste('123456'));
    const submit = wrapper.get('button[type="submit"]');
    expect(submit.attributes('disabled')).toBeUndefined();

    await first.setValue(value);
    expect.soft(submit.attributes('disabled')).toBeDefined();
    await wrapper.get('form').trigger('submit');
    expect(enableMfa).not.toHaveBeenCalled();
    wrapper.unmount();
  });
});
