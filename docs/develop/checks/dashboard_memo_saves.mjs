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
const pendingDraft = process.argv[3] === '--pending-draft';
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
      entry: resolve('tasks/develop/checks/dashboard_memo_saves_entry.ts'),
      formats: ['iife'], name: 'DashboardMemoSaves',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://workspace.invalid';
const html = '<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>D082</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');

const fixtures = [
  { id: 'first-ack-late' },
  { id: 'settled-first', settled: true },
];
async function state(page) {
  return page.evaluate(() => {
    const recent = document.querySelector('main section[aria-labelledby="recent-secrets-heading"]');
    const badge = document.querySelector('[data-viewport-bottom-bar] a[href="/recent"] span[aria-label]');
    return {
      receipt: window.memoState(),
      badge: badge?.textContent.trim(),
      showedFirst: recent?.innerText.includes('First memo'),
      showedSecond: recent?.innerText.includes('Second memo'),
      reads: [...window.receiptReads],
      acknowledgements: [...window.acknowledgements],
      patches: [...window.patches],
      events: [...window.events],
    };
  });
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
      await page.waitForFunction(() => window.dashboardMemoSavesMounted && window.memoState().loaded);
      const entries = variant === 'combined' ? 1 : 2;
      const recent = page.locator('main section[aria-labelledby="recent-secrets-heading"]');
      const before = recent.getByRole('button', { name: 'Before memo', exact: true });
      const first = recent.getByRole('button', { name: 'First memo', exact: true });
      const second = recent.getByRole('button', { name: 'Second memo', exact: true });
      const editor = recent.locator('li input[type="text"]');
      const badge = page.locator('[data-viewport-bottom-bar] a[href="/recent"] span[aria-label]');
      const edit = async (trigger, current, next) => {
        await trigger.click();
        await expect(editor).toBeFocused();
        await expect(editor).toHaveValue(current);
        await editor.fill(next);
        // Commit by blur so the ordering check has one intent and one write per edit.
        await recent.getByRole('heading', { name: 'Receipts', exact: true }).click();
        await expect(editor).toHaveCount(0);
      };
      const flushFrame = () => page.evaluate(() =>
        new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
      const release = () => page.evaluate(() => window.releaseFirstAck());
      const firstAck = { id: 1, memo: 'First memo' };
      const secondAck = { id: 2, memo: 'Second memo' };
      const endpoint = '/api/v3/receipt/dashboard-fixture-receipt';

      await expect(before).toBeVisible();
      await expect(badge).toHaveText('1');
      const initial = await state(page);
      assert.equal(initial.reads.length, entries, label);
      assert.equal(initial.receipt.memo, 'Before memo', label);
      assert.ok(initial.reads.every(read => !read.passive && !Object.keys(read.params).length &&
        read.path === '/api/v3/receipt/recent' && read.memo === 'Before memo'), label);
      await edit(before, 'Before memo', 'First memo');
      await page.waitForFunction(() => window.patches.length > 0);
      await expect(before).toBeVisible();
      const firstOut = await state(page);
      assert.equal(firstOut.receipt.backendMemo, 'First memo', label);
      assert.equal(firstOut.receipt.memo, 'Before memo', label);
      assert.deepEqual(firstOut.patches, [{ ...firstAck, path: endpoint }], label);
      assert.deepEqual(firstOut.acknowledgements, [], label);

      if (test.settled) {
        await release();
        await expect(first).toBeVisible();
        await edit(first, 'First memo', 'Second memo');
      } else {
        await edit(before, pendingDraft ? 'First memo' : 'Before memo', 'Second memo');
      }
      const backwards = variant === 'baseline' && !test.settled;
      const queued = variant !== 'baseline' && !test.settled;
      if (queued) {
        await flushFrame();
        const waiting = await state(page);
        assert.deepEqual(waiting.patches, [{ ...firstAck, path: endpoint }], label);
        assert.deepEqual(waiting.acknowledgements, [], label);
        assert.equal(waiting.receipt.backendMemo, 'First memo', label);
        await release();
      }
      await expect(second).toBeVisible();
      await expect(badge).toHaveText('1');
      const secondSeen = await state(page);
      assert.equal(secondSeen.receipt.backendMemo, 'Second memo', label);
      assert.equal(secondSeen.receipt.memo, 'Second memo', label);
      assert.deepEqual(secondSeen.patches, [
        { ...firstAck, path: endpoint }, { ...secondAck, path: endpoint },
      ], label);
      assert.deepEqual(secondSeen.acknowledgements, backwards ? [secondAck] : [firstAck, secondAck], label);
      if (backwards) {
        await release();
        await expect(first).toBeVisible();
        await expect(second).toHaveCount(0);
      }
      const afterAcks = await state(page);
      console.log(label, 'after-acks', JSON.stringify({ firstOut, secondSeen, afterAcks }));
      assert.equal(afterAcks.receipt.memo, backwards ? 'First memo' : 'Second memo', label);
      assert.equal(afterAcks.receipt.backendMemo, 'Second memo', label);
      assert.deepEqual(afterAcks.acknowledgements, backwards ? [secondAck, firstAck] : [firstAck, secondAck], label);
      assert.deepEqual(afterAcks.events, [...Array(entries).fill('entry GET'), ...(backwards
        ? ['write 1', 'write 2', 'ack 2', 'ack 1']
        : ['write 1', 'ack 1', 'write 2', 'ack 2'])], label);
      assert.equal(afterAcks.reads.length, entries, label);

      await page.evaluate(() => window.setMemoVisibility('hidden'));
      assert.equal((await state(page)).reads.length, entries, label);
      await page.evaluate(() => window.setMemoVisibility('visible'));
      await page.waitForFunction(total => window.receiptReads.length === total, entries + 1);
      await expect(second).toBeVisible();
      await expect(first).toHaveCount(0);
      await expect(badge).toHaveText('1');
      await flushFrame();
      const refreshed = await state(page);
      console.log(label, 'after-refresh', JSON.stringify(refreshed));
      assert.deepEqual(refreshed.reads.at(-1), { id: entries + 1, path: '/api/v3/receipt/recent',
        passive: true, params: {}, memo: 'Second memo', ttl: 2400 }, label);
      assert.equal(refreshed.receipt.count, 1, label);
      assert.equal(refreshed.receipt.ttl, 2400, label);
      assert.equal(refreshed.receipt.memo, 'Second memo', label);
      assert.equal(refreshed.receipt.pendingMemo, 'Second memo', label);
      assert.equal(new URL(page.url()).pathname, '/dashboard', label);
      assert.deepEqual(await page.evaluate(() => window.dashboardMemoSavesUnexpectedApi), [], label);
      assert.deepEqual(await page.evaluate(() => window.dashboardMemoSavesVueErrors), [], label);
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
if (failures.length > 0) throw new AggregateError(failures, 'Dashboard memo saves fixture failed');
