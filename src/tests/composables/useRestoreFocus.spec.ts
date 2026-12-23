// src/tests/composables/useRestoreFocus.spec.ts

import { useRestoreFocus } from '@/shared/composables/useRestoreFocus';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ref } from 'vue';

describe('useRestoreFocus', () => {
  let trigger: HTMLButtonElement;
  let other: HTMLButtonElement;

  beforeEach(() => {
    trigger = document.createElement('button');
    other = document.createElement('button');
    document.body.append(trigger, other);
  });

  afterEach(() => {
    trigger.remove();
    other.remove();
  });

  it('focuses the target, without scrolling, when nothing has focus', async () => {
    const focus = vi.spyOn(trigger, 'focus');
    const restoreFocus = useRestoreFocus(ref(trigger));

    await restoreFocus();

    expect(document.activeElement).toBe(trigger);
    expect(focus).toHaveBeenCalledWith({ preventScroll: true });
  });

  it('focuses the target after the focused element is removed', async () => {
    const closing = document.createElement('button');
    document.body.append(closing);
    closing.focus();
    const restoreFocus = useRestoreFocus(ref(trigger));

    const restored = restoreFocus();
    closing.remove();
    await restored;

    expect(document.activeElement).toBe(trigger);
  });

  it('leaves focus on a control the visitor moved to', async () => {
    other.focus();
    const restoreFocus = useRestoreFocus(ref(trigger));

    await restoreFocus();

    expect(document.activeElement).toBe(other);
  });

  it('does nothing when the panel is open again', async () => {
    const isOpen = ref(false);
    const restoreFocus = useRestoreFocus(ref(trigger), isOpen);

    const restored = restoreFocus();
    isOpen.value = true;
    await restored;

    expect(document.activeElement).toBe(document.body);
  });

  it.each([
    ['is disabled', () => (trigger.disabled = true)],
    ['has left the page', () => trigger.remove()],
  ])('does nothing when the target %s', async (_name, change) => {
    change();
    const restoreFocus = useRestoreFocus(ref(trigger));

    await restoreFocus();

    expect(document.activeElement).toBe(document.body);
  });

  it('does nothing without a target', async () => {
    const restoreFocus = useRestoreFocus(ref(null));

    await expect(restoreFocus()).resolves.toBeUndefined();
  });
});
