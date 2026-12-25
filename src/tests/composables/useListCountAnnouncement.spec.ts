// src/tests/composables/useListCountAnnouncement.spec.ts

import { useListCountAnnouncement } from '@/shared/composables/useListCountAnnouncement';
import { mount } from '@vue/test-utils';
import { describe, expect, it, vi } from 'vitest';
import { defineComponent, h, nextTick, ref } from 'vue';

// The message with its count, so a test can tell which count was announced.
vi.mock('vue-i18n', () => ({
  useI18n: () => ({
    t: (key: string, params?: { count?: number }) => `${key}:${params?.count}`,
  }),
}));

describe('useListCountAnnouncement', () => {
  const mountHost = (initialCount: number, initiallyLoaded: boolean) => {
    const count = ref(initialCount);
    const loaded = ref(initiallyLoaded);
    const wrapper = mount(
      defineComponent({
        setup() {
          const announcement = useListCountAnnouncement(
            () => count.value,
            () => loaded.value
          );
          return () => h('p', { role: 'status' }, announcement.value);
        },
      })
    );
    return { count, loaded, text: () => wrapper.text() };
  };

  it('is empty for the list the page loads with', async () => {
    const { count, loaded, text } = mountHost(0, false);

    count.value = 3;
    await nextTick();
    expect(text()).toBe('');

    loaded.value = true;
    await nextTick();
    expect(text()).toBe('');
  });

  it('is empty for a list that was already loaded', () => {
    expect(mountHost(2, true).text()).toBe('');
  });

  it('gives the new count when the list grows or shrinks after the load', async () => {
    const { count, text } = mountHost(2, true);

    count.value = 3;
    await nextTick();
    expect(text()).toBe('web.LABELS.items_count:3');

    count.value = 0;
    await nextTick();
    expect(text()).toBe('web.LABELS.items_count:0');
  });

  it('keeps its text when the count is written again unchanged', async () => {
    const { count, text } = mountHost(2, true);

    count.value = 2;
    await nextTick();
    expect(text()).toBe('');

    count.value = 1;
    await nextTick();
    count.value = 1;
    await nextTick();
    expect(text()).toBe('web.LABELS.items_count:1');
  });
});
