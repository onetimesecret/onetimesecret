// D006. Generate local declarations, then compile representative request bodies.
// Install the generator only in tmp/client-check as described in D006.md.
import { execFileSync } from 'node:child_process';
import { mkdirSync, writeFileSync } from 'node:fs';
import { resolve } from 'node:path';
import ts from 'typescript';
import { generateDocument } from '../../../tools/openapi/generate-openapi';

const label = process.argv[2];
if (!['baseline', 'D002', 'D005', 'D006'].includes(label)) throw Error('Use baseline, D002, D005 or D006');
const root = resolve('tmp/client-check');
const dir = resolve(root, label);
mkdirSync(dir, { recursive: true });

const lines: string[] = [];
const examples: { line: number; path: string; tag: string; expected: boolean }[] = [];
const cases = [
  ['wrapped', { secret: { length: 24 } }, true],
  ['nested defaults', { secret: {} }, true],
  ['empty', {}, label !== 'baseline'],
  ['null', { secret: null }, label === 'D005'],
  ['false', { secret: false }, false],
  ['misplaced', { length: 24 }, false],
  ['array', { secret: [] }, false],
  ['unknown', { future_option: 1 }, false],
  ['nested string length', { secret: { length: '24' } }, false],
] as const;

for (const version of ['v2', 'v3'] as const) {
  const json = resolve(dir, version + '.json');
  writeFileSync(json, JSON.stringify(generateDocument(version)));
  execFileSync(resolve(root, 'node_modules/.bin/openapi-typescript'), [
    json, '-o', resolve(dir, version + '.d.ts'),
  ]);
  lines.push(`import type { paths as ${version} } from './${version}';`);
  for (const prefix of ['', '/guest']) {
    const path = `/api/${version}${prefix}/secret/generate`;
    const type = `${version}['${path}']['post']['requestBody']['content']['application/json']`;
    for (const [tag, body, expected] of cases) {
      lines.push(`const x${examples.length}: ${type} = ${JSON.stringify(body)};`);
      examples.push({ line: lines.length, path, tag, expected });
    }
  }
}

const file = resolve(dir, 'inputs.ts');
writeFileSync(file, lines.join('\n') + '\n');
const program = ts.createProgram([file], {
  noEmit: true,
  strict: true,
  skipLibCheck: false,
  target: ts.ScriptTarget.ES2022,
  module: ts.ModuleKind.ESNext,
  moduleResolution: ts.ModuleResolutionKind.Bundler,
  types: [],
});
const rejected = new Set<number>();
for (const diagnostic of ts.getPreEmitDiagnostics(program)) {
  const line = diagnostic.file && diagnostic.start !== undefined
    ? diagnostic.file.getLineAndCharacterOfPosition(diagnostic.start).line + 1
    : undefined;
  if (diagnostic.file?.fileName !== file || !line || !examples.some((e) => e.line === line)
      || ![2322, 2353, 2741, 2559].includes(diagnostic.code)) {
    throw Error(`Unexpected TS${diagnostic.code}: ${ts.flattenDiagnosticMessageText(diagnostic.messageText, '\n')}`);
  }
  rejected.add(line);
}

let differences = 0;
for (const item of examples) {
  const accepted = !rejected.has(item.line);
  if (accepted !== item.expected) {
    differences++;
    console.log(item.path, item.tag, accepted ? 'unexpectedly accepted' : 'unexpectedly rejected');
  }
}
for (const [tag] of cases) {
  const group = examples.filter((e) => e.tag === tag);
  console.log(tag, group.filter((e) => !rejected.has(e.line)).length, 'of', group.length, 'accepted');
}
console.log(label, differences, 'unexpected results in', examples.length, 'assignments');
if (differences) process.exitCode = 1;
