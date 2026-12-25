<!-- src/apps/session/components/OtpCodeInput.vue -->

<script setup lang="ts">
  import { useI18n } from 'vue-i18n';
import { nextTick, onBeforeUnmount, onMounted, ref } from 'vue';

const { t } = useI18n();

interface Props {
  disabled?: boolean;
  autoFocus?: boolean;
  ariaDescribedby?: string;
}

const props = withDefaults(defineProps<Props>(), {
  disabled: false,
  autoFocus: true,
  ariaDescribedby: undefined,
});

const emit = defineEmits<{
  complete: [code: string];
  input: [code: string];
}>();

// Individual digit refs
const digit1 = ref('');
const digit2 = ref('');
const digit3 = ref('');
const digit4 = ref('');
const digit5 = ref('');
const digit6 = ref('');

// Input element refs
const input1 = ref<HTMLInputElement | null>(null);
const input2 = ref<HTMLInputElement | null>(null);
const input3 = ref<HTMLInputElement | null>(null);
const input4 = ref<HTMLInputElement | null>(null);
const input5 = ref<HTMLInputElement | null>(null);
const input6 = ref<HTMLInputElement | null>(null);

const inputRefs = [input1, input2, input3, input4, input5, input6];
const digitValues = [digit1, digit2, digit3, digit4, digit5, digit6];

// A box has room for one digit, so a caret inside it has no use: select the digit,
// and the next key replaces it. On click as well, because the click that
// focuses a box also places the caret.
const selectDigit = (event: Event) => {
  (event.target as HTMLInputElement).select();
};

// Releasing the mouse button on a selected digit puts a caret in its place:
// WebKit does that for the click that focused the box, Chromium for a click
// on a box that already had the focus. Both do it after `click` has run, so
// the selection made there does not last, and a caret in a full box leaves
// the next key no room. Cancelling the release of the main button stops it;
// the other buttons keep what the browser does with them.
const keepDigitSelected = (event: MouseEvent) => {
  if (event.button === 0) event.preventDefault();
};

// Text being composed is not in the box yet: selecting it would end the
// composition.
const composing = ref(false);

// Everything else that puts a caret in a full box: Home and End, a middle
// click, and in WebKit a drag that ends outside the box. The browser reports
// each of them with this event, after the caret is there. The digit just
// typed into the last box is selected by it as well.
const selectDigitAtCaret = () => {
  const box = inputRefs.find((input) => input.value === document.activeElement)?.value;
  if (!box || composing.value) return;
  if (box.value && box.selectionStart === box.selectionEnd) box.select();
};

onMounted(() => document.addEventListener('selectionchange', selectDigitAtCaret));
onBeforeUnmount(() => document.removeEventListener('selectionchange', selectDigitAtCaret));

// Focus first input on mount
if (props.autoFocus) {
  nextTick(() => {
    input1.value?.focus();
  });
}

const isDigit = (value: string) => /^\d$/.test(value);

// A key that is not a digit changes nothing. It is refused before the browser
// applies it: a focused box has its digit selected, so the key would replace
// the digit and leave nothing to put back. Text that carries a digit goes on
// to handleInput.
//
// Empty text is refused as well. WebKit sends it for a key typed at a caret
// in a box that maxlength has filled: the key is cut down to nothing, yet
// `input` follows with the value as it was, which handleInput would take for
// a digit just entered.
const refuseNonDigitText = (event: Event) => {
  const { inputType, data } = event as InputEvent;
  if (inputType === 'insertText' && data !== null && !/\d/.test(data)) event.preventDefault();
};

// The character of one key press, or null for any other input event: text
// put in by autofill or a keyboard suggestion, a deletion, a drop.
const typedCharOf = (event: Event): string | null => {
  const { inputType, data } = event as InputEvent;
  return inputType === 'insertText' && data?.length === 1 ? data : null;
};

// Several characters that arrived in one event: browser or password manager
// autofill, a keyboard code suggestion, a drop. `data` is the inserted text
// when the event carries it, without the digit the box held before. Null
// when the event is one key press or brought no digit.
const insertedCode = (input: HTMLInputElement, event: Event): string | null => {
  if (input.value.length <= 1 || typedCharOf(event) !== null) return null;

  const { data } = event as InputEvent;
  const inserted = data && data.replace(/\D/g, '').length > 1 ? data : input.value;
  return /\d/.test(inserted) ? inserted : null;
};

// The digit in a box after an input event. `unchanged` is true when the
// event was a key that is not a digit, typed into a box that shows one: the
// case refuseNonDigitText could not stop, where a browser sends no
// `beforeinput` the page can cancel.
const digitAfterInput = (
  input: HTMLInputElement,
  event: Event
): { digit: string; unchanged: boolean } => {
  const typedChar = typedCharOf(event);
  if (input.value.length <= 1 || typedChar === null) {
    return { digit: isDigit(input.value) ? input.value : '', unchanged: false };
  }

  // A key typed into a box that already shows a digit (the first box has no
  // maxlength to stop it). A digit replaces the one shown.
  if (isDigit(typedChar)) return { digit: typedChar, unchanged: false };

  const shown = input.value.replace(typedChar, '');
  return { digit: isDigit(shown) ? shown : '', unchanged: isDigit(shown) };
};

