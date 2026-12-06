// tools/branding/src/deps.mjs
//
// The generators' third-party modules (sharp, png-to-ico, d3-geo, ...) come
// from package-lock.json through `npm ci`. npm ci installs exactly the locked
// versions and fails, rather than re-resolving, when package.json and the
// lockfile disagree, so every machine renders with the same sharp, libvips and
// world-atlas. After a successful install a stamp in node_modules records the
// hash of package.json and the lockfile together; later runs skip npm while
// both are unchanged, so a package.json edit without a re-lock still reaches
// npm ci and fails there.
//
// This package keeps its own lockfile, apart from the root pnpm workspace, so
// the native sharp build never enters the application bundle or
// pnpm-lock.yaml.

import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { resolve } from 'node:path';

import { PACKAGE_DIR } from './paths.mjs';

const MANIFEST = resolve(PACKAGE_DIR, 'package.json');
const LOCKFILE = resolve(PACKAGE_DIR, 'package-lock.json');
const STAMP = resolve(PACKAGE_DIR, 'node_modules', '.branding-lock-sha256');

export function ensureLockedDependencies() {
  const want = createHash('sha256')
    .update(readFileSync(MANIFEST))
    .update('\0')
    .update(readFileSync(LOCKFILE))
    .digest('hex');
  if (existsSync(STAMP) && readFileSync(STAMP, 'utf8').trim() === want) return;

  const result = spawnSync('npm', ['ci', '--no-audit', '--no-fund'], {
    cwd: PACKAGE_DIR,
    stdio: 'inherit',
  });
  if (result.error && result.error.code === 'ENOENT') {
    console.error(
      'FAIL: bin/branding installs tools/branding/package-lock.json with npm, which is not on PATH.\n' +
        '      npm ships with Node.js: https://nodejs.org/en/download'
    );
    process.exit(69);
  }
  if (result.error) throw result.error;
  if (result.status !== 0) {
    console.error(
      'FAIL: npm ci could not install tools/branding/package-lock.json.\n' +
        '      If package.json changed, update the lockfile with\n' +
        '        npm install --prefix tools/branding --package-lock-only\n' +
        '      and commit both files.'
    );
    process.exit(result.status ?? 1);
  }
  writeFileSync(STAMP, `${want}\n`);
}
