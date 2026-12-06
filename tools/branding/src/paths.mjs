// tools/branding/src/paths.mjs
//
// Where this package and the repository are. Modules that read or write a
// repository file resolve it from REPO_ROOT rather than counting `..` from
// their own location, so a module can move inside the package without
// changing where it writes.

import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

export const PACKAGE_DIR = resolve(dirname(fileURLToPath(import.meta.url)), '..');
export const REPO_ROOT = resolve(PACKAGE_DIR, '..', '..');
