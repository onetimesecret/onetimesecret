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
      entry: resolve('tasks/develop/checks/dashboard_memo_entry.ts'),
      formats: ['iife'], name: 'DashboardMemo',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://workspace.invalid';
const html = '<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>D081</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');

const fixtures = [
  { id: 'late-stale-memo' },
  { id: 'old-first', oldFirst: true },
  { id: 'late-matching-memo', matching: true },
];
async function state(page) {
  return page.evaluate(() => {
    const recent = document.querySelector('main section[aria-labelledby="recent-secrets-heading"]');
    const badge = document.querySelector('[data-viewport-bottom-bar] a[href="/recent"] span[aria-label]');
    return {
      receipt: window.memoState(),
      badge: badge ? { text: badge.textContent.trim(), label: badge.getAttribute('aria-label') } : null,
      showedBefore: recent?.innerText.includes('Before memo'),
      showedSaved: recent?.innerText.includes('Saved memo'),
      reads: [...window.receiptReads],
      replies: [...window.resolved],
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
      await page.goto(origin + '/dashboard' + (test.matching ? '?matching=1' : ''));
      await page.waitForFunction(() => window.dashboardMemoMounted && window.memoState().loaded);
      const entries = variant === 'combined' ? 1 : 2;
      const recent = page.locator('main section[aria-labelledby="recent-secrets-heading"]');
      const before = recent.getByRole('button', { name: 'Before memo', exact: true });
      const saved = recent.getByRole('button', { name: 'Saved memo', exact: true });
      const editor = recent.locator('li input[type="text"]');
      const badge = page.locator('[data-viewport-bottom-bar] a[href="/recent"] span[aria-label]');
      await expect(before).toBeVisible();
      await expect(badge).toHaveText('1');
      const initial = await state(page);
      assert.equal(initial.reads.length, entries, label);
      assert.deepEqual(initial.receipt, {
        loaded: true, count: 1, memo: 'Before memo', ttl: 3600, pendingMemo: 'Before memo',
      }, label);
      assert.ok(initial.reads.every(read => !read.passive && !Object.keys(read.params).length &&
        read.path === '/api/v3/receipt/recent' && read.memo === 'Before memo' && read.ttl === 3600), label);

      await page.evaluate(() => window.setMemoVisibility('hidden'));
      assert.equal((await state(page)).reads.length, entries, label);
      await page.evaluate(() => window.setMemoVisibility('visible'));
      await page.waitForFunction(total => window.receiptReads.length === total, entries + 1);
      const pending = await state(page);
      const captured = test.matching ? 'Saved memo' : 'Before memo';
      const passive = { id: entries + 1, path: '/api/v3/receipt/recent',
        passive: true, params: {}, memo: captured, ttl: 2400 };
      assert.deepEqual(pending.reads.at(-1), passive, label);
      assert.deepEqual(pending.replies, initial.replies, label);
      if (test.oldFirst) {
        await page.evaluate(() => window.releasePassiveRead());
        await page.waitForFunction(() => window.memoState().ttl === 2400);
        await expect(before).toBeVisible();
      }

      await before.click();
      await expect(editor).toBeFocused();
      await expect(editor).toHaveValue('Before memo');
      await editor.fill('Saved memo');
      await editor.press('Enter');
      await expect(editor).toHaveCount(0);
      await expect(saved).toBeVisible();
      await expect(badge).toHaveText('1');
      assert.equal(new URL(page.url()).pathname, '/dashboard', label);
      const fresh = await state(page);
      assert.equal(fresh.receipt.memo, 'Saved memo', label);
      assert.equal(fresh.receipt.ttl, test.oldFirst ? 2400 : 3600, label);
      assert.deepEqual(fresh.patches, [{
        path: '/api/v3/receipt/dashboard-fixture-receipt', memo: 'Saved memo',
      }], label);
      assert.equal(fresh.reads.length, entries + 1, label);
      if (!test.oldFirst) {
        assert.deepEqual(fresh.replies, initial.replies, label);
        await page.evaluate(() => window.releasePassiveRead());
      }
      await page.waitForFunction(total => window.resolved.length === total, entries + 1);
      // Wait for the returned visibility response to reach both store and live row.
      await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
      const final = await state(page);
      console.log(label, JSON.stringify({ initial, fresh, final }));
      const regressed = variant === 'baseline' && !test.oldFirst && !test.matching;
      await expect(regressed ? before : saved).toBeVisible();
      await expect(regressed ? saved : before).toHaveCount(0);
      await expect(badge).toHaveText('1');
      assert.equal(final.receipt.count, 1, label);
      assert.equal(final.receipt.memo, regressed ? 'Before memo' : 'Saved memo', label);
      assert.equal(final.receipt.ttl, 2400, label);
      assert.deepEqual(final.replies, [...initial.replies, { id: entries + 1, memo: captured, ttl: 2400 }], label);
      assert.deepEqual(final.events, [...Array(entries).fill('entry GET'), 'passive GET', 'PATCH'], label);
      assert.equal(final.reads.length, entries + 1, label);
      assert.deepEqual(final.patches, fresh.patches, label);
      assert.deepEqual(await page.evaluate(() => window.dashboardMemoUnexpectedApi), [], label);
      assert.deepEqual(await page.evaluate(() => window.dashboardMemoVueErrors), [], label);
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
if (failures.length > 0) throw new AggregateError(failures, 'Dashboard memo fixture failed');
