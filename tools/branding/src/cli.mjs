// tools/branding/src/cli.mjs
//
// The command line of bin/branding, and the only place in this package that
// reads the command name. Each command runs one module in a child Node process
// with the remaining arguments passed through unchanged, so the module parses
// its own flags as it did when it was a standalone script under scripts/, and
// its output and exit status are the command's.
//
// favicons and globes import third-party modules, so node_modules is first
// brought in line with package-lock.json (deps.mjs). check and test import
// only Node built-ins and run with no install, which is how CI runs them.

import { spawnSync } from 'node:child_process';
import { readdirSync } from 'node:fs';
import { resolve } from 'node:path';

import { ensureLockedDependencies } from './deps.mjs';
import { PACKAGE_DIR } from './paths.mjs';

const USAGE = `Usage: bin/branding <command> [arguments]

Commands:
  favicons [--preset NAME]    Generate a favicon pack: the neutral default pack
                              with no preset, or presets/NAME.mjs. MARK_*
                              variables override any value.
  check                       Exit 1 when the committed neutral text assets
                              differ from what mark.mjs produces.
  globes [--check] [NAME...]  Render the regional globe icons and write
                              OtsSprites.vue. --check exits 1 when the
                              committed sprite is stale.
  test [OPTIONS]              Run the package's unit tests (node --test
                              OPTIONS).
  --help                      Show this help.

favicons and globes first install tools/branding/package-lock.json with
npm ci when node_modules does not match it. See tools/branding/README.md.
`;

// Module paths are relative to src/.
const COMMANDS = {
  favicons: { module: 'favicons/generate-favicons.mjs', dependencies: true },
  check: { module: 'favicons/check.mjs', dependencies: false },
  globes: { module: 'globes/build.mjs', dependencies: true },
};

function exec(nodeArgs) {
  const result = spawnSync(process.execPath, nodeArgs, { stdio: 'inherit' });
  if (result.error) throw result.error;
  if (result.signal) process.kill(process.pid, result.signal);
  process.exit(result.status ?? 1);
}

function testFiles() {
  const dir = resolve(PACKAGE_DIR, 'tests');
  return readdirSync(dir)
    .filter((name) => name.endsWith('.test.mjs'))
    .sort()
    .map((name) => resolve(dir, name));
}

const [command, ...args] = process.argv.slice(2);

if (command === undefined) {
  process.stderr.write(USAGE);
  process.exit(64);
}
// The generators ignore arguments they do not know, so `favicons --help`
// would otherwise rewrite the default pack instead of printing help.
if (['--help', '-h', 'help'].includes(command) || args.includes('--help') || args.includes('-h')) {
  process.stdout.write(USAGE);
  process.exit(0);
}
if (command === 'test') {
  exec(['--test', ...args, ...testFiles()]);
}
const entry = COMMANDS[command];
if (!entry) {
  process.stderr.write(`Unknown branding command: ${command}\n\n${USAGE}`);
  process.exit(64);
}
if (entry.dependencies) ensureLockedDependencies();
exec([resolve(PACKAGE_DIR, 'src', entry.module), ...args]);
