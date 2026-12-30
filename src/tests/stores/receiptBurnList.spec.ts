// src/tests/stores/receiptBurnList.spec.ts

import { useLocalReceiptStore } from '@/shared/stores/localReceiptStore';
import { useReceiptListStore } from '@/shared/stores/receiptListStore';
import { SupersededBurnError, useReceiptStore } from '@/shared/stores/receiptStore';
import type AxiosMockAdapter from 'axios-mock-adapter';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import guestBurnReceiptRouteOff from '../contracts/fixtures/api-v3-http/guest-burn-receipt-route-off.json';
import {
  mockBurnedReceiptDetailsRaw,
  mockBurnedReceiptRecordRaw,
  mockReceiptRecentDetails,
  mockReceiptRecentRecords,
  mockReceiptRecord,
  mockReceiptRecordRaw,
} from '../fixtures/receipt.fixture';
import { setupTestPinia } from '../setup';

const id = mockReceiptRecord.key;
const active = {
  ...mockReceiptRecentRecords[0],
  identifier: id,
  key: id,
  memo: 'Keep this memo',
  is_orphaned: false,
};
const other = { ...active, identifier: 'other', key: 'other' };
const snapshot = {
  records: [active, other],
  count: 2,
  details: {
    ...mockReceiptRecentDetails,
    pending_receipts: [active, other],
    revealed_receipts: [],
  },
};
const burned = {
  success: true,
  record: {
    ...mockBurnedReceiptRecordRaw,
    identifier: id,
    key: id,
    secret_identifier: null,
    is_destroyed: true,
  },
  details: mockBurnedReceiptDetailsRaw,
};
const listPath = '/api/v3/receipt/recent';

function delayedReply() {
  let finish!: (response: [number, unknown]) => void;
  const response = new Promise<[number, unknown]>((resolve) => {
    finish = resolve;
  });
  return { response, finish };
}

