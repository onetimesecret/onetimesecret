// Compare the same synthetic inputs with the actual generated documents.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { generateSecretRequestSchema } from '../../../src/schemas/api/v3/requests/generate-secret';
import { generateDocument } from '../../../tools/openapi/generate-openapi';

const { default: Ajv } = createRequire(import.meta.resolve('@apidevtools/swagger-parser'))(
  'ajv/dist/2020.js'
);
const ajv = new Ajv({ strict: false, validateFormats: false });
type Operation = { requestBody: { content: { 'application/json': { schema: object } } } };
const fixtures: Record<string, string> = {
  D005: './creation-variants.json',
  D019: './creation-options.json',
};
const fixture = fixtures[process.argv[2]] ?? './creation.json';
const rows: [string, string, object, number][] = JSON.parse(
  readFileSync(new URL(fixture, import.meta.url), 'utf8')
);
if (process.argv[2] === 'D019') {
  assert.deepEqual(generateSecretRequestSchema.parse({ secret: {}, length: 24 }), { secret: {} });
  assert.equal(generateSecretRequestSchema.safeParse({ length: 24 }).success, false);
  console.log('D019 Zod stripped the mixed option and rejected the unwrapped option');
}
let total = 0;
let different = 0;
for (const version of ['v2', 'v3'] as const) {
  const document = generateDocument(version);
  for (const prefix of ['', '/guest']) {
    for (const [id, operation, body, status] of rows) {
      if (process.argv[2] && process.argv[2] !== id) continue;
      const path = `/api/${version}${prefix}/secret/${operation}`;
      const post = document.paths[path]?.post as Operation;
      const schema = post.requestBody.content['application/json'].schema;
      const validate = ajv.compile(schema);
      const valid = validate(body);
      const same = valid === (status === 200);
      total++;
      if (!same) different++;
      const result = valid ? 'unexpectedly accepted' : ajv.errorsText(validate.errors);
      console.log(id, path, JSON.stringify(body), same ? 'match' : result);
    }
  }
}
console.log(`${different} discrepancies in ${total} cases`);
if (!total || different) process.exitCode = 1;
