// src/tests/services/incomingConfig.service.spec.ts

import { IncomingConfigService } from '@/services/incomingConfig.service';
import { describe, expect, it, vi } from 'vitest';

const remove = vi.hoisted(() => vi.fn());
vi.mock('@/api', () => ({ createApi: () => ({ delete: remove }) }));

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
