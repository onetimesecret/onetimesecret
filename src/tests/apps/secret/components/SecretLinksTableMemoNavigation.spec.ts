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

it('asks before leaving a deferred memo and releases both guards when it saves', async () => {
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
    source: 'api',
    originalRecord: {},
    memo: 'first',
  } as RecentSecretRecord;
  const pending = ref(true);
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
  const input = wrapper.get('input[maxlength="100"]');
  await input.setValue('draft');
  await input.trigger('blur');
  const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);
  const canUnload = () => window.dispatchEvent(new Event('beforeunload', { cancelable: true }));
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
