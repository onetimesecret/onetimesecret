import SecretLinksTable from '@/apps/secret/components/SecretLinksTable.vue';
import type { RecentSecretRecord } from '@/shared/composables/useRecentSecrets';
import { useRealRouter } from '@/tests/utils/routerSetup';
import { createTestingPinia } from '@pinia/testing';
import { createTestI18n } from '@tests/setup';
import { enableAutoUnmount, mount } from '@vue/test-utils';
import { afterEach, expect, it, vi } from 'vitest';
import { defineComponent, h, ref } from 'vue';
import { createMemoryHistory, createRouter, RouterView } from 'vue-router';

useRealRouter();
enableAutoUnmount(afterEach);
afterEach(() => {
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

async function openMemo(source: RecentSecretRecord['source'], refreshing = false) {
  vi.stubGlobal(
    'IntersectionObserver',
    class {
      observe() {}
      disconnect() {}
    }
  );
  const record = {
    id: 'row',
    extid: 'row',
    shortid: 'short',
    createdAt: new Date(),
    source,
    originalRecord: {},
    memo: 'first',
  } as RecentSecretRecord;
  const pending = ref(refreshing);
  const save = vi.fn();
  const page = defineComponent({
    setup: () => () =>
      h(SecretLinksTable, {
        records: [{ ...record, memoRefresh: pending.value ? 'pending' : undefined }],
        'onUpdate:memo': save,
      }),
  });
  const router = createRouter({
    history: createMemoryHistory(),
    routes: [
      { path: '/', component: page },
      { path: '/next', component: { template: '<div />' } },
    ],
  });
  await router.push('/');
  const wrapper = mount(RouterView, {
    global: {
      plugins: [router, createTestI18n(), createTestingPinia({ createSpy: vi.fn })],
      stubs: { OIcon: true, RouterLink: true, Transition: false },
    },
  });
  await vi.dynamicImportSettled();
  await wrapper.get('button[class~="group/memo"]').trigger('click');
  const input = wrapper.get<HTMLInputElement>('input[type="text"]');
  const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);
  const canUnload = () => window.dispatchEvent(new Event('beforeunload', { cancelable: true }));
  return { wrapper, router, record, input, pending, save, confirm, canUnload };
}

it('asks before leaving a deferred memo and releases both guards when it saves', async () => {
  const { wrapper, router, record, input, pending, save, confirm, canUnload } = await openMemo('api', true);
  await input.setValue('draft');
  await input.trigger('blur');
  await router.push('/next');
  expect(confirm).toHaveBeenCalledOnce();
  expect(router.currentRoute.value.path).toBe('/');
  expect(canUnload()).toBe(false);
  expect(save).not.toHaveBeenCalled();

  pending.value = false;
  await wrapper.vm.$nextTick();
  expect(save).toHaveBeenCalledExactlyOnceWith(record.id, 'draft');
  expect(canUnload()).toBe(true);
  await router.push('/next');
  expect(router.currentRoute.value.path).toBe('/next');
  expect(confirm).toHaveBeenCalledOnce();
});

it.each([
  ['api', 500],
  ['local', 100],
] as const)('keeps a long %s memo editable until it fits', async (source, max) => {
  const { wrapper, record, input, save, canUnload } = await openMemo(source);
  // Native maxlength would discard part of a paste before Vue sees it.
  expect(input.attributes('maxlength')).toBeUndefined();
  const reference = 'a'.repeat(max - 2) + '📎8';
  await input.setValue(reference + '9');
  await input.trigger('keydown', { key: 'Enter' });
  await input.trigger('blur');

  expect(save).not.toHaveBeenCalled();
  expect(canUnload()).toBe(false);
  expect(input.element.value).toBe(reference + '9');
  expect(input.attributes('aria-invalid')).toBe('true');
  const warning = wrapper.get('[role="alert"]');
  expect(input.attributes('aria-describedby')).toBe(warning.attributes('id'));
  expect(warning.text()).toContain('incoming.validation_reference_too_long');

  await input.setValue(reference);
  expect(wrapper.find('[role="alert"]').exists()).toBe(false);
  await input.trigger('blur');
  expect(save).toHaveBeenCalledExactlyOnceWith(record.id, reference);
  expect(canUnload()).toBe(true);
});

it.each(['correct', 'cancel'])('guards a memo across validation errors until %s', async (action) => {
  const { wrapper, router, record, input, save, confirm, canUnload } = await openMemo('api');
  const prefix = 'x'.repeat(490);
  for (const draft of [prefix + 'x<CASE-246>', prefix + '<CASE-246>']) {
    await input.setValue(draft);
    await input.trigger('keydown', { key: 'Enter' });
    await input.trigger('blur');
    expect(save).not.toHaveBeenCalled();
    expect(canUnload()).toBe(false);
    await router.push('/next');
    expect(router.currentRoute.value.path).toBe('/');
    expect(input.element.value).toBe(draft);
  }
  expect(confirm).toHaveBeenCalledTimes(2);
  expect(wrapper.get('[role="alert"]').text()).toBe('incoming.validation_reference_plain_text');

  if (action === 'cancel') {
    await input.trigger('keydown', { key: 'Escape' });
    expect(save).not.toHaveBeenCalled();
  } else {
    await input.setValue(prefix + 'CASE-246');
    await input.trigger('blur');
    expect(save).toHaveBeenCalledExactlyOnceWith(record.id, prefix + 'CASE-246');
  }
  expect(canUnload()).toBe(true);
  await router.push('/next');
  expect(router.currentRoute.value.path).toBe('/next');
  expect(confirm).toHaveBeenCalledTimes(2);
});
