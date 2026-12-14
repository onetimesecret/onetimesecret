// D022. Use exactly the synthetic JSON bodies sent by generation_lengths_spec.rb.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { generateSecretRequestSchema } from '../../../src/schemas/api/v3/requests/generate-secret';
import { generateDocument } from '../../../tools/openapi/generate-openapi';

const variant = process.argv[2];
assert(variant === 'baseline' || variant === 'D006', 'Specify baseline or D006');
const { default: Ajv } = createRequire(import.meta.resolve('@apidevtools/swagger-parser'))(
  'ajv/dist/2020.js'
);
const ajv = new Ajv({ strict: false, validateFormats: false });
type Operation = { requestBody: { content: { 'application/json': { schema: object } } } };
type Row = {
  id: string;
  body: { secret?: { length?: unknown }; length?: number };
  length: number | null;
  baseline: boolean;
  D006: boolean;
};
const rows: Row[] = JSON.parse(
  readFileSync(new URL('./generation-lengths.json', import.meta.url), 'utf8')
);
assert.equal(rows.length, 10);

for (const row of rows) {
  const parsed = generateSecretRequestSchema.safeParse(row.body);
  assert.equal(parsed.success, row[variant], 'Zod ' + row.id);
  if (parsed.success) {
    const expected = row.body.secret ? { secret: row.body.secret } : {};
    assert.deepEqual(parsed.data, expected, 'Zod output ' + row.id);
  }
}

let checked = 0;
let differences = 0;
for (const version of ['v2', 'v3'] as const) {
  const document = generateDocument(version);
  for (const suffix of ['', '/guest']) {
    const path = `/api/${version}${suffix}/secret/generate`;
    const post = document.paths[path]?.post as Operation;
    const validate = ajv.compile(post.requestBody.content['application/json'].schema);
    for (const row of rows) {
      const accepted = validate(row.body);
      assert.equal(accepted, row[variant], path + ' ' + row.id);
      if (accepted !== (row.length !== null)) differences++;
      checked++;
    }
  }
}
assert.equal(checked, 40);
console.log(variant, rows.length, 'Zod checks,', checked, 'OpenAPI checks,', differences, 'differences from expected HTTP acceptance');
