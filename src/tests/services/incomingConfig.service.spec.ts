// src/tests/services/incomingConfig.service.spec.ts

import { IncomingConfigService } from '@/services/incomingConfig.service';
import { describe, expect, it, vi } from 'vitest';

const remove = vi.hoisted(() => vi.fn());
const put = vi.hoisted(() => vi.fn());
const get = vi.hoisted(() => vi.fn());
vi.mock('@/api', () => ({ createApi: () => ({ delete: remove, put, get }) }));

describe('Incoming status check', () => {
  it('passes the Discard deadline to the request and propagates a timeout', async () => {
    const timeout = new Error('Timed out');
    get.mockRejectedValueOnce(timeout);
    const check = IncomingConfigService.getConfigForDomain('demo', { timeout: 10_000 });
    await expect(check).rejects.toBe(timeout);
    expect(get).toHaveBeenCalledWith('/api/domains/demo/incoming-config', { timeout: 10_000 });
  });
});

describe('Incoming recipient changes', () => {
  it('reports a stale list without retrying or suppressing validation errors', async () => {
    const payload = { revision: 'previous', recipients: [], enabled: false };
    const invalid = { isAxiosError: true, response: { status: 422, data: { error_type: 'invalid' } } };
    put.mockRejectedValueOnce({
      isAxiosError: true,
      response: { status: 422, data: { error_type: 'conflict' } },
    }).mockRejectedValueOnce(invalid);

    await expect(IncomingConfigService.putConfigForDomain('demo', payload)).resolves.toBe('changed');
    expect(put).toHaveBeenCalledTimes(1);
    await expect(IncomingConfigService.putConfigForDomain('demo', payload)).rejects.toBe(invalid);
  });
});

describe('Incoming settings deletion', () => {
  it('sends the reviewed revision in the DELETE body and never retries a conflict', async () => {
    remove.mockRejectedValueOnce({
      isAxiosError: true,
      response: { status: 422, data: { error_type: 'conflict' } },
    });

    await expect(IncomingConfigService.deleteConfigForDomain('demo', 'previous')).resolves.toBe('changed');
    expect(remove).toHaveBeenCalledTimes(1);
    expect(remove).toHaveBeenCalledWith('/api/domains/demo/incoming-config', {
      data: { revision: 'previous' },
      timeout: 10_000,
    });
  });

  it('leaves unrelated failures to the normal error handler', async () => {
    const error = { isAxiosError: true, response: { status: 422, data: { error_type: 'invalid' } } };
    remove.mockRejectedValueOnce(error);
    await expect(IncomingConfigService.deleteConfigForDomain('demo', 'current')).rejects.toBe(error);
  });
});
