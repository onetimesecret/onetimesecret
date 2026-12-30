<!-- src/shared/components/ui/SplitButton.vue -->

// src/components/SplitButton.vue

<script setup lang="ts">
  import { useI18n } from 'vue-i18n';
  import { ref, computed, onMounted, onBeforeUnmount, watch, useId } from 'vue';
  import { useMenuPlacement } from '@/shared/composables/useMenuPlacement';

  const { t } = useI18n();

  // Action types for the button
  type ActionType = 'create-link' | 'generate-password';

  const props = defineProps({
    withGenerate: { type: Boolean, default: false },
    isSubmitting: { type: Boolean, default: false },
    /** The selected action cannot be submitted now. The parent decides why. */
    disabled: { type: Boolean, default: false },
    cornerClass: { type: String, default: '' },
    primaryColor: { type: String, default: '' },
    buttonTextLight: { type: Boolean, default: undefined },
    /**
     * Whether Cmd/Ctrl+Enter triggers the main action. The shortcut applies
     * to key presses from inside the button's form, and when no control has
     * focus. A page that keeps controls of the form outside the form element
     * marks their common ancestor with a data-shortcut-scope attribute.
     */
    keyboardShortcutEnabled: { type: Boolean, default: false },
    /** Whether to display the keyboard shortcut hint in the button */
    showKeyboardHint: { type: Boolean, default: false },
    /** Optional subtitle shown below button label on small screens */
    subtitle: { type: String, default: '' },
  });

  /**
   * The selected action, owned by the parent (v-model:action). The form
   * around the button shows different fields per action, so it is the one
   * place that knows the action; the button only displays it and reports a
   * choice from the menu.
   */
  const selectedAction = defineModel<ActionType>('action', { default: 'create-link' });

  const isDropdownOpen = ref(false);
  const buttonRef = ref<HTMLElement | null>(null);
  const submitButtonRef = ref<HTMLButtonElement | null>(null);
  // Opens upward near the bottom so the mobile nav and footer don't cover it.
  const toggleRef = ref<HTMLButtonElement | null>(null);
  const dropdownRef = ref<HTMLElement | null>(null);
  const subtitleId = useId();
  // Per instance, so two buttons on one page do not share an element id.
  const menuId = useId();
  const { placement } = useMenuPlacement(toggleRef, dropdownRef);
  const isMainButtonDisabled = computed(() => props.isSubmitting || props.disabled);

  const processCornerClass = (
    cornerClass: string | undefined
  ): { leftCorner: string; rightCorner: string; bothCorners: string } => {
    // Extract radius size from cornerClass (e.g., 'lg', 'md', 'sm', etc.)
    const match = cornerClass?.match(/rounded-(\w+)/);
    const size = match ? match[1] : 'xl';

    return {
      leftCorner: `rounded-l-${size}`,
      rightCorner: `rounded-r-${size}`,
      bothCorners: `rounded-${size}`,
    };
  }

  // Get the correct equivalent left and right corner classes
  const corners = computed(() => processCornerClass(props.cornerClass));
  const textColorClass = computed(() => props.buttonTextLight ? 'text-white' : 'text-gray-800');
  // Submit button rounding, which the focus ring follows. Without a second
  // action there is no toggle to its right, so both ends are rounded.
  const leftButtonFocusClass = computed(() =>
    props.withGenerate ? corners.value.leftCorner : corners.value.bothCorners
  );

  // Right button focus ring (respects right corner rounding)
  const rightButtonFocusClass = computed(() => `${corners.value.rightCorner}`);

  // Compute the ring color based on primaryColor availability
  const ringColorStyle = computed(() => props.primaryColor ? props.primaryColor : 'var(--color-brand-600)');

  // Button labels based on selected action
  const buttonLabel = computed(() => {
    const labels = {
      'create-link': t('web.LABELS.create_link_short'),
      'generate-password': t('web.COMMON.button_generate_secret_short'),
    };
    return labels[selectedAction.value];
  });

  watch(() => props.isSubmitting, (isSubmitting) => {
    if (isSubmitting) isDropdownOpen.value = false;
  });

  function handleDropdownToggle() {
    isDropdownOpen.value = !isDropdownOpen.value;
  }

  function setAction(action: ActionType, event: MouseEvent) {
    // Emits update:action when the choice differs from the current action.
    selectedAction.value = action;
    isDropdownOpen.value = false;

    // Return keyboard focus before Vue removes the option, just as Escape
    // does. Yield if the action handler already moved focus elsewhere.
    const toggle = toggleRef.value;
    if (
      event.detail === 0 &&
      toggle?.isConnected &&
      !toggle.disabled &&
      toggle.ownerDocument.activeElement === event.currentTarget
    ) {
      toggle.focus();
    }
  }

  function handleClickOutside(event: MouseEvent) {
    if (buttonRef.value && !buttonRef.value.contains(event.target as Node)) {
      isDropdownOpen.value = false;
    }
  }

  /** An Escape that is ours to act on: the menu is open and nobody else took the key. */
  function dismissesMenu(event: KeyboardEvent): boolean {
    return (
      isDropdownOpen.value &&
      !event.defaultPrevented &&
      !event.isComposing &&
      event.keyCode !== 229
    );
  }

  // Escape with focus inside the component.
  function handleEscape(event: KeyboardEvent) {
    if (!dismissesMenu(event)) return;

    event.preventDefault();
    event.stopPropagation();
    isDropdownOpen.value = false;

    const dropdown = dropdownRef.value;
    if (dropdown?.contains(dropdown.ownerDocument.activeElement)) {
      toggleRef.value?.focus();
    }
  }

  /**
   * Escape with focus outside the component. Safari and Firefox on macOS do
   * not focus a button when it is clicked, so after the menu is opened with
   * the mouse the focus is still where it was: on the page, or in a field.
   * Presses from inside the component are stopped by handleEscape and do not
   * arrive here.
   */
  function handleEscapeElsewhere(event: KeyboardEvent) {
    if (event.key !== 'Escape' || !dismissesMenu(event)) return;

    event.preventDefault();
    isDropdownOpen.value = false;
  }

  /** Close the menu when focus goes to a control outside the component. */
  function handleFocusElsewhere(event: FocusEvent) {
    if (isDropdownOpen.value && !buttonRef.value?.contains(event.target as Node)) {
      isDropdownOpen.value = false;
    }
  }

  onMounted(() => {
    document.addEventListener('click', handleClickOutside);
    document.addEventListener('keydown', handleEscapeElsewhere);
    document.addEventListener('focusin', handleFocusElsewhere);
    window.addEventListener('keydown', handleShortcut);
  });

  onBeforeUnmount(() => {
    document.removeEventListener('click', handleClickOutside);
    document.removeEventListener('keydown', handleEscapeElsewhere);
    document.removeEventListener('focusin', handleFocusElsewhere);
    window.removeEventListener('keydown', handleShortcut);
  });

  // Platform detection for keyboard hint
  const isMac = computed(() =>
    typeof navigator !== 'undefined' && /Mac|iPod|iPhone|iPad/.test(navigator.platform)
  );
  const shortcutHint = computed(() => (isMac.value ? '⌘ Enter' : 'Ctrl Enter'));

  /**
   * Whether a key press is meant for this button's form. The listener is on
   * window, so it also sees presses on controls elsewhere on the page (a link
   * in a list, a field of another form). Those keep their own meaning.
   */
  function isShortcutForThisForm(event: KeyboardEvent, button: HTMLButtonElement): boolean {
    // Behind a modal dialog the form cannot be used at all.
    if (button.closest('[inert]')) return false;

    const page = button.ownerDocument;
    const target = event.target as Node | null;
    const noControlHasFocus =
      !target ||
      target.nodeType !== Node.ELEMENT_NODE ||
      target === page.body ||
      target === page.documentElement;
    if (noControlHasFocus) return true;

    const scope = button.closest('[data-shortcut-scope]') ?? button.form ?? buttonRef.value;
    return scope?.contains(target) ?? false;
  }

  function handleShortcut(event: KeyboardEvent) {
    if (
      event.defaultPrevented ||
      event.isComposing ||
      event.keyCode === 229 ||
      event.key !== 'Enter' ||
      !(event.metaKey || event.ctrlKey) ||
      !props.keyboardShortcutEnabled ||
      isMainButtonDisabled.value
    ) {
      return;
    }

    const button = submitButtonRef.value;
    if (!button || !isShortcutForThisForm(event, button)) return;

    // The focused option can differ from the selected action. While the menu
    // is open, block both the shortcut and native Enter on the submit button.
    event.preventDefault();
    if (!event.repeat && !isDropdownOpen.value) button.click();
  }
