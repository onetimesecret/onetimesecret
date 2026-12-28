// src/tests/stores/brandStore.spec.ts

import { useBrandStore } from '@/shared/stores/brandStore';
import { flushPromises } from '@vue/test-utils';
import { describe, expect, it } from 'vitest';

import { setupTestPinia } from '../setup';

const endpoint = '/api/domains/first/brand';
const instructions = {
  instructions_pre_reveal: 'North desk',
  instructions_post_reveal: 'Record 1',
};

async function setupSave() {
  const { axiosMock } = await setupTestPinia();
  const store = useBrandStore();
  let release!: () => void;
  const gate = new Promise<void>((resolve) => {
    release = resolve;
  });

  return { store, mock: axiosMock!, gate, release };
}

describe('reopening Brand during a save', () => {
  it('reads the saved instructions before the next edit, without delaying other domains', async () => {
    const { store, mock, gate, release } = await setupSave();
    let record = { instructions_pre_reveal: '', instructions_post_reveal: '' };
    mock.onPut(endpoint).replyOnce(async () => {
      await gate;
      record = instructions;
      return [200, { record }];
    });
    mock.onGet(endpoint).reply(() => [200, { record: { ...record, locale: 'fr_FR' } }]);
    mock.onGet('/api/domains/other/brand').reply(200, { record: { locale: 'de' } });

    const saving = store.updateSettings('first', instructions);
    const reopened = store.fetchSettings('first');
    const other = await store.fetchSettings('other');
    const reads = mock.history.get.map((request) => request.url);
    release();
    await saving;

    expect(other.locale).toBe('de');
    expect(await reopened).toMatchObject({ ...instructions, locale: 'fr_FR' });
    expect(reads).toEqual(['/api/domains/other/brand']);
    expect(store.getSettings('first')).toMatchObject({ ...instructions, locale: 'fr_FR' });
  });

  it.each([200, 422])('orders writes per domain after a %i response', async (status) => {
    const { store, mock, gate, release } = await setupSave();
    const latest = { ...instructions, instructions_pre_reveal: 'South desk' };
    let record = {};
    mock.onPut(endpoint).replyOnce(async () => {
      await gate;
      if (status === 200) record = instructions;
      return [status, { record }];
    });
    mock.onPut(endpoint).replyOnce((request) => {
      record = JSON.parse(request.data).brand;
      return [200, { record }];
    });
    mock.onGet(endpoint).reply(() => [200, { record }]);
    mock.onPut('/api/domains/other/brand').reply(200, { record: { locale: 'de' } });

    const first = store.updateSettings('first', instructions);
    const draft = { ...latest };
    const second = store.updateSettings('first', draft);
    draft.instructions_pre_reveal = 'Unsubmitted';
    const reopened = store.fetchSettings('first');
    const other = await store.updateSettings('other', { locale: 'de' });
    await flushPromises();
    const earlyWrites = mock.history.put.map((request) => request.url);
    const earlyReads = mock.history.get.length;
    release();

    if (status === 422) await expect(first).rejects.toThrow();
    else await expect(first).resolves.toMatchObject(instructions);
    await expect(second).resolves.toMatchObject(latest);
    expect(other.locale).toBe('de');
    expect(earlyWrites).toEqual([endpoint, '/api/domains/other/brand']);
    expect(earlyReads).toBe(0);
    expect(record).toMatchObject(latest);
    await expect(reopened).resolves.toMatchObject(latest);
    expect(store.getSettings('first')).toMatchObject(latest);
  });

  it('reports a rejected save to its caller and still reloads the previous settings', async () => {
    const { store, mock, gate, release } = await setupSave();
    mock.onPut(endpoint).replyOnce(async () => {
      await gate;
      return [422, { message: 'Invalid settings' }];
    });
    mock.onGet(endpoint).reply(200, { record: { instructions_pre_reveal: 'Original' } });

    const saving = store.updateSettings('first', instructions);
    const reopened = store.fetchSettings('first');
    await flushPromises();
    const earlyReads = mock.history.get.length;
    release();

    await expect(saving).rejects.toThrow();
    await expect(reopened).resolves.toMatchObject({ instructions_pre_reveal: 'Original' });
    expect(earlyReads).toBe(0);
    expect(mock.history.get).toHaveLength(1);
  });
});
