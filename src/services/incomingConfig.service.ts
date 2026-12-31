// src/services/incomingConfig.service.ts

/**
 * Domain Incoming Configuration Service
 *
 * CRUD operations for the per-domain incoming-secrets recipients
 * configuration. Backed by the `Onetime::CustomDomain::IncomingConfig`
 * Familia model and the
 * `/api/domains/:extid/incoming-config` Logic endpoints.
 *
 * The admin endpoint returns plaintext `{email, name}` recipients so the
 * client can round-trip the full list on save (single source of truth).
 * Anonymous-sender flows hit a different endpoint that returns hashed
 * digests — that path is unaffected.
 */

import { createApi } from '@/api';
import type { DeleteDomainIncomingConfigRequest, PutDomainIncomingConfigRequest } from '@/schemas/api/domains/requests/incoming-config';
import {
  getDomainIncomingConfigResponseSchema,
  putDomainIncomingConfigResponseSchema,
} from '@/schemas/api/domains/responses/incoming-config';
import type { CustomDomainIncomingConfig } from '@/schemas/shapes/domains/incoming-config';
import { gracefulParse, strictParse } from '@/utils/schemaValidation';
import { isAxiosError } from 'axios';

const $api = createApi();
// Reopening Incoming waits for an outstanding write. Bound that wait if the reply stalls.
const WRITE_TIMEOUT_MS = 10_000;

/**
 * Wrapper for incoming-config responses.
 *
 * `record` is the parsed config. The GetIncomingConfig endpoint returns
 * an empty/unconfigured state (enabled=false, recipients=[]) when no
 * IncomingConfig record exists, so consumers do not need to handle a
 * 404-as-missing case the way SsoService does — only true domain-not-found
 * 404s reach the caller.
 */
export interface IncomingConfigResponse {
  record: CustomDomainIncomingConfig;
}

function isConflict(err: unknown) {
  return isAxiosError(err) && err.response?.status === 422 &&
    err.response.data?.error_type === 'conflict';
}

export const IncomingConfigService = {
  /**
   * Get the incoming configuration for a domain.
   *
   * Returns the empty/unconfigured state when no IncomingConfig record
   * exists (enabled=false, recipients=[]). A 404 means the domain itself
   * doesn't exist and is allowed to propagate.
   *
   * @param domainExtId - Domain external ID
   */
  async getConfigForDomain(
    domainExtId: string,
    options?: { timeout: number }
  ): Promise<IncomingConfigResponse> {
    const response = await $api.get(`/api/domains/${domainExtId}/incoming-config`, options);
    const result = gracefulParse(
      getDomainIncomingConfigResponseSchema,
      response.data,
      'GetDomainIncomingConfigResponse',
    );
    if (!result.ok) {
      console.error('Failed to parse incoming-config response:', result.error);
      throw new Error('Failed to parse incoming-config response from server');
    }
    return { record: result.data.record };
  },

  /**
   * A supplied list replaces all recipients. Let the editor review a
   * conflict before trying again with a different revision.
   */
  async putConfigForDomain(
    domainExtId: string,
    payload: PutDomainIncomingConfigRequest,
  ): Promise<IncomingConfigResponse | 'changed'> {
    try {
      const response = await $api.put(`/api/domains/${domainExtId}/incoming-config`, payload, {
        timeout: WRITE_TIMEOUT_MS,
      });
      const validated = strictParse(putDomainIncomingConfigResponseSchema, response.data);
      return { record: validated.record };
    } catch (err) {
      if (payload.recipients && isConflict(err)) return 'changed';
      throw err;
    }
  },

  /**
   * Delete the incoming configuration for a domain.
   *
   * A conflict requires review, never a retry with a newer revision.
   */
  async deleteConfigForDomain(
    domainExtId: string,
    revision: string,
  ): Promise<'deleted' | 'changed'> {
    try {
      await $api.delete(`/api/domains/${domainExtId}/incoming-config`, {
        data: { revision } satisfies DeleteDomainIncomingConfigRequest,
        timeout: WRITE_TIMEOUT_MS,
      });
      return 'deleted';
    } catch (err) {
      if (isConflict(err)) return 'changed';
      throw err;
    }
  },
};
