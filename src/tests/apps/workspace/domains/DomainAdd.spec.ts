import DomainAdd from '@/apps/workspace/domains/DomainAdd.vue';
import { useDomainsStore } from '@/shared/stores/domainsStore';
import { mockDomains } from '@/tests/fixtures/domains.fixture';
import { createTestingPinia } from '@pinia/testing';
import { createTestI18n } from '@tests/setup';
import { flushPromises, mount } from '@vue/test-utils';
import { afterEach, beforeEach, describe, expect, it, onTestFinished, vi } from 'vitest';

const push = vi.fn();
vi.mock('vue-router', () => ({
  useRouter: () => ({ push }),
  useRoute: () => ({ params: { orgid: 'org-1' } }),
}));

vi.mock('@/shared/composables/useDomainContext', () => ({
  useDomainContext: () => ({
    beginDomainAddition: () => ({ cancel: vi.fn(), finish: vi.fn() }),
  }),
}));

describe('Add Domain after a duplicate warning', () => {
  const existing = { ...mockDomains['domain-1'], display_domain: 'links.example.com' };

  beforeEach(() => {
    vi.useFakeTimers();
    push.mockClear();
  });

  afterEach(() => {
    vi.useRealTimers();
  });

  function setup() {
    const pinia = createTestingPinia({ initialState: { domains: { records: [existing] } } });
    const store = useDomainsStore(pinia);
    vi.mocked(store.addDomain).mockRejectedValueOnce(
      new Error('Domain already registered in your organization')
    );
    const wrapper = mount(DomainAdd, {
      global: { plugins: [pinia, createTestI18n()], stubs: { OIcon: true } },
    });
    onTestFinished(() => wrapper.unmount());
    const field = wrapper.get('input[name="domain"]');
    const submit = async () => {
      await wrapper.get('form').trigger('submit');
      await flushPromises();
    };
    return { store, wrapper, field, submit };
  }

  it('opens setup once when the owner leaves the original address alone', async () => {
    const { field, submit } = setup();
    await field.setValue(existing.display_domain);
    await submit();
    expect(push).not.toHaveBeenCalled();
    await vi.advanceTimersByTimeAsync(2000);
    expect(push).toHaveBeenCalledExactlyOnceWith(
      expect.objectContaining({ params: { orgid: 'org-1', extid: existing.extid } })
    );
  });

  it('keeps a correction typed after the warning', async () => {
    const { field, submit } = setup();
    await field.setValue(existing.display_domain);
    await submit();
    await field.setValue('second.example.com');
    await vi.advanceTimersByTimeAsync(2000);
    expect(push).not.toHaveBeenCalled();
  });

  it('keeps a different suggested address selected after the warning', async () => {
    const { field, submit, wrapper, store } = setup();
    await field.setValue('example.com');
    await vi.advanceTimersByTimeAsync(350);
    await wrapper.get('input[value="links"]').setValue();
    await submit();
    expect(store.addDomain).toHaveBeenCalledWith(existing.display_domain, 'org-1');
    await wrapper.get('input[value="share"]').setValue();
    await vi.advanceTimersByTimeAsync(2000);
    expect(push).not.toHaveBeenCalled();
  });

  it('does not start a redirect if the address changed during the list lookup', async () => {
    const { field, submit, store } = setup();
    let release!: () => void;
    const lookup = new Promise<void>((resolve) => {
      release = resolve;
    });
    vi.mocked(store.fetchList).mockReturnValueOnce(
      lookup.then(() => ({ records: [existing], shrimp: 'test' }))
    );
    await field.setValue(existing.display_domain);
    await submit();
    expect(store.fetchList).toHaveBeenCalledOnce();
    await field.setValue('second.example.com');
    release();
    await flushPromises();
    await vi.advanceTimersByTimeAsync(2000);
    expect(push).not.toHaveBeenCalled();
  });

  it('lets a second submission of the same address supersede the first', async () => {
    const { field, submit, store } = setup();
    await field.setValue(existing.display_domain);
    await submit();
    await vi.advanceTimersByTimeAsync(1000);
    vi.mocked(store.addDomain).mockRejectedValueOnce(
      new Error('Domain already registered in your organization')
    );
    await submit();
    expect(store.addDomain).toHaveBeenCalledTimes(2);
    await vi.advanceTimersByTimeAsync(1000);
    expect(push).not.toHaveBeenCalled();
    await vi.advanceTimersByTimeAsync(1000);
    expect(push).toHaveBeenCalledOnce();
  });
});
