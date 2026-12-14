// D006 and D010. Read the local declarations produced by client.ts.
import { writeFileSync } from 'node:fs';
import { resolve } from 'node:path';
import ts from 'typescript';

const labels = process.argv.slice(2);
const directRead = new Map([
  ['baseline', 'OK'], ['D002', 'OK'], ['D005', 'TS18047'], ['D006', 'TS18048'],
]);
if (!labels.length) throw Error('Specify one or more generated variants: baseline, D002, D005, D006');
for (const label of labels) {
  const direct = directRead.get(label);
  if (!direct) throw Error('Invalid label');
  // With D002 the direct read unexpectedly type-checks. Preserve that result
  // for comparison with D006. Array assignability is a separate D010 probe.
  const expected = new Map([
    ['direct', direct], ['guarded', 'OK'], ['type guard', 'TS2322'],
  ]);
  const file = resolve('tmp/client-check', label, 'readers.ts');
  const lines: string[] = [];
  const checks = new Map<number, string>();
  const probe = (tag: string, line: string) => {
    lines.push(line);
    checks.set(lines.length, tag);
  };
  for (const version of ['v2', 'v3']) {
    lines.push(`import type { paths as ${version} } from './${version}';`);
    for (const prefix of ['', '/guest']) {
      const path = `/api/${version}${prefix}/secret/generate`;
      const id = version + (prefix ? 'guest' : '');
      lines.push(`type Body${id} = ${version}['${path}']['post']['requestBody']['content']['application/json'];`);
      lines.push(`declare const req${id}: Body${id};`);
      probe('direct', `const direct${id} = req${id}.secret.length;`);
      probe('guarded', `const guarded${id} = req${id}.secret?.length;`);
      probe('mixed input', `const mixed${id}: Body${id} = {secret: {}, length: 24};`);
      probe('nonempty array', `const arr${id}: Body${id} = {secret: [1,2,3]};`);
      lines.push(`type Payload${id} = NonNullable<Body${id}['secret']>;`);
      probe('array minus length', `const omit${id}: Omit<Payload${id}, 'length'> = [1,2,3];`);
      probe('array length only', `const keep${id}: Pick<Payload${id}, 'length'> = [1,2,3];`);
      probe('type guard', `const guard${id}: Body${id} = {secret: {length: true}};`);
    }
  }
  writeFileSync(file, lines.join('\n') + '\n');
  for (const noUncheckedIndexedAccess of [false, true]) {
    const program = ts.createProgram([file], {
      noEmit: true, strict: true, noUncheckedIndexedAccess,
      target: ts.ScriptTarget.ES2022, module: ts.ModuleKind.ESNext,
      moduleResolution: ts.ModuleResolutionKind.Bundler, types: [],
    });
    const rejected = new Map<number, number>();
    for (const diag of ts.getPreEmitDiagnostics(program)) {
      const line = diag.file && diag.start !== undefined
        ? diag.file.getLineAndCharacterOfPosition(diag.start).line + 1
        : undefined;
      if (diag.file?.fileName !== file || !line || !checks.has(line)) {
        throw Error(ts.flattenDiagnosticMessageText(diag.messageText, '\n'));
      }
      rejected.set(line, diag.code);
    }
    console.log(label, { noUncheckedIndexedAccess });
    for (const tag of new Set(checks.values())) {
      const outcomes = [...checks].filter(([, t]) => t === tag)
        .map(([n]) => rejected.has(n) ? 'TS' + rejected.get(n) : 'OK');
      console.log(tag, outcomes.join(' '));
      const want = expected.get(tag);
      if (want && (outcomes.length !== 4 || outcomes.some((outcome) => outcome !== want))) {
        console.error(label, tag, 'expected', want, 'for all four routes');
        process.exitCode = 1;
      }
    }
  }
}
