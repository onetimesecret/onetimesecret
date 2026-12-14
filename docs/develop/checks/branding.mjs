// D013. Run after pnpm run locales:sync from a test checkout.
import { readdirSync, readFileSync } from 'node:fs';
import { resolve } from 'node:path';

const root = resolve('generated/locales');
const files = readdirSync(root).filter((name) => name.endsWith('.json')).sort();
const keys = [
  'click_to_upload_a_logo_with_recommendation',
  'logo_modal_hint',
  'favicon_field_hint',
  'favicon_modal_hint',
];
let total = 0;
const bundles = files.map((name) => {
  const document = JSON.parse(readFileSync(resolve(root, name), 'utf8'));
  const locale = name.slice(0, -5);
  const source = resolve('locales/content', locale, 'workspace-branding.json');
  return [locale, document.web?.branding, JSON.parse(readFileSync(source, 'utf8'))];
});
const english = bundles.find(([locale]) => locale === 'en')?.[2];
if (!english) throw Error('Compile the locale bundles first');
for (const key of keys) {
  const affected = [];
  const missing = [];
  const outdated = [];
  const fullKey = 'web.branding.' + key;
  const hash = english[fullKey]?.content_hash;
  if (!hash) throw Error('Missing English hash for ' + fullKey);
  for (const [locale, strings, source] of bundles) {
    if (locale !== 'en' && source[fullKey]?.source_hash !== hash) outdated.push(locale);
    if (typeof strings?.[key] !== 'string') missing.push(locale);
    else if (/svg/i.test(strings[key])) affected.push(locale);
  }
  console.log(key, affected.length, 'of', bundles.length, 'mention SVG,',
    outdated.length, 'translation hashes differ from', hash);
  if (affected.length) console.log(affected.join(' '));
  if (missing.length) console.log('Missing', missing.join(' '));
  total += affected.length;
  if (missing.length) process.exitCode = 1;
}
console.log(total, 'SVG mentions in', keys.length * files.length, 'compiled strings checked');
if (total) process.exitCode = 1;
