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
      entry: resolve('tasks/develop/checks/dashboard_snapshot_entry.ts'),
      formats: ['iife'], name: 'DashboardSnapshot',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://workspace.invalid';
const html = '<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>D080</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');

const fixtures = [
  { id: 'late-empty-entry' },
  { id: 'old-first', oldFirst: true },
  { id: 'same-payload', matching: true },
  { id: 'direct-late-empty-entry', direct: true },
];
async function state(page) {
  return page.evaluate(() => {
    const root = document.querySelector('main');
    const badge = document.querySelector('[data-viewport-bottom-bar] a[href="/recent"] span[aria-label]');
    return {
      receipts: window.recentsSnapshot(),
      badge: badge ? { text: badge.textContent.trim(), label: badge.getAttribute('aria-label') } : null,
      showedCreated: root.innerText.includes('Created fixture receipt'),
      showedEmpty: root.innerText.includes('No recent secrets'),
      reads: [...window.receiptReads],
      replies: [...window.resolved],
      posts: [...window.posts],
      events: [...window.events],
    };
  });
}
async function checkBrowser(engine) {
  const browser = await engine.launch();
  const page = await browser.newPage({
    serviceWorkers: 'block', colorScheme: 'light', viewport: { width: 375, height: 800 },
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
      const query = new URLSearchParams();
      for (const key of ['matching', 'direct']) if (test[key]) query.set(key, '1');
      const label = [variant, engine.name(), test.id].join(' ');
      await page.goto(origin + '/dashboard?' + query);
      await page.waitForFunction(() => window.dashboardSnapshotMounted && window.receiptReads.length > 0);
      const main = page.locator('main');
      const empty = main.getByText('No recent secrets', { exact: true });
      const created = main.getByText('Created fixture receipt', { exact: true });
      const badge = page.locator('[data-viewport-bottom-bar] a[href="/recent"] span[aria-label]');
      const workspace = main.getByRole('checkbox', { name: 'Stay on page', exact: true });
      const form = main.locator('form').filter({ has: page.getByTestId('split-button-submit') });
      const textarea = form.locator('textarea');
      const submit = form.getByTestId('split-button-submit');
      await expect(empty).toBeVisible();
      await expect(badge).toHaveCount(0);
      const initial = await state(page);
      const entries = test.direct || variant === 'combined' ? 1 : 2;
      const oldCount = test.matching ? 1 : 0;
      assert.equal(initial.reads.length, entries, label);
      assert.deepEqual(initial.replies, [], label);
      assert.equal(initial.receipts.loaded, false, label);
      assert.ok(initial.reads.every(read => read.entry && read.count === oldCount &&
        read.path === '/api/v3/receipt/recent' && !read.passive && !Object.keys(read.params).length), label);
      if (test.oldFirst) {
        await page.evaluate(() => window.releaseEntryReads());
        await page.waitForFunction(() => window.recentsSnapshot().loaded);
        await expect(empty).toBeVisible();
        await expect(badge).toHaveCount(0);
      }

      await workspace.check();
      await textarea.fill('Synthetic Dashboard entry');
      await expect(textarea).toBeFocused();
      await expect(submit).toBeEnabled();
      await submit.click();
      await expect(created).toBeVisible();
      await expect(textarea).toHaveValue('');
      assert.equal(new URL(page.url()).pathname, '/dashboard', label);
      if (!test.direct) {
        await expect(badge).toBeVisible();
        await expect(badge).toHaveText('1');
      }
      const fresh = await state(page);
      assert.equal(fresh.receipts.count, 1, label);
      assert.deepEqual(fresh.receipts.memos, ['Created fixture receipt'], label);
      assert.deepEqual(fresh.posts, [{ method: 'POST', path: '/api/v3/secret/conceal',
        kind: 'conceal', ttl: 3600, sampleContent: true }], label);
      assert.equal(fresh.reads.length, entries + 1, label);
      assert.deepEqual(fresh.reads.at(-1), { id: entries + 1, path: '/api/v3/receipt/recent',
        passive: false, params: {}, count: 1, entry: false }, label);
      if (!test.oldFirst) {
        assert.deepEqual(fresh.replies, [{ id: entries + 1, count: 1 }], label);
        await page.evaluate(() => window.releaseEntryReads());
      }
      await page.waitForFunction(total => window.resolved.length === total, entries + 1);
      // The fixture records returned replies. Wait for their store and DOM consumers.
      await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
      const final = await state(page);
      console.log(label, JSON.stringify({ initial, fresh, final }));
      if (variant === 'baseline' && !test.oldFirst && !test.matching) {
        await expect(created).toHaveCount(0);
        await expect(empty).toBeVisible();
        await expect(badge).toHaveCount(0);
        assert.deepEqual(final.receipts, { loaded: true, count: 0, memos: [] }, label);
      } else {
        await expect(created).toBeVisible();
        await expect(empty).toHaveCount(0);
        if (!test.direct) await expect(badge).toHaveText('1');
        assert.deepEqual(final.receipts, { loaded: true, count: 1, memos: ['Created fixture receipt'] }, label);
      }
      const initialCompletions = Array.from({ length: entries }, (_, i) => ({ id: i + 1, count: oldCount }));
      const postCreateCompletion = { id: entries + 1, count: 1 };
      assert.deepEqual(final.replies, test.oldFirst
        ? [...initialCompletions, postCreateCompletion] : [postCreateCompletion, ...initialCompletions], label);
      assert.deepEqual(final.events, [...Array(entries).fill('GET'), 'POST', 'GET'], label);
      assert.deepEqual(await page.evaluate(() => window.dashboardSnapshotUnexpectedApi), [], label);
      assert.deepEqual(await page.evaluate(() => window.dashboardSnapshotVueErrors), [], label);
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
if (failures.length > 0) throw new AggregateError(failures, 'Dashboard snapshot fixture failed');