// Handle input for each digit
const handleInput = (index: number, event: Event) => {
  const input = event.target as HTMLInputElement;
  const inserted = insertedCode(input, event);
  if (inserted !== null) {
    replaceCode(inserted);
    return;
  }

  // The box itself is set as well as the ref: v-model does not rewrite a
  // value that ends up equal to the one it rendered last.
  const { digit, unchanged } = digitAfterInput(input, event);
  digitValues[index].value = digit;
  input.value = digit;

  // Nothing to publish, so a complete code is not reported a second time.
  if (unchanged) return;

  // Move to next input if value entered
  if (digit && index < 5) {
    nextTick(() => {
      inputRefs[index + 1].value?.focus();
    });
  }

  // Publish incomplete edits too, so a parent cannot submit the previous code.
  checkComplete();
};

// The arrow keys move between the boxes, never to a caret beside the digit.
// The first and the last box have one neighbour: past it, the digit stays
// selected. With a modifier the key is a browser or system shortcut.
const moveWithArrow = (index: number, event: KeyboardEvent) => {
  if (event.shiftKey || event.altKey || event.ctrlKey || event.metaKey || event.isComposing) return;

  event.preventDefault();
  inputRefs[index + (event.key === 'ArrowLeft' ? -1 : 1)]?.value?.focus();
};

// Handle backspace/delete and the arrow keys
const handleKeydown = (index: number, event: KeyboardEvent) => {
  if (event.key === 'ArrowLeft' || event.key === 'ArrowRight') {
    moveWithArrow(index, event);
    return;
  }

  if (event.key === 'Backspace' && !digitValues[index].value && index > 0) {
    // Move to previous input on backspace if current is empty
    nextTick(() => {
      inputRefs[index - 1].value?.focus();
    });
  }
};

// Handle paste
const handlePaste = (event: ClipboardEvent) => {
  event.preventDefault();
  replaceCode(event.clipboardData?.getData('text') || '');
};

// Pasting or entering several digits at once replaces the whole entry.
const replaceCode = (text: string) => {
  const digits = text.replace(/\D/g, '').slice(0, 6);
  if (!digits.length) return;

  digitValues.forEach((digit, index) => {
    digit.value = digits[index] ?? '';
  });

  // Focus last filled input or first empty one
  const lastIndex = Math.min(digits.length, 5);
  nextTick(() => {
    inputRefs[lastIndex].value?.focus();
  });

  checkComplete();
};

// Check if all 6 digits are filled
const checkComplete = () => {
  const code = digitValues.map((d) => d.value).join('');
  emit('input', code);

  if (code.length === 6) {
    emit('complete', code);
  }
};

// Public method to clear the input
const clear = () => {
  digitValues.forEach((d) => {
    d.value = '';
  });
  input1.value?.focus();
};

// Public method to focus
const focus = () => {
  input1.value?.focus();
};

defineExpose({ clear, focus });
</script>

