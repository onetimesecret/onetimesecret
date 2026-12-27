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
