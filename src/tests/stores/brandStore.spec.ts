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

describe('independent Brand editors', () => {
  const font = { font_family: 'serif' } as const;
  const delivery = { instructions_pre_reveal: 'South desk' };

  it.each([
    { first: delivery, second: font },
    { first: font, second: delivery },
  ])('preserves the first save when an older editor changes $second', async ({ first, second }) => {
    const { store, mock } = await setupSave();
    let record = { ...instructions, font_family: 'sans' };
    mock.onGet(endpoint).reply(() => [200, { record }]);
    mock.onPut(endpoint).reply((request) => {
      record = { ...record, ...JSON.parse(request.data).brand };
      return [200, { record }];
    });

    const a = await store.fetchSettings('first');
    const b = await store.fetchSettings('first');
    await store.updateSettings('first', { ...a, ...first }, a);
    const saved = await store.updateSettings('first', { ...b, ...second }, b);

    expect(mock.history.put.map((request) => JSON.parse(request.data).brand)).toEqual([first, second]);
    expect(saved).toMatchObject({ ...delivery, ...font });
    await expect(store.fetchSettings('first')).resolves.toMatchObject({ ...delivery, ...font });
  });

  it('saves the color and its text contrast together when another write follows the check', async () => {
    const { store, mock } = await setupSave();
    let record = { primary_color: '#111111', button_text_light: true };
    mock.onGet(endpoint).reply(() => [200, { record }]);
    mock.onPut(endpoint).reply((request) => {
      // A second window saved white with dark text between our GET and PUT.
      record = {
        primary_color: '#ffffff',
        button_text_light: false,
        ...JSON.parse(request.data).brand,
      };
      return [200, { record }];
    });
    const original = await store.fetchSettings('first');
    const black = { primary_color: '#000000', button_text_light: true };

    await store.updateSettings('first', { ...original, ...black }, original);

    expect(JSON.parse(mock.history.put[0].data).brand).toEqual(black);
    await expect(store.fetchSettings('first')).resolves.toMatchObject(black);
  });

  it('blocks the whole save if the same instruction changed, including a clear', async () => {
    const { store, mock } = await setupSave();
    mock.onGet(endpoint).replyOnce(200, { record: instructions });
    mock.onGet(endpoint).reply(200, { record: delivery });
    mock.onPut(endpoint).reply(200, { record: {} });
    const original = await store.fetchSettings('first');
    const draft = { ...original, ...font, instructions_pre_reveal: '' };

    const result = await store.updateSettings('first', draft, original);

    expect(mock.history.put).toHaveLength(0);
    expect(result).toBe('conflict');
  });

  it('checks again after a failed read and sends an explicit clear on retry', async () => {
    const { store, mock } = await setupSave();
    mock.onGet(endpoint).replyOnce(200, { record: instructions });
    mock.onGet(endpoint).replyOnce(503);
    mock.onGet(endpoint).reply(200, { record: instructions });
    const clear = { instructions_pre_reveal: '' };
    mock.onPut(endpoint).reply(200, { record: { ...instructions, ...clear } });
    const original = await store.fetchSettings('first');
    const draft = { ...original, ...clear };

    await expect(store.updateSettings('first', draft, original)).resolves.toBe('unavailable');
    expect(mock.history.put).toHaveLength(0);
    await expect(store.updateSettings('first', draft, original)).resolves.toMatchObject(clear);
    expect(JSON.parse(mock.history.put[0].data).brand).toEqual(clear);
  });
});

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
    expect(other).toMatchObject({ locale: 'de' });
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
