// Run from a test checkout with the repository's Playwright browsers installed.
import assert from 'node:assert/strict';
import { existsSync, readFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import vue from '@vitejs/plugin-vue';
import { build } from 'vite';
import { chromium, webkit } from 'playwright';
import { expect } from '@playwright/test';

assert.ok(existsSync('.test-mode'), 'Use a test checkout');
const variant = process.argv[2];
assert.ok(['baseline', 'candidate', 'combined'].includes(variant), 'Specify baseline, candidate or combined');
const root = process.cwd();
const result = await build({
  configFile: false,
  envFile: false,
  publicDir: false,
  logLevel: 'error',
  plugins: [vue()],
  resolve: { alias: {
    '@': join(root, 'src'), '@generated': join(root, 'generated'), '@locales': join(root, 'locales'),
  } },
  define: { 'process.env.NODE_ENV': JSON.stringify('production'), __INTLIFY_PROD_DEVTOOLS__: false, __SENTRY_RELEASE__: JSON.stringify('probe') },
  build: {
    write: false,
    minify: false,
    rollupOptions: { output: { intro: 'const process = { env: { NODE_ENV: "production" } };' } },
    lib: {
      entry: resolve('tasks/develop/checks/recents_labels_entry.ts'),
      formats: ['iife'], name: 'RecentsLabels',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://workspace.invalid';
const html = '<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>D076</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');

const fixtures = [
  { scenario: 'empty', states: ['pending', 'revealed', 'both', 'empty'] },
  { scenario: 'error' },
  { scenario: 'both', twins: true },
  { scenario: 'both', russian: true },
  { scenario: 'empty', direct: true },
];
const rootSection = frame => frame.locator('section').first();
const asset = '<svg xmlns="http://www.w3.org/2000/svg" width="180" height="80"><rect width="180" height="80" fill="#123456"/></svg>';

async function inspect(frame) {
  const data = await frame.evaluate(outer => {
    const section = outer.querySelector('section');
    return {
      nodePreserved: window.recentsInitialRoots?.includes(section) ?? false,
      regions: [...outer.querySelectorAll('section, [role="region"], [aria-live]')].map(node => ({
        tag: node.tagName.toLowerCase(),
        role: node.getAttribute('role'),
        labelledBy: node.getAttribute('aria-labelledby'),
        label: node.getAttribute('aria-label'),
        live: node.getAttribute('aria-live'),
        targets: (node.getAttribute('aria-labelledby')?.trim().split(/\s+/).filter(Boolean) ?? []).map(id => {
          const target = document.getElementById(id);
          return {
            id,
            text: target?.textContent.trim() ?? null,
            count: [...document.querySelectorAll('[id]')].filter(other => other.id === id).length,
            sameInstance: !!target && outer.contains(target),
          };
        }),
      })),
      headings: [...outer.querySelectorAll('h1,h2,h3,h4')].map(node => ({
        id: node.id || null, tag: node.tagName.toLowerCase(), text: node.textContent.trim(),
      })),
      requestCount: window.receiptReads.length,
      passiveCount: window.receiptReads.filter(read => read.passive).length,
    };
  });
  const lines = (await rootSection(frame).ariaSnapshot()).split('\n');
  return {
    ...data,
    ariaHead: lines.slice(0, 6),
    namedRegions: lines.filter(line => /^\s*- region "/.test(line)).map(line => line.trim()),
    unnamedRegions: lines.filter(line => /^\s*- region:?$/.test(line)).length,
    liveStatuses: lines.filter(line => /^\s*- status/.test(line)).map(line => line.trim()),
  };
}

async function checkState(frame, state, names, context, compare) {
  const section = rootSection(frame);
  const populated = ['pending', 'revealed', 'both'].includes(state);
  if (state === 'loading') {
    await expect(frame.locator('[role="status"][aria-busy="true"]')).toBeVisible();
  } else if (state === 'error') {
    await expect(frame.getByRole('heading', { name: names.empty })).toHaveCount(0);
    await expect(frame.getByText('Synthetic Recents load error', { exact: false })).toBeVisible();
  } else if (state === 'empty') {
    await expect(frame.getByRole('heading', { name: names.empty, exact: true })).toBeVisible();
    await expect(frame.getByRole('list')).toHaveCount(0);
  } else {
    await expect(frame.getByRole('heading', { name: names.title, exact: true })).toBeVisible();
    await expect(frame.getByRole('list', { name: names.pending, exact: true })).toHaveCount(['pending', 'both'].includes(state) ? 1 : 0);
    await expect(frame.getByRole('list', { name: names.revealed, exact: true })).toHaveCount(['revealed', 'both'].includes(state) ? 1 : 0);
  }
  const result = await inspect(frame);
  console.log(context, state, JSON.stringify(result));
  assert.ok(result.nodePreserved, [context, state].join(' '));
  if (compare === 'baseline') {
    await expect(section).toHaveAccessibleName(populated ? names.title : '');
    if (populated) {
      assert.ok(result.regions.some(value => value.targets.some(target =>
        target.id === 'pending-receipts-heading' && target.count === 0)));
    }
  } else {
    await expect(section).toHaveAccessibleName(names.title);
    assert.ok(result.namedRegions.includes('- region "' + names.title + '":'));
    const expectedRegionNames = populated ? [names.title, names.pending, names.revealed] : [names.title];
    assert.deepEqual(result.namedRegions, expectedRegionNames.map(name => '- region "' + name + '":'));
    assert.equal(result.unnamedRegions, 0);
    for (const region of result.regions) {
      for (const target of region.targets) {
        assert.ok(target.text && target.count === 1 && target.sameInstance, [context, state, target.id].join(' '));
      }
    }
    if (populated || state === 'empty') {
      const announced = result.regions.filter(value => value.live === 'polite');
      assert.equal(announced.length, 1);
      assert.equal(announced[0].role, null);
    }
  }
}

async function checkBrowser(engine) {
  const browser = await engine.launch();
  const page = await browser.newPage({
    serviceWorkers: 'block', colorScheme: 'light', viewport: { width: 375, height: 800 },
  });
  const errors = [];
  page.on('pageerror', error => errors.push(error.message));
  try {
    await page.addInitScript(() => { localStorage.clear(); sessionStorage.clear(); });
    await page.route('**/*', async route => {
      const url = new URL(route.request().url());
      if (url.origin === origin) {
        if (url.pathname === '/recent') return route.fulfill({ contentType: 'text/html', body: html });
        if (url.pathname === '/probe.js') return route.fulfill({ contentType: 'text/javascript', body: entry.code });
        if (url.pathname === '/probe.css') return route.fulfill({ contentType: 'text/css', body: css });
        if (/^\/dist\/assets\/[\w.-]+\.woff2$/.test(url.pathname)) {
          return route.fulfill({ path: join(dist, url.pathname.slice(6)), contentType: 'font/woff2' });
        }
        if (url.pathname === '/logo.svg') return route.fulfill({ contentType: 'image/svg+xml', body: asset });
      }
      errors.push('Unexpected resource ' + url.pathname);
      return route.abort();
    });

    for (const test of fixtures) {
      const query = new URLSearchParams({ records: test.scenario });
      for (const key of ['twins', 'russian', 'direct']) if (test[key]) query.set(key, '1');
      const label = [variant, engine.name(), test.twins ? 'twins' : test.russian ? 'russian'
        : test.direct ? 'direct' : 'workspace', test.scenario].join(' ');
      await page.goto(origin + '/recent?' + query);
      await page.waitForFunction(() => window.recentsLabelsMounted && window.receiptReads.length > 0);
      const frames = page.getByTestId('recents-fixture');
      await expect(frames).toHaveCount(test.twins ? 2 : 1);
      await frames.evaluateAll(nodes => {
        window.recentsInitialRoots = nodes.map(frame => frame.querySelector('section'));
      });
      const names = await page.evaluate(() => window.recentsNames);
      if (test.russian) assert.equal(names.title, 'Недавние секреты');
      for (const frame of await frames.all()) await checkState(frame, 'loading', names, label, variant);
      await page.evaluate(() => window.releaseRecents());
      for (const frame of await frames.all()) await checkState(frame, test.scenario, names, label, variant);
      for (const state of test.states ?? []) {
        await page.evaluate(value => window.refreshRecents(value), state);
        for (const frame of await frames.all()) await checkState(frame, state, names, label, variant);
      }
      assert.deepEqual(await page.evaluate(() => window.recentsLabelsUnexpectedApi), [], label);
      assert.deepEqual(errors, [], label);
    }
  } finally {
    await browser.close();
  }
}
const failures = [];
for (const engine of [chromium, webkit]) {
  try { await checkBrowser(engine); }
  catch (error) { failures.push(error); }
}
if (failures.length > 0) throw new AggregateError(failures, 'Recents browser checks failed');
