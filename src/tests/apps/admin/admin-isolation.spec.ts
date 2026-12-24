// src/tests/apps/admin/admin-isolation.spec.ts

import { existsSync, readdirSync, readFileSync, statSync } from 'node:fs';
import { join, resolve } from 'node:path';

import { describe, expect, it, vi } from 'vitest';

/**
 * Source-level bundle-isolation guard (CONTRACT 6).
 *
 * The admin console ships as its own Rolldown entry (`src/admin.ts`). Nothing
 * under `src/apps/admin/` may import the retiring `src/apps/colonel/*` tree, the
 * monolithic `colonelInfoStore`, or the customer router graph — any such edge
 * would drag legacy/customer code back into the isolated admin chunk. The built
 * manifest is the ultimate check; this catches a bad import the moment it lands,
 * with a precise file name.
 */
describe('admin app — import isolation (CONTRACT 6)', () => {
  const adminRoot = resolve(process.cwd(), 'src/apps/admin');

  function walk(dir: string): string[] {
    return readdirSync(dir).flatMap((name) => {
      const full = join(dir, name);
      if (statSync(full).isDirectory()) return walk(full);
      return /\.(ts|vue)$/.test(name) ? [full] : [];
    });
  }

  const files = walk(adminRoot);

  it('finds the admin source files', () => {
    expect(files.length).toBeGreaterThan(0);
  });

  it.each(files.map((f) => [f]))(
    '%s has ZERO import edge into the colonel tree / customer router',
    (file: string) => {
      const source = readFileSync(file, 'utf8');
      const importLines = source
        .split('\n')
        .filter((line) => /^\s*import[\s{]/.test(line) || /\bfrom\s+['"]/.test(line))
        .join('\n');

      expect(importLines).not.toMatch(/apps\/colonel/);
      expect(importLines).not.toMatch(/colonelInfoStore/);
      // The admin router must not pull the customer route graph.
      expect(importLines).not.toMatch(/@\/router\b/);
      expect(importLines).not.toMatch(/@\/App\.vue/);
    }
  );
});

// The TypeScript job runs without a production build. Exercise the shared
// store imports there too, before checking the shipped chunks below.
it('imports shared stores without loading the internal response registry', async () => {
  const loadRegistry = vi.fn(() => ({ responseSchemas: {}, internalResponseSchemas: {} }));
  vi.resetModules();
  vi.doMock('@/schemas/api/internal/responses/registry', loadRegistry);
  try {
    await import('@/shared/stores');
    expect(loadRegistry).not.toHaveBeenCalled();
  } finally {
    vi.doUnmock('@/schemas/api/internal/responses/registry');
    vi.resetModules();
  }
});

/**
 * Built-artifact bundle-isolation guard (CONTRACT 6, the AUTHORITATIVE check).
 *
 * The source guard above proves no import edge originates *inside*
 * `src/apps/admin/`, but the epic's hard invariant is about the shipped code:
 * nothing the admin entry loads may contain the retiring `colonelInfoStore`,
 * the `src/apps/colonel/*` tree, or the customer router graph — regardless of
 * how they might sneak in (e.g. a shared barrel re-export dragged in
 * transitively via `App.vue` -> axios interceptors). Only the built sourcemaps
 * can catch that transitive class, so we assert against them directly.
 *
 * The build is code-split (vite.config.ts): the admin entry chunk has only
 * the modules nothing else uses, what it shares with the customer entry sits
 * in shared chunks (`assets/<name>-<hash>.js`), and its lazy routes load their
 * own. The check therefore walks the entry's imports and dynamic imports
 * transitively from `.vite/manifest.json` (the graph the server shell preloads
 * from, see apps/web/core/views/helpers/vite_manifest.rb) and scans the
 * sourcemap of every reachable chunk. Rolldown emits no sourcemap for its
 * runtime and helper chunks, nor for a chunk that only re-exports; neither can
 * contain source of ours, so they are skipped. Any other chunk without a
 * sourcemap fails the check rather than shrinking it.
 *
 * When no build has been produced yet the check is skipped with a clear
 * pointer rather than silently passing. Run `pnpm build` first to enforce
 * CONTRACT 6 against the shipped chunks.
 */
describe('admin bundle — built-artifact isolation (CONTRACT 6)', () => {
  const dist = resolve(process.cwd(), 'public/web/dist');
  const ADMIN_ENTRY = 'admin.ts';

  interface ManifestChunk {
    file: string;
    imports?: string[];
    dynamicImports?: string[];
    isDynamicEntry?: boolean;
  }

  // Forbidden module families in the sourcemap `sources` of any chunk the
  // admin entry loads. These are deliberately narrow: `schemas/api/**/colonel.ts`
  // (the customer-detail schemas the admin console legitimately uses) must NOT
  // match, only the monolithic colonel store, the legacy colonel app tree, and
  // the customer route graph (`src/router/index.ts`; the admin router is
  // `apps/admin/router`).
  const FORBIDDEN: Array<[string, RegExp]> = [
    ['colonelInfoStore', /shared\/stores\/colonelInfoStore/],
    ['apps/colonel tree', /apps\/colonel\//],
    ['customer router graph', /src\/router\/index/],
  ];

  function readManifest(): Record<string, ManifestChunk> | null {
    const manifestPath = join(dist, '.vite/manifest.json');
    if (!existsSync(manifestPath)) return null; // dist not built yet
    return JSON.parse(readFileSync(manifestPath, 'utf8')) as Record<string, ManifestChunk>;
  }

  /** The server preloads static imports only. Full isolation checks also walk lazy routes. */
  function reachableChunks(
    manifest: Record<string, ManifestChunk>,
    entry: string,
    includeDynamic = true
  ): string[] {
    const seen = new Set<string>([entry]);
    const queue = [entry];
    const files: string[] = [];
    for (let key = queue.shift(); key !== undefined; key = queue.shift()) {
      const chunk = manifest[key];
      if (!chunk) continue;
      files.push(chunk.file);
      const dynamic = includeDynamic ? (chunk.dynamicImports ?? []) : [];
      for (const dep of [...(chunk.imports ?? []), ...dynamic]) {
        if (seen.has(dep)) continue;
        seen.add(dep);
        queue.push(dep);
      }
    }
    return files;
  }

  // Chunks Rolldown emits without a sourcemap and without source of ours. The
  // name is followed by `-<hash>` in the production build and by nothing (or a
  // numeric suffix) under vite.config.local.ts's hash-free chunkFileNames.
  const HELPER_CHUNK =
    /^assets\/(?:preload-helper|rolldown-runtime|_plugin-vue_export-helper)\d*(?:-[A-Za-z0-9_-]{8})?\.js$/;
  const REEXPORT_ONLY = /^(?:\s*(?:import|export)\b[^;]*;)*\s*$/;

  /** A chunk without a sourcemap that cannot contain source of ours. */
  function maplessIsHarmless(file: string): boolean {
    return HELPER_CHUNK.test(file) || REEXPORT_ONLY.test(readFileSync(join(dist, file), 'utf8'));
  }

  /**
   * Sourcemap `sources` of every chunk in `files` that has one. A chunk without
   * a sourcemap is a gap in the check unless it is harmless, and is reported in
   * `unverifiable`.
   */
  function sourcesOf(files: string[]): {
    inspected: Array<{ file: string; sources: string[] }>;
    unverifiable: string[];
  } {
    const inspected: Array<{ file: string; sources: string[] }> = [];
    const unverifiable: string[] = [];
    for (const file of files) {
      const mapPath = join(dist, `${file}.map`);
      if (!existsSync(mapPath)) {
        if (!maplessIsHarmless(file)) unverifiable.push(file);
        continue;
      }
      const map = JSON.parse(readFileSync(mapPath, 'utf8')) as { sources?: string[] };
      inspected.push({ file, sources: map.sources ?? [] });
    }
    return { inspected, unverifiable };
  }

  const manifest = readManifest();
  const adminEntry = manifest?.[ADMIN_ENTRY] ?? null;

  it('has a built manifest with the admin entry to inspect (run `pnpm build` first)', () => {
    if (adminEntry === null) {
      // Not a failure: the source-level guard above still protects the invariant
      // on unbuilt trees. Surface it so an all-green run without a build is not
      // mistaken for a verified bundle.
      console.warn(
        '[admin-isolation] No public/web/dist/.vite/manifest.json with an admin.ts entry — ' +
          'built-bundle isolation not verified. Run `pnpm build` to enforce CONTRACT 6.'
      );
    }
    expect(true).toBe(true);
  });

  it.runIf(adminEntry !== null)(
    'no chunk the admin entry loads contains colonelInfoStore / apps/colonel / customer-router source',
    () => {
      const files = reachableChunks(manifest as Record<string, ManifestChunk>, ADMIN_ENTRY);
      const { inspected, unverifiable } = sourcesOf(files);
      const offenders = inspected.flatMap(({ file, sources }) =>
        FORBIDDEN.flatMap(([label, re]) =>
          sources.filter((s) => re.test(s)).map((s) => `${file}: ${label}: ${s}`)
        )
      );

      // The entry's own chunk and the ones it shares with the customer entry:
      // a walk that reached only the entry would be the vacuous check again.
      expect(inspected.map((c) => c.file)).toContain((adminEntry as ManifestChunk).file);
      expect(inspected.length).toBeGreaterThan(1);
      // A chunk this check could not read is a gap, not a pass.
      expect(unverifiable).toEqual([]);
      expect(offenders).toEqual([]);
    }
  );

  it.runIf(manifest !== null)('secret links start without the internal response registry', () => {
    // Importing the whole registry via a shared store also preloads the admin
    // schemas for queues, billing, sessions and other unrelated screens.
    const files = reachableChunks(manifest!, 'main.ts', false);
    const { inspected, unverifiable } = sourcesOf(files);
    const offenders = inspected.flatMap(({ file, sources }) =>
      sources
        .filter((s) => /schemas\/api\/internal\/responses\/registry\.ts$/.test(s))
        .map((s) => `${file}: ${s}`)
    );
    expect(inspected.length).toBeGreaterThan(1);
    expect(unverifiable).toEqual([]);
    expect(offenders).toEqual([]);
  });

  it.runIf(manifest !== null)('secret links skip the sender views on startup', () => {
    // The shell preloads every static dependency of main.ts before a recipient
    // can reveal a secret. Check the built graph so a second import cannot
    // silently pull these views back into the initial download.
    const files = reachableChunks(manifest!, 'main.ts', false);
    const { inspected, unverifiable } = sourcesOf(files);
    const sources = inspected.flatMap((chunk) => chunk.sources);

    // The server uses these source keys to preload direct visits to each view.
    for (const view of [
      'apps/secret/conceal/Homepage.vue',
      'apps/workspace/dashboard/DashboardMain.vue',
      'apps/workspace/dashboard/DashboardRecent.vue',
    ]) {
      expect(manifest![view]?.isDynamicEntry, view).toBe(true);
    }

    expect(inspected.length).toBeGreaterThan(1);
    expect(unverifiable).toEqual([]);
    expect(
      sources.filter((source) =>
        /\/(Homepage|DashboardMain|DashboardRecent|SecretForm|WorkspaceSecretForm)\.vue$/.test(
          source
        )
      )
    ).toEqual([]);
  });

  // The other direction of the invariant (src/admin.ts: "the customer views
  // would leak back into this entry's chunks (and vice versa)"): the reason the
  // admin entry exists is that admin code stops shipping to customers.
  it.runIf(adminEntry !== null && manifest !== null && 'main.ts' in (manifest ?? {}))(
    'no chunk the customer entry loads contains admin app source',
    () => {
      const files = reachableChunks(manifest as Record<string, ManifestChunk>, 'main.ts');
      const { inspected, unverifiable } = sourcesOf(files);
      const offenders = inspected.flatMap(({ file, sources }) =>
        sources.filter((s) => /src\/apps\/admin\//.test(s)).map((s) => `${file}: ${s}`)
      );
      expect(inspected.length).toBeGreaterThan(1);
      expect(unverifiable).toEqual([]);
      expect(offenders).toEqual([]);
    }
  );
});
