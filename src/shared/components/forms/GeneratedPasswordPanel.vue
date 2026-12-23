<!-- src/shared/components/forms/GeneratedPasswordPanel.vue -->

<script setup lang="ts">
  /**
   * The password a creator just generated, with its link, below the creation
   * form. Shown while the receipt page is turned off, because that page is
   * where the password is shown otherwise (see useGeneratedPassword).
   *
   * Render it outside the form element: its buttons are not the form's, and
   * Cmd/Ctrl+Enter in here must not generate another password.
   *
   * The panel takes the keyboard focus when it appears. The form disables its
   * fields during the request, so nothing else has the focus then, and a
   * screen reader starts at the heading. The form places the focus after
   * `dismiss`, because the button that was pressed goes away with the panel.
   */
  import type { GeneratedPassword } from '@/shared/composables/useGeneratedPassword';
  import OIcon from '@/shared/components/icons/OIcon.vue';
  import CopyButton from '@/shared/components/ui/CopyButton.vue';
  import { useRestoreFocus } from '@/shared/composables/useRestoreFocus';
  import { computed, onMounted, ref, useId, watch } from 'vue';
  import { useI18n } from 'vue-i18n';

  const props = defineProps<{ password: GeneratedPassword }>();

  defineEmits<{
    /** The creator is done with the password. */
    (e: 'dismiss'): void;
  }>();

  const { t } = useI18n();
  const id = useId();

  const fields = computed(() => [
    {
      name: 'password',
      label: t('web.secrets.generated_password_label'),
      text: props.password.value,
    },
    ...(props.password.shareUrl
      ? [{ name: 'link', label: t('web.LABELS.secret_link'), text: props.password.shareUrl }]
      : []),
  ]);

  const panel = ref<HTMLElement | null>(null);
  const heading = ref<HTMLElement | null>(null);
  const inputs = ref<HTMLInputElement[]>([]);
  const manualCopy = ref<string | null>(null);

  const focusHeading = useRestoreFocus(heading);
  const present = async () => {
    manualCopy.value = null;
    await focusHeading();
    // Below a tall form the panel can be out of view. jsdom has no scrollIntoView.
    panel.value?.scrollIntoView?.({ block: 'nearest' });
  };
  onMounted(present);
  watch(() => props.password, present);

  /** The clipboard refused the text: select it for the keyboard instead. */
  const offerManualCopy = (name: string, focusUnchanged: boolean) => {
    manualCopy.value = name;
    if (!focusUnchanged) return;
    const input = inputs.value.find((element) => element.name === name);
    input?.focus();
    input?.select();
  };
</script>

<template>
  <!-- prettier-ignore-attribute class -->
  <section
    ref="panel"
    :aria-labelledby="`${id}-heading`"
    :aria-describedby="`${id}-note`"
    data-testid="generated-password-panel"
    class="rounded-lg border border-gray-200 bg-white p-5 shadow-sm
      dark:border-gray-700 dark:bg-gray-800"
    @keydown.enter.stop>
    <h2
      :id="`${id}-heading`"
      ref="heading"
      tabindex="-1"
      class="w-fit text-base font-medium text-gray-900 dark:text-white">
      {{ t('web.secrets.generated_password_title') }}
    </h2>

    <!-- prettier-ignore-attribute class -->
    <p
      :id="`${id}-note`"
      class="mt-1 flex items-center gap-2 text-sm text-gray-700 dark:text-gray-300">
      <OIcon
        collection="material-symbols"
        name="warning"
        class="size-4 shrink-0 text-amber-600 dark:text-amber-400"
        aria-hidden="true" />
      {{ t('web.receipt.only_see_once') }}
    </p>

    <div
      v-for="field in fields"
      :key="field.name"
      class="mt-4">
      <label
        :for="`${id}-${field.name}`"
        class="mb-1 block text-sm text-gray-600 dark:text-gray-300">
        {{ field.label }}
      </label>
      <div class="flex items-center gap-3">
        <!-- prettier-ignore-attribute class -->
        <input
          :id="`${id}-${field.name}`"
          ref="inputs"
          :name="field.name"
          :value="field.text"
          type="text"
          readonly
          autocomplete="off"
          spellcheck="false"
          :data-testid="`generated-password-${field.name}`"
          class="w-full min-w-0 rounded-md border border-gray-200 bg-gray-50 px-3 py-2
            font-mono text-sm text-gray-900
            focus:border-brand-500 focus:ring-1 focus:ring-brand-500
            dark:border-gray-700 dark:bg-gray-900 dark:text-gray-100" />
        <CopyButton
          role="group"
          :aria-label="field.label"
          class="shrink-0 leading-none"
          :text="field.text"
          :testid="`generated-password-copy-${field.name}`"
          @copied="manualCopy = null"
          @copy-failed="(focusUnchanged) => offerManualCopy(field.name, focusUnchanged)" />
      </div>
    </div>

    <p
      role="status"
      class="text-sm text-gray-700 dark:text-gray-300">
      <span
        v-if="manualCopy"
        class="mt-3 block">
        {{ t('web.secrets.generated_password_copy_manually') }}
      </span>
    </p>

    <div class="mt-4 flex justify-end">
      <!-- prettier-ignore-attribute class -->
      <button
        type="button"
        data-testid="generated-password-dismiss"
        class="rounded-md border border-gray-300 px-3 py-1.5 text-sm font-medium text-gray-700
          hover:bg-gray-100
          dark:border-gray-600 dark:text-gray-200 dark:hover:bg-gray-700"
        @click="$emit('dismiss')">
        {{ t('web.LABELS.dismiss') }}
      </button>
    </div>
  </section>
</template>
