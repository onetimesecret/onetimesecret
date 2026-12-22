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

// R7-07. A browser applies maxlength to its own autofill and to typing, and
// jsdom applies it to neither, so the attributes are part of what is checked
// here. The events below are built the way a browser sends them.
describe('OTP autofill and overtyping', () => {
  const mountInput = () =>
    mount(OtpCodeInput, { attachTo: document.body, global: { plugins: [createTestI18n()] } });

  /** One key pressed in a box: the browser has already inserted the character. */
  const typeInto = async (box: ReturnType<ReturnType<typeof mountInput>['get']>, char: string) => {
    const element = box.element as HTMLInputElement;
    element.value += char;
    element.dispatchEvent(
      new InputEvent('input', { inputType: 'insertText', data: char, bubbles: true })
    );
    await box.trigger('keyup');
  };

  const values = (wrapper: ReturnType<typeof mountInput>) =>
    wrapper.findAll('input').map((digit) => digit.element.value);

  it('offers the first box to the browser as the one-time code field', () => {
    const wrapper = mountInput();
    const digits = wrapper.findAll('input');

    expect(digits[0].attributes('autocomplete')).toBe('one-time-code');
    // maxlength="1" here would cut an autofilled code down to its first digit.
    expect(digits[0].attributes('maxlength')).toBeUndefined();
    digits.slice(1).forEach((digit) => {
      expect(digit.attributes('maxlength')).toBe('1');
      expect(digit.attributes('autocomplete')).toBe('off');
    });
    wrapper.unmount();
  });

  it('spreads a code autofilled into the first box over the six boxes', async () => {
    const wrapper = mountInput();
    // Autofill sets the value and sends a plain input event.
    await wrapper.get('[data-testid="otp-digit-1"]').setValue('123456');

    expect(values(wrapper)).toEqual(['1', '2', '3', '4', '5', '6']);
    expect(wrapper.emitted('complete')).toEqual([['123456']]);
    wrapper.unmount();
  });

  it('takes an inserted code as it was inserted when the box already had a digit', async () => {
    const wrapper = mountInput();
    const first = wrapper.get<HTMLInputElement>('[data-testid="otp-digit-1"]');
    await first.trigger('paste', paste('111111'));

    // A keyboard suggestion inserts the whole code at the caret.
    first.element.value = '1654321';
    first.element.dispatchEvent(
      new InputEvent('input', { inputType: 'insertText', data: '654321', bubbles: true })
    );
    await first.trigger('keyup');

    expect(values(wrapper)).toEqual(['6', '5', '4', '3', '2', '1']);
    expect(wrapper.emitted('complete')?.at(-1)).toEqual(['654321']);
    wrapper.unmount();
  });

  it('replaces the digit of a filled first box with the key typed', async () => {
    const wrapper = mountInput();
    const first = wrapper.get('[data-testid="otp-digit-1"]');
    await first.trigger('paste', paste('123456'));

    await typeInto(first, '9');

    expect(values(wrapper)).toEqual(['9', '2', '3', '4', '5', '6']);
    expect(wrapper.emitted('complete')?.at(-1)).toEqual(['923456']);
    expect(document.activeElement).toBe(wrapper.get('[data-testid="otp-digit-2"]').element);
    wrapper.unmount();
  });

  it('keeps the digit of a filled first box when the key typed is not a digit', async () => {
    const wrapper = mountInput();
    const first = wrapper.get('[data-testid="otp-digit-1"]');
    await first.trigger('paste', paste('123456'));

    (first.element as HTMLInputElement).focus();
    await typeInto(first, 'x');

    expect(values(wrapper)).toEqual(['1', '2', '3', '4', '5', '6']);
    // Nothing changed, so the complete code is not reported a second time:
    // the challenge page verifies on every `complete`.
    expect(wrapper.emitted('complete')).toEqual([['123456']]);
    expect(wrapper.emitted('input')).toHaveLength(1);
    expect(document.activeElement).toBe(first.element);
    wrapper.unmount();
  });

  it.each(['focus', 'click'])('selects the digit of a box on %s, so a key replaces it', async (event) => {
    const wrapper = mountInput();
    await wrapper.get('[data-testid="otp-digit-1"]').trigger('paste', paste('123456'));

    for (const digit of wrapper.findAll('input')) {
      const select = vi.spyOn(digit.element, 'select');
      await digit.trigger(event);
      expect(select).toHaveBeenCalledTimes(1);
    }
    wrapper.unmount();
  });
});