describe('recent receipts after a burn', () => {
  let api: AxiosMockAdapter;
  let receipt: ReturnType<typeof useReceiptStore>;

  beforeEach(async () => {
    const setup = await setupTestPinia();
    api = setup.axiosMock as AxiosMockAdapter;
    receipt = useReceiptStore();
    receipt.record = { ...mockReceiptRecord, identifier: id };
  });

  function burnAndLeave(guest = false) {
    const reply = delayedReply();
    receipt.setApiMode(guest ? 'public' : 'authenticated');
    api
      .onPost(`/api/v3${guest ? '/guest' : ''}/receipt/${id}/burn`)
      .replyOnce(() => reply.response);
    const request = receipt.burn(id);
    receipt.$reset();
    return { request, finish: reply.finish };
  }

  function guestList(withLinks = false) {
    const local = useLocalReceiptStore();
    local.clearReceipts();
    for (const key of [id, 'other']) {
      local.addReceipt({
        id: `row-${key}`,
        receiptExtid: key,
        secretExtid: withLinks ? `secret-${key}` : undefined,
        receiptShortid: 'same',
        secretShortid: 'same',
        shareDomain: null,
        hasPassphrase: false,
        ttl: 300,
        createdAt: Date.now(),
      });
    }
    return local;
  }

  it('updates only the matching guest row after Back, even without a share link', async () => {
    const local = guestList();
    const { request, finish } = burnAndLeave(true);
    receipt.setApiMode('authenticated');
    api.onPost('/api/v3/guest/receipts').reply(200, snapshot);
    expect(await local.refreshReceiptStatuses()).toBe(true);
    expect(local.localReceipts.some((row) => row.isBurned)).toBe(false);

    finish([200, burned]);
    await expect(request).resolves.toBeUndefined();
    expect(local.localReceipts.map((row) => !!row.isBurned)).toEqual([false, true]);
    expect(receipt.record).toBeNull();
    local.clearReceipts();
  });

  it('clears only the burned guest link when the response has no receipt after Back', async () => {
    const local = guestList(true);
    const { request, finish } = burnAndLeave(true);
    finish([200, guestBurnReceiptRouteOff.body]);

    await expect(request).resolves.toBeUndefined();
    const burnedRow = local.localReceipts.find((row) => row.receiptExtid === id);
    const otherRow = local.localReceipts.find((row) => row.receiptExtid === 'other');
    expect(burnedRow).toMatchObject({ receiptExtid: id, isBurned: true });
    expect(burnedRow).not.toHaveProperty('secretExtid');
    expect(otherRow).toMatchObject({ receiptExtid: 'other', secretExtid: 'secret-other' });
    expect(otherRow?.isBurned).toBeFalsy();
    expect(receipt.record).toBeNull();
    local.clearReceipts();
  });

  it.each(['list first', 'burn first'])(
    'keeps a confirmed burn across a list read (%s)',
    async (order) => {
      const list = useReceiptListStore();
      const { request, finish } = burnAndLeave();
      const read = delayedReply();
      api.onGet(listPath).replyOnce(() => read.response);
      const loading = list.fetchList();
      if (order === 'list first') {
        read.finish([200, snapshot]);
        await loading;
        expect(list.records?.[0].is_burned).toBe(false);
      }
      finish([200, burned]);
      await expect(request).resolves.toBeUndefined();
      if (order === 'burn first') read.finish([200, snapshot]);
      await loading;

      expect(list.records?.[0]).toMatchObject({
        identifier: id,
        is_burned: true,
        is_destroyed: true,
        state: 'burned',
        burned: new Date(burned.record.burned * 1000),
        secret_identifier: null,
        memo: active.memo,
      });
      expect(list.records?.[1].is_burned).toBe(false);
      expect(list.details?.pending_receipts?.map((r) => r.identifier)).toEqual(['other']);
      expect(list.details?.revealed_receipts).toMatchObject([{ identifier: id, is_burned: true }]);
      expect(receipt.record).toBeNull();
      expect(api.history.get).toHaveLength(1);
      expect(api.history.post).toHaveLength(1);
    }
  );

  it('updates the cached row when returning after confirmation and the refresh fails', async () => {
    const list = useReceiptListStore();
    api.onGet(listPath).replyOnce(200, snapshot).onGet(listPath).replyOnce(503);
    await list.fetchList();
    api.onPost(`/api/v3/receipt/${id}/burn`).replyOnce(200, burned);
    await receipt.burn(id);
    receipt.$reset();
    await expect(list.fetchList()).rejects.toThrow();
    expect(list.records?.[0].is_burned).toBe(true);
  });

  it.each([
    ['active receipt', { ...mockReceiptRecordRaw, identifier: id }],
    ['different receipt', { ...burned.record, identifier: other.identifier, key: other.key }],
    ['mismatched key', { ...burned.record, key: other.key }],
  ])('ignores an unconfirmed burn (%s)', async (_, record) => {
    const list = useReceiptListStore();
    api.onGet(listPath).replyOnce(200, snapshot);
    await list.fetchList();
    const { request, finish } = burnAndLeave();
    finish([200, { ...burned, record }]);
    await request;
    expect(list.records?.some((row) => row.is_burned)).toBe(false);
  });

  it('reports a malformed late reply without marking the row burned', async () => {
    const list = useReceiptListStore();
    api.onGet(listPath).replyOnce(200, snapshot);
    await list.fetchList();
    const { request, finish } = burnAndLeave();
    const log = vi.spyOn(console, 'error').mockImplementation(() => {});
    try {
      finish([200, {}]);
      await expect(request).rejects.toBeInstanceOf(SupersededBurnError);
    } finally {
      log.mockRestore();
    }
    expect(list.records?.[0].is_burned).toBe(false);
  });

  it('does not apply a previous session’s burn to a new list', async () => {
    const list = useReceiptListStore();
    const { request, finish } = burnAndLeave();
    list.$reset();
    api.onGet(listPath).replyOnce(200, snapshot);
    await list.fetchList();
    finish([200, burned]);
    await request;
    expect(list.records?.[0].is_burned).toBe(false);
  });
});
