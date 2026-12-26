// src/tests/apps/secret/components/SecretLinksTable.spec.ts
//
// The caller names the list with a plain aria-labelledby attribute. It is not
// a prop: the attribute falls through to the root group, which is the one
// element that carries the name.

import SecretLinksTable from '@/apps/secret/components/SecretLinksTable.vue';
import type { RecentSecretRecord } from '@/shared/composables/useRecentSecrets';
import { createTestI18n } from '@tests/setup';
import { mount } from '@vue/test-utils';
import { describe, expect, it } from 'vitest';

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
