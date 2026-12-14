// D050. Inspect the source parser and the actual generated request bodies.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { concealSecretRequestSchema } from '../../../src/schemas/api/v3/requests/conceal-secret';
import { generateSecretRequestSchema } from '../../../src/schemas/api/v3/requests/generate-secret';
import { generateDocument } from '../../../tools/openapi/generate-openapi';

const { default: Ajv } = createRequire(import.meta.resolve('@apidevtools/swagger-parser'))(
  'ajv/dist/2020.js'
);
const ajv = new Ajv({ strict: false, validateFormats: false });
type Operation = { requestBody: { content: { 'application/json': { schema: object } } } };
type Row = [label: string, input: number | string, seconds: number, accepted: boolean];
const rows: Row[] = JSON.parse(
  readFileSync(new URL('./request_lifetimes.json', import.meta.url), 'utf8')
);
assert.equal(rows.length, 8);
const document = generateDocument('v3');
let checks = 0;
let extra = 0;
for (const action of ['conceal', 'generate']) {
  const path = '/api/v3/guest/secret/' + action;
  const parser = action === 'conceal' ? concealSecretRequestSchema : generateSecretRequestSchema;
  const post = document.paths[path]?.post as Operation;
  const schema = post.requestBody.content['application/json'].schema;
  const validate = ajv.compile(schema);
  for (const [label, ttl, seconds, accepted] of rows) {
    const sample = {
      secret: action === 'conceal' ? { ttl, secret: 'synthetic duration fixture' } : { ttl },
    };
    const parsed = parser.safeParse(sample);
    assert.equal(parsed.success, accepted, 'Zod ' + action + ' ' + label);
    if (parsed.success) assert.equal(parsed.data.secret?.ttl, seconds);
    assert.equal(validate(sample), accepted, 'OpenAPI ' + action + ' ' + label);
    if (!accepted) extra++;
    checks++;
  }
}
console.log(checks, 'parser and document pairs,', extra, 'outside the documented input shapes');
