// src/tests/apps/secret/components/SecretLinksTable.spec.ts
//
// The caller names the list with a plain aria-labelledby attribute. It is not
// a prop: the attribute falls through to the root group, which is the one
// element that carries the name.

import SecretLinksTable from '@/apps/secret/components/SecretLinksTable.vue';
import type { RecentSecretRecord } from '@/shared/composables/useRecentSecrets';
import { createTestingPinia } from '@pinia/testing';
import { createTestI18n } from '@tests/setup';
import { enableAutoUnmount, mount } from '@vue/test-utils';
import { afterEach, describe, expect, it, vi } from 'vitest';

function createRecord(id: string): RecentSecretRecord {
  return {
    id,
    extid: `receipt-${id}`,
    shortid: 'sec12345',
    secretExtid: `secret-${id}`,
    hasPassphrase: false,
    ttl: 3600,
    createdAt: new Date(),
    isPreviewed: false,
    isRevealed: false,
    isBurned: false,
    isExpired: false,
    isDestroyed: false,
    source: 'local',
    originalRecord: {} as RecentSecretRecord['originalRecord'],
  };
}

function mountTable(records: RecentSecretRecord[], createdReceiptId?: string) {
  return mount(SecretLinksTable, {
    props: { records, createdReceiptId },
    attrs: { 'aria-labelledby': 'recent-secrets-heading' },
    global: {
      plugins: [createTestI18n()],
      stubs: {
        SecretLinksTableRow: { template: '<li data-testid="row" />' },
        OIcon: { template: '<span />' },
      },
    },
  });
}

describe('SecretLinksTable labelling', () => {
  it('does not describe account history as links created in this session', () => {
    const earlier: RecentSecretRecord = {
      ...createRecord('earlier'),
      source: 'api',
      createdAt: new Date(Date.now() - 8 * 60 * 60 * 1000),
    };
    const wrapper = mountTable([earlier]);

    expect(wrapper.text()).not.toContain('web.LABELS.caption_recent_secrets');
    expect(wrapper.findAll('[data-testid="row"]')).toHaveLength(1);
  });

  it('keeps the session caption only while all rows are local', async () => {
    const local = createRecord('guest');
    const wrapper = mountTable([local]);
    expect(wrapper.text()).toContain('web.LABELS.caption_recent_secrets');
    await wrapper.setProps({ records: [local, { ...createRecord('account'), source: 'api' }] });
    expect(wrapper.text()).not.toContain('web.LABELS.caption_recent_secrets');
  });

  it('never confirms a row using its short ID or local key', () => {
    const withheld = { ...createRecord('same'), extid: undefined, shortid: 'same' };
    const wrapper = mountTable([withheld], 'same');
    expect(wrapper.find('[data-testid="created-receipt"]').exists()).toBe(false);
  });

  it.each([
    { isExpired: true },
    { isRevealed: true },
    { isBurned: true },
    { isDestroyed: true },
    { ttl: 0 },
    { secretExtid: undefined },
  ])('retires the creation cue when a refresh returns %o', async (change) => {
    const own = { ...createRecord('own'), isPreviewed: true };
    const other = { ...createRecord('other'), createdAt: new Date(own.createdAt.getTime() + 1000) };
    const wrapper = mountTable([other, own], own.extid);
    const cue = '[data-testid="created-receipt"]';
    expect(wrapper.find(cue).exists()).toBe(true);

    await wrapper.setProps({ records: [other, { ...own, ...change }] });
    expect(wrapper.find(cue).exists()).toBe(false);
  });

  it('declares no labelling prop that the attribute could miss', () => {
    // `aria-labelledby` never matched a prop named `ariaLabelledBy` (that
    // prop's attribute form is `aria-labelled-by`), so the prop stayed empty.
    const declared = Object.keys((SecretLinksTable as { props?: object }).props ?? {});

    expect(declared).toEqual(['records', 'createdReceiptId']);
  });

  it.each([
    ['with rows', [createRecord('a'), createRecord('b')]],
    ['when empty', []],
  ])('names the root group from the attribute and nothing inside it, %s', (_case, records) => {
    const wrapper = mountTable(records);

    expect(wrapper.attributes('role')).toBe('group');
    expect(wrapper.attributes('aria-labelledby')).toBe('recent-secrets-heading');
    expect(wrapper.findAll('[aria-labelledby]')).toHaveLength(1);
    expect(wrapper.findAll('[data-testid="row"]')).toHaveLength(records.length);
  });
});