</script>

<template>
  <div
    class="relative inline-flex w-full sm:w-auto"
    role="group"
    @keydown.esc="handleEscape"
    ref="buttonRef">
    <!--
      Visually hidden announcement for screen readers when the action changes.
      Polite: a mode change does not need to interrupt what is being read.
    -->
    <div
      class="sr-only"
      aria-live="polite">
      {{ t('web.LABELS.action_mode_activated', { action: buttonLabel }) }}
    </div>
    <button
      ref="submitButtonRef"
      type="submit"
      data-testid="split-button-submit"
      :class="[
        textColorClass,
        leftButtonFocusClass,
        'flex flex-1 items-center justify-center gap-2.5 px-5 py-3.5 text-lg font-semibold',
        'transition-all duration-300 relative overflow-hidden group',
        'focus:z-10 focus:outline-none focus:ring-4 focus:ring-offset-2 dark:focus:ring-offset-slate-900',
        'hover:shadow-[0_8px_20px_-4px_var(--button-shadow-color)]',
        'active:scale-[0.98]',
        {
          'cursor-not-allowed opacity-60 disabled:hover:opacity-70 dark:opacity-60': isMainButtonDisabled,
        },
      ]"
      :style="{
        backgroundColor: `${primaryColor}`,
        borderColor: `${primaryColor}`,
        '--tw-ring-color': ringColorStyle,
        '--tw-ring-opacity': '0.2',
        '--button-shadow-color': primaryColor || 'var(--color-brand-500)',
      }"
      :disabled="isMainButtonDisabled"
      :aria-label="buttonLabel"
      :aria-describedby="subtitle ? subtitleId : undefined">
      <!-- Gradient overlay for depth -->
      <span class="absolute inset-0 bg-gradient-to-br from-white/20 via-transparent to-transparent opacity-0 group-hover:opacity-100 transition-opacity duration-300" aria-hidden="true"></span>

      <span class="flex items-center text-current relative z-10 transition-transform duration-300 group-hover:scale-110">
        <!-- Create Link Icon -->
        <svg
          v-if="selectedAction === 'create-link'"
          xmlns="http://www.w3.org/2000/svg"
          width="20"
          height="20"
          viewBox="0 0 24 24"
          fill="none"
          stroke="currentColor"
          stroke-width="2"
          class="size-5">
          <rect x="3"
