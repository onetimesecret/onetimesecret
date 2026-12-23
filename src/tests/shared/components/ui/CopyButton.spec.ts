// src/tests/shared/components/ui/CopyButton.spec.ts

import CopyButton from '@/shared/components/ui/CopyButton.vue';
import { createTestI18n } from '@tests/setup';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { defineComponent, h } from 'vue';

enableAutoUnmount(afterEach);
afterEach(() => vi.restoreAllMocks());

describe('CopyButton', () => {
  // The organization settings have one inside the form that saves them.
  it('copies without submitting the form it is in', async () => {
    const writeText = vi.fn().mockResolvedValue(undefined);
    vi.spyOn(window, 'navigator', 'get').mockReturnValue({
      clipboard: { writeText },
    } as unknown as Navigator);
    const submitted = vi.fn((event: Event) => event.preventDefault());
    const form = defineComponent({
      render: () => h('form', { onSubmit: submitted }, [h(CopyButton, { text: 'synthetic' })]),
    });
    const wrapper = mount(form, {
      attachTo: document.body,
      global: { plugins: [createTestI18n()], stubs: { OIcon: true } },
    });

    wrapper.get<HTMLButtonElement>('button').element.click();
    await flushPromises();

    expect(writeText).toHaveBeenCalledExactlyOnceWith('synthetic');
    expect(submitted).not.toHaveBeenCalled();
  });
});
