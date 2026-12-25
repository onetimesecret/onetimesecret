// src/shared/composables/useClipboard.ts

import { ref, computed, onUnmounted } from 'vue'

export function useClipboard() {
  const isCopied = ref(false)
  let resetTimerId: ReturnType<typeof setTimeout> | null = null
  let unmounted = false

  // Check if clipboard API is available (requires secure context: HTTPS or localhost)
  const isClipboardAvailable = computed(() => typeof navigator !== 'undefined' && 'clipboard' in navigator)

  /**
   * Copy text to clipboard
   * @param text - The text to copy
   * @returns true if successful, false otherwise
   */
  const copyToClipboard = async (text: string): Promise<boolean> => {
    if (!isClipboardAvailable.value) {
      console.error('Clipboard API not available. Requires secure context (HTTPS or localhost).')
      return false
    }

    try {
      await navigator.clipboard.writeText(text)
      // Preserve the write result without scheduling UI work after teardown.
      if (unmounted) return true
      isCopied.value = true
      if (resetTimerId !== null) {
        clearTimeout(resetTimerId)
      }
      resetTimerId = setTimeout(() => {
        isCopied.value = false
        resetTimerId = null
      }, 2000)
      return true
    } catch (err) {
      console.error('Failed to copy text: ', err)
      return false
    }
  }

  onUnmounted(() => {
    unmounted = true
    if (resetTimerId !== null) {
      clearTimeout(resetTimerId)
      resetTimerId = null
    }
  })

  return {
    isCopied,
    isClipboardAvailable,
    copyToClipboard
  }
}
