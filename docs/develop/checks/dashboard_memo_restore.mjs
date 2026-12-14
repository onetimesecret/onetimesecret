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
      entry: resolve('tasks/develop/checks/dashboard_memo_restore_entry.ts'),
      formats: ['iife'], name: 'DashboardMemoRestore',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://workspace.invalid';
const html = '<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>D084</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');

const fixtures = [
  { id: 'edited-restore-pending', edit: true },
  { id: 'untouched-reopen' },
  { id: 'edited-restore-settled', edit: true, settled: true },
  { id: 'escape-edited-pending', edit: true, cancel: true },
];
const endpoint = '/api/v3/receipt/dashboard-fixture-receipt';
const originalMemo = 'Before memo';
const firstMemo = 'First memo';
async function state(page) {
  return page.evaluate(() => ({
    receipt: window.memoState(),
    reads: [...window.receiptReads],
    acknowledgements: [...window.acknowledgements],
    patches: [...window.patches],
    events: [...window.events],
    draftEvents: [...(window.draftEvents ?? [])],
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
      await page.goto(origin + '/dashboard');
      await page.waitForFunction(() => window.dashboardMemoRestoreMounted && window.memoState().loaded);
      const entries = variant === 'combined' ? 1 : 2;
      const recent = page.locator('main section[aria-labelledby="recent-secrets-heading"]');
      const before = recent.getByRole('button', { name: originalMemo, exact: true });
      const first = recent.getByRole('button', { name: firstMemo, exact: true });
      const editor = recent.locator('li input[type="text"]');
      const heading = recent.getByRole('heading', { name: 'Receipts', exact: true });
      const badge = page.locator('[data-viewport-bottom-bar] a[href="/recent"] span[aria-label]');
      const flushFrame = () => page.evaluate(() =>
        new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
      const release = () => page.evaluate(() => window.releaseFirstAck());
      const open = async (trigger, value) => {
        await trigger.click();
        await expect(editor).toBeFocused();
        await expect(editor).toHaveValue(value);
        await editor.evaluate(input => {
          window.draftEvents = [];
          input.addEventListener('input', event => window.draftEvents.push(event.target.value));
        });
      };
      // Blur commits a single edit so this check is independent of the Enter handler.
      const blur = async () => {
        await heading.click();
        await expect(editor).toHaveCount(0);
        await flushFrame();
      };
      const firstPatch = { id: 1, path: endpoint, memo: firstMemo };
      const restorePatch = { id: 2, path: endpoint, memo: originalMemo };

      await expect(before).toBeVisible();
      await expect(badge).toHaveText('1');
      const initial = await state(page);
      assert.equal(initial.reads.length, entries, label);
      assert.equal(initial.receipt.memo, originalMemo, label);
      assert.ok(initial.reads.every(read => !read.passive && !Object.keys(read.params).length &&
        read.path === '/api/v3/receipt/recent' && read.memo === originalMemo), label);
      await open(before, originalMemo);
      await editor.fill(firstMemo);
      await blur();
      await expect(before).toBeVisible();
      const pending = await state(page);
      assert.deepEqual(pending.patches, [firstPatch], label);
      assert.deepEqual(pending.acknowledgements, [], label);
      assert.equal(pending.receipt.backendMemo, firstMemo, label);
      assert.equal(pending.receipt.memo, originalMemo, label);

      if (test.settled) {
        await release();
        await expect(first).toBeVisible();
        await open(first, firstMemo);
      } else {
        // The row keeps its acknowledged label while the candidate seeds the next editor from the queue.
        await open(before, variant === 'baseline' ? originalMemo : firstMemo);
      }
      const reopenedDraft = await editor.inputValue();
      if (test.edit) {
        await editor.fill('Intermediate draft');
        await editor.fill(originalMemo);
        await expect(editor).toHaveValue(originalMemo);
      }
      if (test.cancel) {
        await editor.press('Escape');
        await expect(editor).toHaveCount(0);
        await flushFrame();
      } else {
        await blur();
      }
      const afterReopen = await state(page);
      assert.deepEqual(afterReopen.draftEvents, test.edit ? ['Intermediate draft', originalMemo] : [], label);
      if (!test.settled) {
        assert.deepEqual(afterReopen.patches, [firstPatch], label);
        assert.deepEqual(afterReopen.acknowledgements, [], label);
        await expect(before).toBeVisible();
        await release();
      }

      const restored = test.edit && !test.cancel && (test.settled || variant !== 'baseline');
      const expected = restored ? originalMemo : firstMemo;
      const expectedPatches = restored ? [firstPatch, restorePatch] : [firstPatch];
      await page.waitForFunction(total => window.acknowledgements.length >= total, expectedPatches.length);
      await flushFrame();
      await expect(restored ? before : first).toBeVisible();
      await expect(restored ? first : before).toHaveCount(0);
      const final = await state(page);
      console.log(label, 'after-acks', JSON.stringify({ initial, pending, reopenedDraft, afterReopen, final }));
      assert.deepEqual(final.patches, expectedPatches, label);
      assert.deepEqual(final.acknowledgements, expectedPatches.map(({ id, memo }) => ({ id, memo })), label);
      assert.equal(final.receipt.memo, expected, label);
      assert.equal(final.receipt.backendMemo, expected, label);
      assert.equal(final.reads.length, entries, label);

      await page.evaluate(() => window.setMemoVisibility('hidden'));
      assert.equal((await state(page)).reads.length, entries, label);
      await page.evaluate(() => window.setMemoVisibility('visible'));
      await page.waitForFunction(total => window.receiptReads.length >= total, entries + 1);
      await flushFrame();
      const refreshed = await state(page);
      console.log(label, 'after-refresh', JSON.stringify(refreshed));
      assert.deepEqual(refreshed.reads.at(-1), { id: entries + 1, path: '/api/v3/receipt/recent',
        passive: true, params: {}, memo: expected, ttl: 2400 }, label);
      assert.equal(refreshed.reads.length, entries + 1, label);
      assert.equal(refreshed.receipt.count, 1, label);
      assert.equal(refreshed.receipt.ttl, 2400, label);
      assert.equal(refreshed.receipt.memo, expected, label);
      await expect(restored ? before : first).toBeVisible();
      await expect(badge).toHaveText('1');
      assert.equal(new URL(page.url()).pathname, '/dashboard', label);
      assert.deepEqual(await page.evaluate(() => window.dashboardMemoRestoreUnexpectedApi), [], label);
      assert.deepEqual(await page.evaluate(() => window.dashboardMemoRestoreVueErrors), [], label);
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
if (failures.length > 0) throw new AggregateError(failures, 'Dashboard memo restoration fixture failed');