y="11"
width="18"
height="11"
rx="2"
ry="2" />
          <path d="M7 11V7a5 5 0 0 1 10 0v4" />
        </svg>
        <!-- Generate Password Icon -->
        <svg
          v-else-if="selectedAction === 'generate-password'"
          xmlns="http://www.w3.org/2000/svg"
          width="20"
          height="20"
          viewBox="0 0 24 24"
          fill="none"
          stroke="currentColor"
          stroke-width="2"
          class="size-5">
          <path d="M21 2l-2 2m-7.61 7.61a5.5 5.5 0 1 1-7.778 7.778 5.5 5.5 0 0 1 7.777-7.777zm0 0L15.5 7.5m0 0l3 3L22 7l-3-3m-3.5 3.5L19 4" />
        </svg>
      </span>
      <span class="relative z-10 flex flex-col items-start leading-tight">
        <span>{{ buttonLabel }}</span>
        <span
          v-if="subtitle"
          :id="subtitleId"
          class="text-xs font-normal wrap-anywhere opacity-75 sm:hidden">
          {{ subtitle }}
        </span>
      </span>
      <kbd
        v-if="showKeyboardHint"
        class="ml-1.5 hidden rounded bg-white/20 px-1.5 py-0.5
          text-xs font-normal opacity-70 sm:inline-block relative z-10">
        {{ shortcutHint }}
      </kbd>
    </button>

    <!--
      The toggle and its menu exist only when there is a second action to
      choose. With one action the control is a plain submit button.
    -->
    <!-- prettier-ignore-attribute class -->
    <button
      v-if="props.withGenerate"
      type="button"
      :class="[
        corners.rightCorner,
        textColorClass,
        rightButtonFocusClass,
        'flex items-center justify-center relative overflow-hidden group',
        'focus:z-10 focus:outline-none focus:ring-4 focus:ring-offset-2 dark:focus:ring-offset-slate-900',
        'border-l p-3.5 transition-all duration-300',
        'hover:opacity-100 hover:shadow-[0_8px_20px_-4px_var(--button-shadow-color)]',
        'active:scale-[0.98]',
        'disabled:cursor-not-allowed disabled:opacity-60',
      ]"
      :style="{
        backgroundColor: `${primaryColor}`,
        borderColor: `${primaryColor}`,
        '--tw-ring-color': ringColorStyle,
        '--tw-ring-opacity': '0.2',
        '--button-shadow-color': primaryColor || 'var(--color-brand-500)',
      }"
      ref="toggleRef"
      :disabled="props.isSubmitting"
      @click="handleDropdownToggle"
      data-testid="split-button-dropdown-toggle"
      :aria-label="t('web.LABELS.show_more_actions')"
      :aria-expanded="isDropdownOpen"
      :aria-controls="isDropdownOpen ? menuId : undefined">
      <!-- Gradient overlay for depth -->
      <span class="absolute inset-0 bg-gradient-to-br from-white/20 via-transparent to-transparent opacity-0 group-hover:opacity-100 transition-opacity duration-300" aria-hidden="true"></span>

      <svg
        xmlns="http://www.w3.org/2000/svg"
        width="20"
        height="20"
        viewBox="0 0 24 24"
        fill="none"
        stroke="currentColor"
        stroke-width="2"
        :class="['size-5 relative z-10 transition-transform duration-300', isDropdownOpen ? 'rotate-180' : '']">
        <polyline points="6 9 12 15 18 9" />
      </svg>
    </button>

    <!-- prettier-ignore-attribute class -->
    <div
      v-if="props.withGenerate && isDropdownOpen"
      :id="menuId"
      ref="dropdownRef"
      data-testid="split-button-dropdown"
      :data-placement="placement"
      :class="[cornerClass, placement === 'above' ? 'bottom-full mb-2' : 'top-full mt-2']"
      class="absolute right-0 z-10 w-52
        bg-white/95 backdrop-blur-md
        shadow-[0_8px_30px_rgba(0,0,0,0.12),0_2px_8px_rgba(0,0,0,0.08)]
        border border-gray-200/50
        dark:bg-gray-800/95 dark:border-gray-700/50
        dark:shadow-[0_8px_30px_rgba(0,0,0,0.4),0_2px_8px_rgba(0,0,0,0.2)]
        animate-[fadeSlideIn_0.2s_ease-out]">
      <!-- prettier-ignore-attribute class -->
      <button
        type="button"
        class="flex w-full items-center gap-3 border-0 bg-transparent px-4
          py-3 text-left text-gray-800 transition-all duration-200
          hover:bg-gray-100/80 hover:pl-5
          dark:text-gray-200 dark:hover:bg-gray-700/80
          group"
        @click="setAction('create-link', $event)"
        :aria-current="selectedAction === 'create-link' ? 'true' : undefined"
        data-testid="split-button-option-create-link">
        <span class="flex items-center text-current transition-transform duration-200 group-hover:scale-110">
          <svg
            xmlns="http://www.w3.org/2000/svg"
            width="20"
            height="20"
            viewBox="0 0 24 24"
            fill="none"
            stroke="currentColor"
            stroke-width="2"
            class="size-5">
            <rect
              x="3"
              y="11"
              width="18"
              height="11"
              rx="2"
              ry="2" />
            <path d="M7 11V7a5 5 0 0 1 10 0v4" />
          </svg>
        </span>
        <span class="font-medium">{{ t('web.LABELS.create_link_short') }}</span>
        <svg
          v-if="selectedAction === 'create-link'"
          xmlns="http://www.w3.org/2000/svg"
          width="16"
          height="16"
          viewBox="0 0 24 24"
          fill="none"
          stroke="currentColor"
          stroke-width="2.5"
          class="ml-auto size-4"
          aria-hidden="true">
          <polyline points="20 6 9 17 4 12" />
        </svg>
      </button>

      <!-- prettier-ignore-attribute class -->
      <button
        type="button"
        class="flex w-full items-center gap-3 border-0 bg-transparent px-4 py-3
          text-left text-gray-800 transition-all duration-200
          hover:bg-gray-100/80 hover:pl-5
          dark:text-gray-200 dark:hover:bg-gray-700/80
          group"
        @click="setAction('generate-password', $event)"
        :aria-current="selectedAction === 'generate-password' ? 'true' : undefined"
        data-testid="split-button-option-generate-password">
        <span class="flex items-center text-brand-500 dark:text-brand-400 transition-transform duration-200 group-hover:scale-110">
          <svg
            xmlns="http://www.w3.org/2000/svg"
            width="20"
            height="20"
            viewBox="0 0 24 24"
            fill="none"
            stroke="currentColor"
            stroke-width="2"
            class="size-5">
            <path
              d="M21 2l-2 2m-7.61 7.61a5.5 5.5 0 1 1-7.778 7.778 5.5 5.5 0 0 1 7.777-7.777zm0 0L15.5 7.5m0 0l3 3L22 7l-3-3m-3.5 3.5L19 4" />
          </svg>
        </span>
        <span class="font-medium">{{ t('web.COMMON.button_generate_secret_short') }}</span>
        <svg
          v-if="selectedAction === 'generate-password'"
          xmlns="http://www.w3.org/2000/svg"
          width="16"
          height="16"
          viewBox="0 0 24 24"
          fill="none"
          stroke="currentColor"
          stroke-width="2.5"
          class="ml-auto size-4"
          aria-hidden="true">
          <polyline points="20 6 9 17 4 12" />
        </svg>
      </button>
    </div>
  </div>
</template>
