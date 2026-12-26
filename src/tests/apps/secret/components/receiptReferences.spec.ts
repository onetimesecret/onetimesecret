// src/tests/apps/secret/components/receiptReferences.spec.ts
import SecretLinksTable from '@/apps/secret/components/SecretLinksTable.vue';
import SecretReceiptTable from '@/apps/secret/components/SecretReceiptTable.vue';
import type { ReceiptList } from '@/schemas/shapes/v3/receipt';
import type { RecentSecretRecord } from '@/shared/composables/useRecentSecrets';
import { mockReceiptRecord } from '@/tests/fixtures/receipt.fixture';
import { createTestingPinia } from '@pinia/testing';
import { createTestI18n } from '@tests/setup';
import { enableAutoUnmount, mount, type VueWrapper } from '@vue/test-utils';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

enableAutoUnmount(afterEach);
beforeEach(() => {
  vi.stubGlobal(
    'IntersectionObserver',
    class {
      observe() {}
      disconnect() {}
    }
  );
});
afterEach(() => {
  vi.unstubAllGlobals();
});

function receipt(identifier: string, shortid: string, past = false): ReceiptList {
  return {
    ...mockReceiptRecord,
    identifier,
    shortid,
    secret_ttl: past ? 0 : 300,
    is_revealed: past,
    is_destroyed: past,
    show_recipients: false,
  };
}

function record(row: ReceiptList): RecentSecretRecord {
  return {
    id: row.identifier,
    extid: row.identifier,
    shortid: 'same',
    secretExtid: row.secret_identifier ?? undefined,
    createdAt: row.created,
    ttl: row.secret_ttl,
    hasPassphrase: false,
    isPreviewed: false,
    isRevealed: row.is_revealed,
    isDestroyed: row.is_destroyed,
    isBurned: false,
    isExpired: false,
    source: 'api',
    originalRecord: row,
  };
}

function labels(wrapper: VueWrapper): Record<string, string[]> {
  const links = wrapper.findAll('li a[aria-label]');
  return Object.fromEntries(
    links.map(
      (link) => [link.attributes('href'), [link.text(), link.attributes('aria-label')]] as const
    )
  );
}

describe('receipt link references', () => {
  it('keeps the session number for a guest', async () => {
    const guest = { ...record(receipt('local', 'ignored')), source: 'local' as const };
    const dashboard = mount(SecretLinksTable, {
      props: { records: [guest] },
      global: {
        plugins: [createTestI18n(), createTestingPinia({ createSpy: vi.fn })],
        stubs: { OIcon: true, RouterLink: { template: '<a><slot /></a>' } },
      },
    });
    await vi.waitFor(() => expect(dashboard.get('li a[aria-label]').text()).toBe('#1'));
  });

  it.each(['past0001', 'same0001'])(
    'keeps the same link names across tied times and groups (past ID %s)',
    async (pastId) => {
      const first = receipt('first', 'same0001');
      const next = receipt('next', 'same0002');
      const past = receipt('past', pastId, true);
      const global = {
        plugins: [createTestI18n(), createTestingPinia({ createSpy: vi.fn })],
        stubs: {
          OIcon: true,
          RouterLink: {
            props: ['to'],
            template: `<a :href="typeof to === 'string' ? to : '/receipt/' + to.params.receiptIdentifier"><slot /></a>`,
          },
        },
      };
      const dashboard = mount(SecretLinksTable, {
        global,
        props: { records: [past, first, next].map(record), createdReceiptId: first.identifier },
      });
      const recent = mount(SecretReceiptTable, {
        global,
        props: { pendingReceipts: [next, first], revealedReceipts: [past], isLoading: false },
      });
      await vi.waitFor(() => expect(Object.keys(labels(dashboard))).toHaveLength(3));
      const names = labels(recent);
      expect(new Set(Object.values(names).map(([, name]) => name)).size).toBe(3);
      expect(labels(dashboard)).toEqual(names);
      expect(names['/receipt/next']).toEqual(['#same0002', 'web.receipt.view_receipt #same0002']);

      await dashboard.setProps({ records: [record(next)] });
      expect(labels(dashboard)['/receipt/next']).toEqual(names['/receipt/next']);
    }
  );
});