<template>
  <div>
    <!-- Group label for screen readers -->
    <span id="otp-code-label" class="sr-only">
      {{ t('web.auth.mfa.six_digit_code') }}
    </span>

    <div
      role="group"
      aria-labelledby="otp-code-label"
      :aria-describedby="ariaDescribedby"
      class="flex items-center justify-center gap-2"
      data-testid="otp-code-group"
      @compositionstart="composing = true"
      @compositionend="composing = false">
      <!-- The first box is the one a browser or password manager fills: it
           is marked as the one-time code field and has no maxlength, which
           would cut an autofilled code down to one digit. handleInput spreads
           the code over the six boxes and keeps one digit here. -->
      <input
        ref="input1"
        v-model="digit1"
        type="text"
        inputmode="numeric"
        autocomplete="one-time-code"
        :disabled="disabled"
        @beforeinput="refuseNonDigitText"
        @input="handleInput(0, $event)"
        @focus="selectDigit"
        @click="selectDigit"
        @mouseup="keepDigitSelected"
        @keydown="handleKeydown(0, $event)"
        @paste="handlePaste"
        class="size-12 rounded-lg border-2 border-gray-300 text-center text-2xl font-semibold focus:border-brand-500 focus:outline-none focus:ring-2 focus:ring-brand-500 disabled:cursor-not-allowed disabled:opacity-50 dark:border-gray-600 dark:bg-gray-700 dark:text-white dark:focus:border-brand-500"
        :aria-label="t('web.auth.mfa.digit_of_count', { current: 1, total: 6 })"
        data-testid="otp-digit-1" />
      <input
        ref="input2"
        v-model="digit2"
        type="text"
        inputmode="numeric"
        maxlength="1"
        autocomplete="off"
        :disabled="disabled"
        @beforeinput="refuseNonDigitText"
        @input="handleInput(1, $event)"
        @focus="selectDigit"
        @click="selectDigit"
        @mouseup="keepDigitSelected"
        @keydown="handleKeydown(1, $event)"
        @paste="handlePaste"
        class="size-12 rounded-lg border-2 border-gray-300 text-center text-2xl font-semibold focus:border-brand-500 focus:outline-none focus:ring-2 focus:ring-brand-500 disabled:cursor-not-allowed disabled:opacity-50 dark:border-gray-600 dark:bg-gray-700 dark:text-white dark:focus:border-brand-500"
        :aria-label="t('web.auth.mfa.digit_of_count', { current: 2, total: 6 })"
        data-testid="otp-digit-2" />
      <input
        ref="input3"
        v-model="digit3"
        type="text"
        inputmode="numeric"
        maxlength="1"
        autocomplete="off"
        :disabled="disabled"
        @beforeinput="refuseNonDigitText"
        @input="handleInput(2, $event)"
        @focus="selectDigit"
        @click="selectDigit"
        @mouseup="keepDigitSelected"
        @keydown="handleKeydown(2, $event)"
        @paste="handlePaste"
        class="size-12 rounded-lg border-2 border-gray-300 text-center text-2xl font-semibold focus:border-brand-500 focus:outline-none focus:ring-2 focus:ring-brand-500 disabled:cursor-not-allowed disabled:opacity-50 dark:border-gray-600 dark:bg-gray-700 dark:text-white dark:focus:border-brand-500"
        :aria-label="t('web.auth.mfa.digit_of_count', { current: 3, total: 6 })"
        data-testid="otp-digit-3" />

      <span class="text-2xl text-gray-400" aria-hidden="true">-</span>

      <input
        ref="input4"
        v-model="digit4"
        type="text"
        inputmode="numeric"
        maxlength="1"
        autocomplete="off"
        :disabled="disabled"
        @beforeinput="refuseNonDigitText"
        @input="handleInput(3, $event)"
        @focus="selectDigit"
        @click="selectDigit"
        @mouseup="keepDigitSelected"
        @keydown="handleKeydown(3, $event)"
        @paste="handlePaste"
        class="size-12 rounded-lg border-2 border-gray-300 text-center text-2xl font-semibold focus:border-brand-500 focus:outline-none focus:ring-2 focus:ring-brand-500 disabled:cursor-not-allowed disabled:opacity-50 dark:border-gray-600 dark:bg-gray-700 dark:text-white dark:focus:border-brand-500"
        :aria-label="t('web.auth.mfa.digit_of_count', { current: 4, total: 6 })"
        data-testid="otp-digit-4" />
      <input
        ref="input5"
        v-model="digit5"
        type="text"
        inputmode="numeric"
        maxlength="1"
        autocomplete="off"
        :disabled="disabled"
        @beforeinput="refuseNonDigitText"
        @input="handleInput(4, $event)"
        @focus="selectDigit"
        @click="selectDigit"
        @mouseup="keepDigitSelected"
        @keydown="handleKeydown(4, $event)"
        @paste="handlePaste"
        class="size-12 rounded-lg border-2 border-gray-300 text-center text-2xl font-semibold focus:border-brand-500 focus:outline-none focus:ring-2 focus:ring-brand-500 disabled:cursor-not-allowed disabled:opacity-50 dark:border-gray-600 dark:bg-gray-700 dark:text-white dark:focus:border-brand-500"
        :aria-label="t('web.auth.mfa.digit_of_count', { current: 5, total: 6 })"
        data-testid="otp-digit-5" />
      <input
        ref="input6"
        v-model="digit6"
        type="text"
        inputmode="numeric"
        maxlength="1"
        autocomplete="off"
        :disabled="disabled"
        @beforeinput="refuseNonDigitText"
        @input="handleInput(5, $event)"
        @focus="selectDigit"
        @click="selectDigit"
        @mouseup="keepDigitSelected"
        @keydown="handleKeydown(5, $event)"
        @paste="handlePaste"
        class="size-12 rounded-lg border-2 border-gray-300 text-center text-2xl font-semibold focus:border-brand-500 focus:outline-none focus:ring-2 focus:ring-brand-500 disabled:cursor-not-allowed disabled:opacity-50 dark:border-gray-600 dark:bg-gray-700 dark:text-white dark:focus:border-brand-500"
        :aria-label="t('web.auth.mfa.digit_of_count', { current: 6, total: 6 })"
        data-testid="otp-digit-6" />
    </div>
  </div>
</template>
