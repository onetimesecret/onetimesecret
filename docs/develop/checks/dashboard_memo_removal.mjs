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
      entry: resolve('tasks/develop/checks/dashboard_memo_removal_entry.ts'),
      formats: ['iife'], name: 'DashboardMemoRemoval',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://workspace.invalid';
const html = '<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>D086</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');

const fixtures = [
  { id: 'focused-row-removed', refresh: 'drop-one', records: ['second-fixture-receipt'] },
  { id: 'focused-list-emptied', refresh: 'drop-all', records: [] },
  { id: 'focused-row-retained', refresh: 'keep', retained: true },
  { id: 'explicit-outside-blur', outside: true },
  { id: 'explicit-escape', escape: true },
];
const initialMemo = 'Before memo';
const unsavedMemo = 'Unsaved fixture draft';
const primaryId = 'dashboard-fixture-receipt';
const secondId = 'second-fixture-receipt';
const bothIds = [primaryId, secondId];
async function state(page) {
  return page.evaluate(() => ({
    receipt: window.memoState(),
    reads: [...window.receiptReads],
    patches: [...window.patches],
    events: [...window.events],
    editorEvents: [...(window.editorEvents ?? [])],
    focused: window.fixtureEditor === document.activeElement,
    connected: window.fixtureEditor?.isConnected,
  }));
}
async function checkBrowser(engine) {
  const browser = await engine.launch();
  const page = await browser.newPage({
    serviceWorkers: 'block', colorScheme: 'light', viewport: { width: 600, height: 800 },
  });
  page.setDefaultTimeout(10000);
  const errors = [];
  page.on('pageerror', error => errors.push(error.message));
  try {
    await page.addInitScript(() => { localStorage.clear(); sessionStorage.clear(); });
    await page.route('**/*', async route => {
      const url = new URL(route.request().url());
      if (url.origin === origin) {
        if (url.pathname === '/dashboard') return route.fulfill({ contentType: 'text/html', body: html });
        if (url.pathname === '/probe.js') return route.fulfill({ contentType: 'text/javascript', body: entry.code });
        if (url.pathname === '/probe.css') return route.fulfill({ contentType: 'text/css', body: css });
        if (/^\/dist\/assets\/[\w.-]+\.woff2$/.test(url.pathname)) {
          return route.fulfill({ path: join(dist, url.pathname.slice(6)), contentType: 'font/woff2' });
        }
      }
      errors.push('Unexpected resource ' + url.pathname);
      return route.abort();
    });
    for (const test of fixtures) {
      const label = [variant, engine.name(), test.id].join(' ');
      await page.goto(origin + '/dashboard' + (test.refresh ? '?refresh=' + test.refresh : ''));
      await page.waitForFunction(() => window.dashboardMemoRemovalMounted && window.memoState().loaded);
      const entries = variant === 'combined' ? 1 : 2;
      const main = page.locator('main');
      const recent = main.locator('section[aria-labelledby="recent-secrets-heading"]');
      const before = recent.getByRole('button', { name: initialMemo, exact: true });
      const other = recent.getByRole('button', { name: 'Other memo', exact: true });
      const saved = recent.getByRole('button', { name: unsavedMemo, exact: true });
      const editor = recent.locator('li input[type="text"]');
      const primaryLink = recent.locator('a[href="/receipt/' + primaryId + '"]');
      const badge = page.locator('[data-viewport-bottom-bar] a[href="/recent"] span[aria-label]');
      const flushFrame = () => page.evaluate(() =>
        new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
      await expect(before).toBeVisible();
      await expect(other).toBeVisible();
      await expect(badge).toHaveText('2');
      const initial = await state(page);
      assert.equal(initial.reads.length, entries, label);
      assert.deepEqual(initial.receipt.records.map(record => record.id), bothIds, label);

      await before.click();
      await expect(editor).toBeFocused();
      await expect(editor).toHaveValue(initialMemo);
      await editor.evaluate(input => {
        window.fixtureEditor = input;
        window.editorEvents = [];
        input.addEventListener('blur', event => {
          window.editorEvents.push({
            type: event.type, trusted: event.isTrusted, connected: input.isConnected,
            relatedTarget: event.relatedTarget?.tagName ?? null,
          });
        }, { capture: true });
      });
      await editor.fill(unsavedMemo);
      await expect(editor).toBeFocused();
      await expect(editor).toHaveValue(unsavedMemo);
      const beforeAction = await state(page);
      assert.deepEqual(beforeAction.patches, [], label);
      assert.deepEqual(beforeAction.editorEvents, [], label);

      if (test.refresh) {
        await page.evaluate(() => window.setMemoVisibility('hidden'));
        assert.equal((await state(page)).reads.length, entries, label);
        await expect(editor).toBeFocused();
        await page.evaluate(() => window.setMemoVisibility('visible'));
        await page.waitForFunction(total => window.receiptReads.length >= total, entries + 1);
      } else if (test.outside) {
        await recent.getByRole('heading', { name: 'Receipts', exact: true }).click();
        await expect(saved).toBeVisible();
      } else if (test.escape) {
        await editor.press('Escape');
        await expect(before).toBeVisible();
      }
      await flushFrame();
      const final = await state(page);
      console.log(label, JSON.stringify({ beforeAction, final }));

      const expectedIds = test.records ?? bothIds;
      assert.deepEqual(final.receipt.records.map(record => record.id), expectedIds, label);
      assert.equal(final.receipt.count, expectedIds.length, label);
      assert.equal(final.reads.length, entries + (test.refresh ? 1 : 0), label);
      if (test.refresh) {
        assert.deepEqual(final.reads.at(-1), { id: entries + 1, path: '/api/v3/receipt/recent',
          passive: true, params: {}, receiptIds: expectedIds, ttl: 2400 }, label);
        assert.ok(final.receipt.records.every(record => record.ttl === 2400), label);
      }
      if (test.records) {
        await expect(primaryLink).toHaveCount(0);
        if (test.records.length === 0) {
          await expect(main.getByText('No recent secrets', { exact: true })).toBeVisible();
        } else {
          await expect(other).toBeVisible();
        }
      }
      if (test.retained) {
        await expect(editor).toBeFocused();
        await expect(editor).toHaveValue(unsavedMemo);
        assert.equal(final.connected, true, label);
        assert.deepEqual(final.editorEvents, [], label);
      } else {
        await expect(editor).toHaveCount(0);
        assert.equal(final.connected, false, label);
      }
      if (expectedIds.length === 0) await expect(badge).toHaveCount(0);
      else await expect(badge).toHaveText(String(expectedIds.length));
      const expectRemovalPatch = variant === 'baseline' && Boolean(test.records) && engine.name() === 'chromium';
      const expectedWrites = test.outside || expectRemovalPatch ? 1 : 0;
      assert.deepEqual(final.patches, expectedWrites ? [{
        id: 1, path: '/api/v3/receipt/' + primaryId, memo: unsavedMemo,
      }] : [], label);
      if (test.outside || expectRemovalPatch) {
        assert.equal(final.editorEvents.length, 1, label);
        assert.equal(final.editorEvents[0].trusted, true, label);
      }
      assert.equal(new URL(page.url()).pathname, '/dashboard', label);
      assert.deepEqual(await page.evaluate(() => window.dashboardMemoRemovalUnexpectedApi), [], label);
      assert.deepEqual(await page.evaluate(() => window.dashboardMemoRemovalVueErrors), [], label);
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
if (failures.length > 0) throw new AggregateError(failures, 'Dashboard memo removal fixture failed');
