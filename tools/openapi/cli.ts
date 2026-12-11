// tools/openapi/cli.ts

/**
 * Command dispatch for bin/openapi (ADR-042). USAGE below lists the commands;
 * tools/openapi/README.md describes them.
 *
 * Each command runs its module in a child node process started with this
 * process's tsx loader (process.execArgv) and environment, which names the
 * tsconfig. The module therefore sees the argv it saw when package.json ran
 * `tsx --tsconfig ... <module>.ts`, and its own "run as a script" check works
 * unchanged. bin/openapi has already made the repository root the working
 * directory: the modules find apps/, lib/ and generated/ through it.
 */

import { spawnSync } from 'node:child_process';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = dirname(fileURLToPath(import.meta.url));

const USAGE = `Usage:
  bin/openapi generate [options]     write generated/openapi/openapi.*.json from routes.txt and the Zod schemas
  bin/openapi scan                   report which Ruby handlers and models declare a SCHEMA constant
  bin/openapi test [parser|scanner]  run the package's tests in tools/openapi/tests/ (both when none is named)

generate options: --target v2,v3  --sort path,method  --dry-run  --verbose  --no-tags
See tools/openapi/README.md.`;

const COMMANDS: Record<string, string> = {
  generate: 'generate-openapi.ts',
  scan: 'schema-scanner.ts',
};

const TESTS: Record<string, string> = {
  parser: 'tests/test-parser.ts',
  scanner: 'tests/test-scanner.ts',
};

function usageError(message?: string): never {
  if (message) console.error(`bin/openapi: ${message}`);
  console.error(USAGE);
  process.exit(64);
}

/** Run one module of this package as a script; return its exit status. */
function runModule(file: string, args: string[]): number {
  const child = spawnSync(process.execPath, [...process.execArgv, join(HERE, file), ...args], {
    stdio: 'inherit',
  });
  if (child.error) throw child.error;
  if (child.signal) process.kill(process.pid, child.signal);
  return child.status ?? 1;
}

function runTests(names: string[]): number {
  const selected = names.length > 0 ? names : Object.keys(TESTS);
  const unknown = selected.filter((name) => !Object.hasOwn(TESTS, name));
  if (unknown.length > 0) usageError(`unknown test: ${unknown.join(', ')}`);

  const failed: string[] = [];
  for (const name of selected) {
    if (runModule(TESTS[name], []) !== 0) failed.push(name);
  }
  if (failed.length > 0) {
    console.error(`bin/openapi test: failed: ${failed.join(', ')}`);
    return 1;
  }
  return 0;
}

const [command, ...rest] = process.argv.slice(2);

if (command === undefined || command === '') usageError();
if (command === '-h' || command === '--help' || command === 'help') {
  console.log(USAGE);
  process.exit(0);
}
if (command === 'test') process.exit(runTests(rest));
if (!Object.hasOwn(COMMANDS, command)) usageError(`unknown command: ${command}`);
process.exit(runModule(COMMANDS[command], rest));
