import BasicFormAlerts from '@/shared/components/forms/BasicFormAlerts.vue';
import { createTestI18n } from '@tests/setup';
import { enableAutoUnmount, mount } from '@vue/test-utils';
import { afterEach, expect, it } from 'vitest';

enableAutoUnmount(afterEach);

it.each(['error', 'errors'] as const)('preserves plain messages passed through %s', (prop) => {
  const messages = ['First message', 'Second message'];
  const wrapper = mount(BasicFormAlerts, {
    props: { [prop]: messages },
    global: { plugins: [createTestI18n()], stubs: { OIcon: true } },
  });

  const items = wrapper.findAll('li');
  expect(items.map((item) => item.text())).toEqual(messages);
  expect(wrapper.find('li[id]').exists()).toBe(false);
});