describe('refresh while editing a receipt memo', () => {
  const button = 'button[class~="group/memo"]';
  const host = document.createElement('div');
  enableAutoUnmount(afterEach);
  afterEach(() => {
    host.remove();
    host.replaceChildren();
    vi.unstubAllGlobals();
  });

  async function openMemo() {
    vi.stubGlobal('IntersectionObserver', class {
      observe() {}
      disconnect() {}
    });
    const own: RecentSecretRecord = { ...createRecord('own'), source: 'api' };
    const newer: RecentSecretRecord = {
      ...createRecord('newer'),
      source: 'api',
      createdAt: new Date(own.createdAt.getTime() + 1000),
      memo: 'Original',
    };
    document.body.append(host);
    const wrapper = mount(SecretLinksTable, {
      attachTo: host,
      props: { records: [newer, own], createdReceiptId: own.extid },
      global: {
        plugins: [createTestI18n(), createTestingPinia({ createSpy: vi.fn })],
        stubs: { OIcon: true, RouterLink: true, Transition: false },
      },
    });
    await vi.dynamicImportSettled();
    const second = wrapper.findAll('li')[1];
    expect(second.get(button).text()).toContain('Original');
    await second.get(button).trigger('click');
    const input = second.get<HTMLInputElement>('input[type="text"]');
    return { wrapper, second, input, newer, own };
  }

  it.each([
    ['Enter', 'In progress'],
    ['Escape', ''],
  ])('keeps the editor in place until %s', async (key, draft) => {
    const { wrapper, second, input, newer, own } = await openMemo();
    await input.setValue(draft);
    input.element.setSelectionRange(0, draft.length);

    // Moving the input's ancestor can fire blur in Chromium even with a stable row key.
    await wrapper.setProps({ records: [{ ...newer }, { ...own, isRevealed: true }] });
    expect(wrapper.find('[data-testid="created-receipt"]').exists()).toBe(false);
    expect(wrapper.findAll('li')[1].element).toBe(second.element);
    expect(document.activeElement).toBe(input.element);
    expect(input.element.value).toBe(draft);
    expect(input.element.selectionEnd).toBe(draft.length);
    expect(wrapper.emitted('update:memo')).toBeUndefined();

    if (key === 'Enter') await input.setValue('Finished');
    await input.trigger('keydown', { key });
    await wrapper.vm.$nextTick();
    expect(wrapper.emitted('update:memo')).toEqual(
      key === 'Enter' ? [[newer.id, 'Finished']] : undefined
    );
    expect(wrapper.findAll('li')[0].element).toBe(second.element);
    expect(document.activeElement).toBe(second.get(button).element);
  });

  it('applies additions, removals and competing edits during the edit', async () => {
    const { wrapper, input, newer, own } = await openMemo();
    await input.setValue('Draft');
    const arrival: RecentSecretRecord = {
      ...createRecord('arrival'),
      source: 'api',
      createdAt: new Date(newer.createdAt.getTime() + 1000),
      memo: 'New arrival',
    };
    await wrapper.setProps({ records: [arrival, { ...newer, memo: 'Other edit' }, own] });
    await vi.dynamicImportSettled();
    expect(wrapper.findAll('li')[1].text()).toContain('Other edit');
    expect(wrapper.findAll('li')[2].text()).toContain('New arrival');
    await wrapper.setProps({ records: [arrival, newer] });
    expect(wrapper.findAll('li')).toHaveLength(2);
    expect(document.activeElement).toBe(input.element);
    expect(wrapper.emitted('update:memo')).toBeUndefined();
    await input.trigger('keydown', { key: 'Escape' });
    expect(wrapper.findAll('li')[0].text()).toContain('New arrival');
  });

  it('keeps the next click target in place through a blur save', async () => {
    const { wrapper, input, newer, own } = await openMemo();
    await input.setValue('Finished');
    const first = wrapper.findAll('li')[0];
    await wrapper.setProps({ records: [newer, { ...own, isRevealed: true }] });

    await first.get(button).trigger('mousedown');
    input.element.blur();
    await wrapper.vm.$nextTick();
    expect(wrapper.emitted('update:memo')).toEqual([[newer.id, 'Finished']]);
    expect(wrapper.findAll('li')[0].element).toBe(first.element);
    await first.get(button).trigger('mouseup');
    expect(wrapper.findAll('li')[1].element).toBe(first.element);
  });
});
