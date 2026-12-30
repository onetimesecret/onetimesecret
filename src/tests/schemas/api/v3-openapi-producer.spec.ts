import { responseSchemas as v2 } from '@/schemas/api/v2/responses/registry';
import SwaggerParser from '@apidevtools/swagger-parser';
import { createRequire } from 'node:module';
import { describe, expect, it } from 'vitest';
import { z } from 'zod';
import { generateDocument } from '../../../../tools/openapi/generate-openapi';
import { standardErrorResponses } from '../../../../tools/openapi/route-config';
import v2Burn from '../../contracts/fixtures/api-v2-guest-burn.json';
import { captures } from '../../contracts/fixtures/v3-http-captures';
import {
  createBurnedReceipt,
  createV2WireReceipt,
  createV2WireReceiptDetails,
} from '../shapes/fixtures/receipt.fixtures';

const documents = { v2: generateDocument('v2'), v3: generateDocument('v3') };

function operation(version: 'v2' | 'v3', path: string, method: string): any {
  return documents[version].paths[path]?.[method];
}

function response(version: 'v2' | 'v3', path: string, method: string): any {
  return operation(version, path, method).responses['200'].content['application/json'].schema;
}

function request(version: 'v2' | 'v3', path: string): any {
  return operation(version, path, 'post').requestBody.content['application/json'].schema;
}

// Validate generated JSON Schema with the validator already used for OpenAPI
// validation in this repository. This exercises the emitted contract, not just
// registry names or a hand-maintained list of backend fields.
// Resolve SwaggerParser's existing Ajv 8 dependency through its package, not a
// pnpm store path or a new direct dependency. Format checks are out of scope.
const { default: Ajv } = createRequire(import.meta.resolve('@apidevtools/swagger-parser'))(
  'ajv/dist/2020.js'
);
const ajv = new Ajv({ strict: false, validateFormats: false });

function validatePayload(schema: object, value: unknown): boolean {
  return ajv.compile(schema)(value) as boolean;
}

/**
 * The JSON types a schema admits, read from `type` (string or array) or
 * from the `type` of each `anyOf` branch. Zod 4.5 and later write a union
 * of bare primitives such as boolean | string as `type: ["boolean",
 * "string"]`; earlier versions wrote `anyOf`. Both are valid OpenAPI 3.1
 * and mean the same thing, so the contract is the set of wire types, not
 * the encoding (same helper as src/tests/schemas/generation).
 */
function admittedTypes(js: Record<string, unknown>): string[] {
  const own = js.type === undefined ? [] : ([] as unknown[]).concat(js.type);
  const branches = Array.isArray(js.anyOf)
    ? js.anyOf.flatMap((b) => admittedTypes(b as Record<string, unknown>))
    : [];
  return [...own, ...branches].map(String).sort();
}

