<!-- src/shared/components/forms/GenerateDraftNote.vue -->

<script setup lang="ts">
  /**
   * Note for the generator panel of a secret creation form, shown while the
   * content field still has text.
   *
   * Generate does not run over a typed draft, and the content field is
   * hidden in Generate mode. Without this note the submit button is off with
   * nothing on screen to say why. The note gives the reason and the two ways
   * out: go back to the text, or clear it.
   *
   * The form owns the draft and the selected action, so both actions are
   * events; the form also moves focus, because the button that was clicked
   * goes away with the note.
   */
  import { useI18n } from 'vue-i18n';

  const { t } = useI18n();

  defineEmits<{
    /** Return to the content field, keeping the text. */
    (e: 'back'): void;
    /** Remove the text so a password can be generated. */
    (e: 'clear'): void;
  }>();
</script>

<template>
  <!-- prettier-ignore-attribute class -->
  <div
    data-testid="generate-draft-note"
    class="mx-auto max-w-md rounded-md border border-amber-300/80 bg-amber-50/90
      p-3 text-sm text-amber-900
      dark:border-amber-500/40 dark:bg-amber-950/40 dark:text-amber-100">
    <p role="status">
      {{ t('web.homepage.generate_draft_note') }}
    </p>
    <div class="mt-3 flex flex-wrap justify-center gap-2">
      <!-- prettier-ignore-attribute class -->
      <button
        type="button"
        data-testid="generate-draft-back"
        class="rounded-md bg-amber-900 px-3 py-1.5 text-sm font-medium text-white
          hover:bg-amber-800
          focus:ring-2 focus:ring-amber-600 focus:ring-offset-2 focus:outline-none
          dark:bg-amber-200 dark:text-amber-950 dark:hover:bg-amber-100
          dark:focus:ring-offset-slate-900"
        @click="$emit('back')">
        {{ t('web.homepage.generate_draft_back') }}
      </button>
      <!-- prettier-ignore-attribute class -->
      <button
        type="button"
        data-testid="generate-draft-clear"
        class="rounded-md border border-amber-900/40 px-3 py-1.5 text-sm font-medium
          text-amber-900 hover:bg-amber-100
          focus:ring-2 focus:ring-amber-600 focus:ring-offset-2 focus:outline-none
          dark:border-amber-200/40 dark:text-amber-100 dark:hover:bg-amber-900/40
          dark:focus:ring-offset-slate-900"
        @click="$emit('clear')">
        {{ t('web.homepage.generate_draft_clear') }}
      </button>
    </div>
  </div>
</template>
