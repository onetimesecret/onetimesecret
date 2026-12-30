import { computed, ref, watch } from 'vue';

/** Return to the passphrase after a failed reveal in either confirmation layout. */
export function useRevealPassphraseFocus(props: {
  error: unknown;
  errorCode?: string | number | null;
}) {
  const passphraseInput = ref<HTMLInputElement>();
  const revealError = ref<HTMLElement>();

  // Only a validation response on the protected form calls for a correction.
  // Network and server failures still appear in the general alert.
  const passphraseRejected = computed(
    () => !!props.error && (props.errorCode === 422 || props.errorCode === '422')
  );

  watch(
    passphraseRejected,
    (rejected) => {
      const input = passphraseInput.value;
      if (!rejected || !input) return;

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

  return { passphraseInput, revealError, passphraseRejected };
}
