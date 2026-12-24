import { ref, watch } from 'vue';

/** Return to the passphrase after a failed reveal in either confirmation layout. */
export function useRevealPassphraseFocus(error: () => unknown) {
  const passphraseInput = ref<HTMLInputElement>();
  const revealError = ref<HTMLElement>();

  watch(
    error,
    (message) => {
      const input = passphraseInput.value;
      if (!message || !input) return;

      // Disabling the submit button can leave focus on the document body.
      // Respect a recipient who moved elsewhere while waiting for the reply.
      const active = document.activeElement;
      if (active !== document.body && !input.form?.contains(active)) return;

      input.focus({ preventScroll: true });
      // The error appears below the field on standard pages and above it on
      // branded ones. Keep both visible, prioritizing the field if space runs out.
      const nearest = { block: 'nearest', inline: 'nearest' } as const;
      revealError.value?.scrollIntoView?.(nearest);
      input.scrollIntoView?.(nearest);
    },
    { flush: 'post' }
  );

  return { passphraseInput, revealError };
}
