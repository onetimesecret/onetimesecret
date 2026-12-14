// D050. Compare eight generated request bodies. Hash only the test schema, not request data.
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { generateDocument } from '../../../tools/openapi/generate-openapi';

type Branch = { properties: { secret: { properties: { ttl: { description?: string } } } } };
type Operation = {
  requestBody: {
    content: { 'application/json': { schema: Branch | { anyOf: Branch[] } } };
  };
};

const variant = process.argv[2];
assert(variant === 'baseline' || variant === 'D050');
const fingerprint = createHash('sha256');
let checked = 0;
for (const version of ['v2', 'v3'] as const) {
  const document = generateDocument(version);
  for (const prefix of ['', '/guest']) {
    for (const action of ['conceal', 'generate']) {
      const path = '/api/' + version + prefix + '/secret/' + action;
      const operation = document.paths[path].post as Operation;
      const body = structuredClone(operation.requestBody);
      const schema = body.content['application/json'].schema;
      for (const branch of 'anyOf' in schema ? schema.anyOf : [schema]) {
        const ttl = branch.properties.secret.properties.ttl;
        if (variant === 'baseline') assert(!('description' in ttl));
        else assert.match(ttl.description ?? '', /whole seconds/i);
        delete ttl.description;
      }
      fingerprint.update(JSON.stringify([path, body]));
      checked++;
    }
  }
}
assert.equal(checked, 8);
const digest = fingerprint.digest('hex');
if (process.argv[3]) assert.equal(digest, process.argv[3]);
console.log(checked, 'request bodies without the TTL description:', digest);
