// D029. Compare compiled messages without falling back to another locale.
import assert from 'node:assert/strict';
import { readdirSync, readFileSync } from 'node:fs';

const dir = new URL('../../../generated/locales/', import.meta.url);
const locales = readdirSync(dir).filter(file => file.endsWith('.json')).sort();
assert(locales.includes('en.json') && locales.length > 1);
for (const file of locales) {
  const { web } = JSON.parse(readFileSync(new URL(file, dir), 'utf8'));
  assert.equal(web.homepage.one_time_secret_literal, '{product_name}', file);
  assert(web.homepage.log_in_to_onetime_secret.includes('{product_name}'), file);
}
console.log(locales.length, 'compiled locales with both placeholders');
