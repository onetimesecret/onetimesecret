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

  type Box = ReturnType<ReturnType<typeof mountInput>['get']>;

  const insertTextEvent = (type: 'beforeinput' | 'input', data: string) =>
    new InputEvent(type, {
      inputType: 'insertText',
      data,
      bubbles: true,
      cancelable: type === 'beforeinput',
    });

  /**
   * One key pressed in a box, in the order a browser works: `beforeinput`,
   * which the page can cancel; then the character replaces the selection (a
   * focused box has its digit selected) or goes in at the caret, unless
   * maxlength leaves no room for it; then `input`.
   */
  const typeInto = async (box: Box, char: string) => {
    const element = box.element as HTMLInputElement;
    if (element.dispatchEvent(insertTextEvent('beforeinput', char))) {
      const start = element.selectionStart ?? element.value.length;
      const end = element.selectionEnd ?? start;
      const value = element.value.slice(0, start) + char + element.value.slice(end);
      if (element.maxLength < 0 || value.length <= element.maxLength) {
        element.value = value;
        element.dispatchEvent(insertTextEvent('input', char));
      }
    }
    await box.trigger('keyup');
  };

  /** The six boxes filled with 123456; the box at `position` focused and clicked. */
  const mountFilledWithBoxSelected = async (position: number) => {
    const wrapper = mountInput();
    await wrapper.get('[data-testid="otp-digit-1"]').trigger('paste', paste('123456'));
    const box = wrapper.get<HTMLInputElement>(`[data-testid="otp-digit-${position}"]`);
    box.element.focus();
    await box.trigger('click');
    return { wrapper, box };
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
    expect(first.element.dispatchEvent(insertTextEvent('beforeinput', '654321'))).toBe(true);
    first.element.value = '1654321';
    first.element.dispatchEvent(insertTextEvent('input', '654321'));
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

  // G18-V1-1. A focused box has its digit selected, so a browser replaces the
  // digit with the key typed, whatever the key is. A key that is not a digit
  // is refused before the browser applies it.
  it.each([1, 2, 3, 4, 5, 6])(
    'keeps the selected digit of box %i when the key typed is not a digit',
    async (position) => {
      const { wrapper, box } = await mountFilledWithBoxSelected(position);
      expect([box.element.selectionStart, box.element.selectionEnd]).toEqual([0, 1]);

      await typeInto(box, 'x');

      expect(values(wrapper)).toEqual(['1', '2', '3', '4', '5', '6']);
      // Nothing changed, so the complete code is not reported a second time:
      // the challenge page verifies on every `complete`.
      expect(wrapper.emitted('complete')).toEqual([['123456']]);
      expect(wrapper.emitted('input')).toHaveLength(1);
      expect(document.activeElement).toBe(box.element);
      wrapper.unmount();
    }
  );

  it.each([1, 2, 3, 4, 5])(
    'replaces the selected digit of box %i with the digit typed',
    async (position) => {
      const { wrapper, box } = await mountFilledWithBoxSelected(position);

      await typeInto(box, '9');

      const expected = ['1', '2', '3', '4', '5', '6'];
      expected[position - 1] = '9';
      expect(values(wrapper)).toEqual(expected);
      expect(wrapper.emitted('complete')?.at(-1)).toEqual([expected.join('')]);
      expect(document.activeElement).toBe(
        wrapper.get(`[data-testid="otp-digit-${position + 1}"]`).element
      );
      wrapper.unmount();
    }
  );

  it('reports nothing for a key that is not a digit in an empty box', async () => {
    const wrapper = mountInput();
    const first = wrapper.get('[data-testid="otp-digit-1"]');

    await typeInto(first, 'x');

    expect(values(wrapper)).toEqual(['', '', '', '', '', '']);
    expect(wrapper.emitted('input')).toBeUndefined();
    wrapper.unmount();
  });

  // Where the key cannot be refused first (a browser that sends no
  // cancelable `beforeinput`), a letter typed at the caret arrives beside the
  // digit in the first box, which has no maxlength to stop it.
  it('keeps the digit of a filled first box when a letter arrives beside it', async () => {
    const wrapper = mountInput();
    const first = wrapper.get<HTMLInputElement>('[data-testid="otp-digit-1"]');
    await first.trigger('paste', paste('123456'));

    first.element.focus();
    first.element.value = '1x';
    first.element.dispatchEvent(insertTextEvent('input', 'x'));
    await first.trigger('keyup');

    expect(values(wrapper)).toEqual(['1', '2', '3', '4', '5', '6']);
    expect(wrapper.emitted('complete')).toEqual([['123456']]);
    expect(wrapper.emitted('input')).toHaveLength(1);
    expect(document.activeElement).toBe(first.element);
    wrapper.unmount();
  });

  // G18-V2-1. Seen in WebKit and Chromium, not in jsdom: releasing the mouse
  // button on a selected digit puts a caret in its place, and the browser
  // does that after `click` has run, so the selection made there is lost.
  // The box cancels the release of the main button, which is what stops it.
  it.each([1, 2, 3, 4, 5, 6])(
    'cancels the main button release on box %i, which would drop the selection',
    async (position) => {
      const { wrapper, box } = await mountFilledWithBoxSelected(position);

      const release = new MouseEvent('mouseup', { button: 0, bubbles: true, cancelable: true });
      box.element.dispatchEvent(release);

      expect(release.defaultPrevented).toBe(true);
      wrapper.unmount();
    }
  );

  it('leaves the release of any other mouse button to the browser', async () => {
    const { wrapper, box } = await mountFilledWithBoxSelected(3);

    const release = new MouseEvent('mouseup', { button: 1, bubbles: true, cancelable: true });
    box.element.dispatchEvent(release);

    expect(release.defaultPrevented).toBe(false);
    wrapper.unmount();
  });

  // G18-V2-1. WebKit only: a key typed at a caret in a box that maxlength
  // has filled still sends `beforeinput` and `input`, with empty data and the
  // value as it was. Chromium sends no `input` there. The box did not change,
  // so the focus stays and the complete code is not reported a second time.
  it.each([2, 3, 4, 5, 6])(
    'ignores a key that maxlength left no room for in box %i',
    async (position) => {
      const { wrapper, box } = await mountFilledWithBoxSelected(position);
      box.element.setSelectionRange(1, 1);

      if (box.element.dispatchEvent(insertTextEvent('beforeinput', ''))) {
        box.element.dispatchEvent(insertTextEvent('input', ''));
      }
      await box.trigger('keyup');

      expect(values(wrapper)).toEqual(['1', '2', '3', '4', '5', '6']);
      expect(wrapper.emitted('complete')).toEqual([['123456']]);
      expect(wrapper.emitted('input')).toHaveLength(1);
      expect(document.activeElement).toBe(box.element);
      wrapper.unmount();
    }
  );

  // G18-V2-3. A caret in a full box leaves the next key no room, so the arrow
  // keys move between the boxes and never inside one. The six boxes are six
  // template blocks, so each case runs on all of them.
  describe.each([
    ['ArrowLeft', -1],
    ['ArrowRight', 1],
  ] as const)('%s', (key, step) => {
    const press = (box: Box, init: KeyboardEventInit = {}) => {
      const event = new KeyboardEvent('keydown', { key, bubbles: true, cancelable: true, ...init });
      box.element.dispatchEvent(event);
      return event;
    };

    it.each([1, 2, 3, 4, 5, 6])(
      'moves from box %i to its neighbour, whose digit the next key replaces',
      async (position) => {
        const { wrapper, box } = await mountFilledWithBoxSelected(position);

        // The first and the last box have one neighbour: past it, stay.
        const target = Math.min(Math.max(position + step, 1), 6);
        // Not left to the browser, which would put a caret in the box.
        expect(press(box).defaultPrevented).toBe(true);

        const reached = wrapper.get<HTMLInputElement>(`[data-testid="otp-digit-${target}"]`);
        expect(document.activeElement).toBe(reached.element);
        expect([reached.element.selectionStart, reached.element.selectionEnd]).toEqual([0, 1]);

        await typeInto(reached, '9');
        const expected = ['1', '2', '3', '4', '5', '6'];
        expected[target - 1] = '9';
        expect(values(wrapper)).toEqual(expected);
        wrapper.unmount();
      }
    );

    it.each([{ shiftKey: true }, { altKey: true }, { ctrlKey: true }, { metaKey: true }])(
      'is left to the browser with %o',
      async (modifier) => {
        const { wrapper, box } = await mountFilledWithBoxSelected(3);

        expect(press(box, modifier).defaultPrevented).toBe(false);
        expect(document.activeElement).toBe(box.element);
        wrapper.unmount();
      }
    );
  });

  // G18-V2-3. Whatever else puts a caret in a full box (Home, End, a middle
  // click, a drag that ends outside the box), the browser reports it with
  // `selectionchange` on the document. jsdom does not send that event.
  describe('a caret in a box', () => {
    const putCaret = (box: Box, at: number) => {
      (box.element as HTMLInputElement).setSelectionRange(at, at);
      document.dispatchEvent(new Event('selectionchange'));
    };

    it.each([1, 2, 3, 4, 5, 6])('selects the digit of box %i again', async (position) => {
      const { wrapper, box } = await mountFilledWithBoxSelected(position);

      for (const at of [0, 1]) {
        putCaret(box, at);
        expect([box.element.selectionStart, box.element.selectionEnd]).toEqual([0, 1]);
      }
      wrapper.unmount();
    });

    it('stays where it is while a character is being composed', async () => {
      const { wrapper, box } = await mountFilledWithBoxSelected(3);

      await box.trigger('compositionstart');
      putCaret(box, 1);
      expect([box.element.selectionStart, box.element.selectionEnd]).toEqual([1, 1]);

      // The end of a composition enters the character, which moves the focus on.
      await box.trigger('compositionend');
      box.element.focus();
      putCaret(box, 1);
      expect([box.element.selectionStart, box.element.selectionEnd]).toEqual([0, 1]);
      wrapper.unmount();
    });

    it('is left alone in a field that is not one of the boxes', async () => {
      const { wrapper } = await mountFilledWithBoxSelected(3);
      const other = document.createElement('input');
      other.value = '7';
      document.body.append(other);
      other.focus();

      other.setSelectionRange(1, 1);
      document.dispatchEvent(new Event('selectionchange'));

      expect([other.selectionStart, other.selectionEnd]).toEqual([1, 1]);
      other.remove();
      wrapper.unmount();
    });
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