describe('actual OpenAPI generator, without generated output writes', () => {
  for (const version of ['v2', 'v3'] as const) {
    it(`${version}: generated document is structurally valid`, async () => {
      await expect(
        SwaggerParser.validate(structuredClone(documents[version]) as any)
      ).resolves.toBeDefined();
    });

    for (const prefix of ['', '/guest']) {
      const base = `/api/${version}${prefix}/secret`;
      it(`${base} accepts defaults and keeps generation options nested`, () => {
        const generate = request(version, `${base}/generate`);
        const conceal = request(version, `${base}/conceal`);
        expect(validatePayload(generate, {})).toBe(true);
        expect(validatePayload(generate, { secret: { ttl: 3600 } })).toBe(true);
        expect(validatePayload(generate, { secret: { length: 24 } })).toBe(true);
        expect(validatePayload(generate, { secret: {}, extra: true })).toBe(true);
        expect(validatePayload(generate, { length: 24 })).toBe(false);
        // null asks for the defaults, like an absent "secret".
        expect(validatePayload(generate, { secret: null })).toBe(true);
        expect(validatePayload(generate, { secret: null, length: 24 })).toBe(false);
        expect(validatePayload(generate, { secret: [] })).toBe(false);
        expect(validatePayload(generate, { secret: false })).toBe(false);
        expect(validatePayload(conceal, { secret: { secret: 'example' } })).toBe(true);
        expect(validatePayload(conceal, {})).toBe(false);
      });
    }

    it(`${version}: shared request corrections and query filters are documented`, () => {
      const reveal = request(version, `/api/${version}/secret/{identifier}/reveal`);
      const burn = request(version, `/api/${version}/receipt/{identifier}/burn`);
      for (const schema of [reveal, burn]) {
        expect(admittedTypes(schema.properties.continue)).toEqual(['boolean', 'string']);
        expect(schema.properties.passphrase.type).toBe('string');
      }
      // A burn needs continue true / "true" (#4878); a reveal commits on the
      // same values but may leave the field out.
      expect(burn.required).toContain('continue');
      expect(reveal.required ?? []).not.toContain('continue');
      expect(
        operation(version, `/api/${version}/receipt/{identifier}`, 'patch').requestBody.content[
          'application/json'
        ].schema.properties.memo.type
      ).toBe('string');
      const list = operation(version, `/api/${version}/receipt/recent`, 'get');
      expect(list.requestBody).toBeUndefined();
      expect(
        list.parameters.map((parameter: any) => [parameter.name, parameter.in, parameter.required])
      ).toEqual([
        ['scope', 'query', false],
        ['domain_extid', 'query', false],
      ]);
      expect(list.responses['422']).toEqual(standardErrorResponses[422]);
    });

    for (const prefix of ['', '/guest']) {
      it.each(['conceal', 'generate'])(`${version}${prefix}: %s documents whole-second TTLs`, (name) => {
        const schema = request(version, `/api/${version}${prefix}/secret/${name}`);
        const fields = name === 'conceal' ? { secret: 'example' } : {};
        expect(validatePayload(schema, { secret: fields })).toBe(true);
        for (const ttl of [3600, '3600', '03600']) {
          expect(validatePayload(schema, { secret: { ...fields, ttl } })).toBe(true);
        }
        for (const ttl of ['3600.0', 1800.5, '1800.5']) {
          expect(validatePayload(schema, { secret: { ...fields, ttl } })).toBe(false);
        }
        for (const branch of schema.anyOf ?? [schema]) {
          // A nullable "secret" is a union of the payload object and null.
          const { secret } = branch.properties;
          const payload = secret.anyOf?.find(({ type }: any) => type === 'object') ?? secret;
          expect(payload.properties.ttl.description).toMatch(/whole seconds/i);
        }
      });
    }

    // A burn counts passphrase attempts as a reveal does, and answers 429
    // when the attempts are spent.
    it(`${version}: every burn route documents the passphrase attempt limit`, () => {
      const burns = Object.keys(documents[version].paths).filter((path) => path.endsWith('/burn'));
      expect(burns).toContain(`/api/${version}/receipt/{identifier}/burn`);
      expect(burns).toContain(`/api/${version}/guest/receipt/{identifier}/burn`);
      for (const path of burns) {
        expect(operation(version, path, 'post').responses['429'], path).toEqual(
          standardErrorResponses[429]
        );
      }
      const reveal = operation(version, `/api/${version}/secret/{identifier}/reveal`, 'post');
      expect(reveal.responses['429']).toEqual(standardErrorResponses[429]);
    });
  }

  it('V2 response mappings, deprecated aliases, and access metadata are unchanged', () => {
    const json = (schema: z.ZodType) => {
      const result = z.toJSONSchema(schema, { io: 'input', unrepresentable: 'any' });
      delete result.$schema;
      return result;
    };
    for (const [path, method, schema] of [
      ['/api/v2/secret/{identifier}/status', 'get', v2.secretStatus],
      ['/api/v2/receipt/{identifier}', 'patch', v2.receipt],
      ['/api/v2/receipt/{identifier}', 'get', v2.receipt],
      ['/api/v2/receipt/{identifier}/burn', 'post', v2.burnSecret],
    ] as const) {
      expect(response('v2', path, method)).toEqual(json(schema));
    }
    expect(operation('v2', '/api/v2/private/{identifier}', 'get')?.deprecated).toBe(true);
    expect(operation('v3', '/api/v3/secret/{identifier}/status', 'get').security).toEqual([]);
    // A bearer token is a third credential on the authenticated v3 secret
    // routes (#2427); the exchange itself takes a session or an API key and
    // never a token.
    expect(operation('v3', '/api/v3/receipt/{identifier}', 'patch').security).toEqual([
      { sessionAuth: [] },
      { bearerAuth: [] },
    ]);
    expect(operation('v3', '/api/v3/token', 'post').security).toEqual([
      { sessionAuth: [] },
      { basicAuth: [] },
    ]);
    expect(operation('v3', '/api/v3/version', 'get').security).toEqual([
      { sessionAuth: [] },
      { bearerAuth: [] },
      { basicAuth: [] },
    ]);
    expect(documents.v3.components.securitySchemes.bearerAuth).toMatchObject({
      type: 'http',
      scheme: 'bearer',
    });
    expect(operation('v3', '/api/v3/token', 'post').requestBody).toBeUndefined();
    expect(operation('v2', '/api/v2/secret/{identifier}/status', 'get').security).toEqual([
      { basicAuth: [] },
      {},
    ]);
    expect(documents.v3.info.description).toContain('Subject to change without deprecation.');
    expect(
      Object.keys(documents.v3.paths).every(
        (path) => path.startsWith('/api/v3/') || path.startsWith('/api/incoming/')
      )
    ).toBe(true);
  });

  it('REV-SCHEMA-001: publishes 24 V3 operations without inventing HEAD successes', () => {
    expect(
      Object.values(documents.v3.paths).flatMap((methods) => Object.keys(methods))
    ).toHaveLength(24);
    for (const document of Object.values(documents)) {
      for (const methods of Object.values(document.paths)) {
        expect(methods).not.toHaveProperty('head');
      }
    }
  });

  it('all documented operations have a captured successful producer response', () => {
    const successful = captures.filter((capture) => capture.status === 200);
    for (const [path, methods] of Object.entries(documents.v3.paths)) {
      for (const method of Object.keys(methods)) {
        expect(
          successful.some(
            (capture) =>
              capture.method.toLowerCase() === method &&
              new RegExp(`^${path.replace(/\{[^}]+\}/g, '[^/]+')}$`).test(
                capture.path.split('?')[0]
              )
          ),
          `${method.toUpperCase()} ${path}`
        ).toBe(true);
      }
    }
  });

  it('generated contracts still reject malformed status and memo payloads', () => {
    expect(
      validatePayload(response('v3', '/api/v3/secret/{identifier}/status', 'get'), {
        record: { state: 'new' },
      })
    ).toBe(false);
    expect(
      validatePayload(response('v3', '/api/v3/receipt/{identifier}', 'patch'), {
        record: { memo: 'partial' },
      })
    ).toBe(false);
  });

  // Captured from POST /api/v2/guest/receipt/:identifier/burn in
  // spec/integration/simple/receipt_burn_response_spec.rb.
  it.each([true, false])('parses the complete V2 burn receipt with success=%s', (success) => {
    expect(v2.burnSecret.parse({ ...v2Burn, success })).toMatchObject({
      success,
      record: {
        identifier: v2Burn.record.identifier,
        is_burned: true,
        burned: new Date(v2Burn.record.burned * 1000),
      },
      details: { show_receipt: true },
    });
  });

  it('rejects a V2 burn receipt without a result', () => {
    const { success: _success, ...missingResult } = v2Burn;
    expect(v2.burnSecret.safeParse(missingResult).success).toBe(false);
  });

  it('still parses string-encoded V2 burn receipts', () => {
    const answer = {
      success: true,
      record: createV2WireReceipt(createBurnedReceipt()),
      details: createV2WireReceiptDetails(),
    };
    expect(v2.burnSecret.parse(answer)).toMatchObject({
      success: true,
      record: { is_burned: true, burned: expect.any(Date) },
    });
  });

  const outcome = captures.find((capture) => capture.name === 'guest-burn-receipt-route-off')!.body;
  it('parses the shared burn outcome without a receipt in V2', () => {
    expect(v2.burnSecret.parse(outcome)).toEqual(outcome);
  });

  const burnOperations = [
    ['v2', '/api/v2/receipt/{identifier}/burn', v2Burn],
    ['v2', '/api/v2/private/{identifier}/burn', v2Burn],
    ['v2', '/api/v2/guest/receipt/{identifier}/burn', v2Burn],
    ['v3', '/api/v3/receipt/{identifier}/burn', captures.find((c) => c.name === 'auth-burn-true')!.body],
    ['v3', '/api/v3/guest/receipt/{identifier}/burn', captures.find((c) => c.name === 'guest-burn')!.body],
  ] as const;
  it.each(burnOperations)(
    '%s %s documents both the full burn receipt and the outcome without a receipt',
    (version, path, withReceipt) => {
      const schema = response(version, path, 'post');
      expect(schema.anyOf).toHaveLength(2);
      // The receipt answer and the outcome each state `success`.
      for (const branch of schema.anyOf) {
        expect(branch.required).toContain('success');
        expect(branch.properties.success).toEqual({ type: 'boolean' });
      }
      expect(validatePayload(schema, withReceipt)).toBe(true);
      expect(validatePayload(schema, { ...withReceipt, success: false })).toBe(true);
      const { success: _success, ...missingResult } = withReceipt;
      expect(validatePayload(schema, missingResult)).toBe(false);
      expect(validatePayload(schema, outcome)).toBe(true);
      expect(validatePayload(schema, { ...outcome, memo: 'a memo' })).toBe(false);
      expect(validatePayload(schema, { success: true })).toBe(false);
      expect(validatePayload(schema, { details: outcome.details })).toBe(false);
    }
  );

  for (const capture of captures.filter((capture) => capture.status === 200)) {
    it(`${capture.name}: captured HTTP response validates against its generated operation`, async () => {
      const path = capture.path.split('?')[0];
      const template = Object.keys(documents.v3.paths)
        .filter(
          (candidate) =>
            documents.v3.paths[candidate][capture.method.toLowerCase()] &&
            new RegExp(`^${candidate.replace(/\{[^}]+\}/g, '[^/]+')}$`).test(path)
        )
        .sort((a, b) => (a.match(/\{/g)?.length ?? 0) - (b.match(/\{/g)?.length ?? 0))[0];
      expect(template, `missing operation: ${capture.method} ${path}`).toBeDefined();
      const op = operation('v3', template!, capture.method.toLowerCase());
      expect(
        await validatePayload(op.responses['200'].content['application/json'].schema, capture.body)
      ).toBe(true);
      if (capture.request_schema) {
        expect(
          validatePayload(op.requestBody.content['application/json'].schema, capture.request)
        ).toBe(true);
        // Same V2 parser, but version-specific response mappings remain intact.
        const v2Op = operation(
          'v2',
          template!.replace('/api/v3/', '/api/v2/'),
          capture.method.toLowerCase()
        );
        if (v2Op?.requestBody) {
          expect(
            validatePayload(v2Op.requestBody.content['application/json'].schema, capture.request)
          ).toBe(true);
        }
      }
    });
  }

  it('Incoming uses the nested transport schema, without publishing content as the body', async () => {
    const schema = request('v3', '/api/incoming/secret');
    expect(
      await validatePayload(schema, { secret: { secret: 'synthetic', recipient: 'digest' } })
    ).toBe(true);
    expect(await validatePayload(schema, { secret: 'synthetic', recipient: 'digest' })).toBe(false);
  });
});
