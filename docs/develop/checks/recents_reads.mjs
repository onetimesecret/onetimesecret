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
      entry: resolve('tasks/develop/checks/recents_reads_entry.ts'),
      formats: ['iife'], name: 'RecentsReads',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://workspace.invalid';
const html = '<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>D077</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');

const failureFixture = { id: 'cold-failure-retry', start: '/recent', fail: true };
const fixtures = process.argv[3] === '--error' ? [failureFixture] : [
  { id: 'cold-workspace', start: '/recent', visibleRefresh: true },
  { id: 'cold-direct', start: '/recent', direct: true },
  { id: 'warm-direct', start: '/recent', direct: true, warm: true },
  { id: 'warm-workspace', start: '/recent', warm: true },
  { id: 'held-route-change', start: '/account', transition: true },
  { id: 'settled-route-change', start: '/account', transition: true, settled: true },
];
const asset = '<svg xmlns="http://www.w3.org/2000/svg" width="180" height="80"><rect width="180" height="80" fill="#123456"/></svg>';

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
        if (['/recent', '/account'].includes(url.pathname)) return route.fulfill({ contentType: 'text/html', body: html });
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
      const query = new URLSearchParams();
      for (const key of ['direct', 'warm', 'fail']) if (test[key]) query.set(key, '1');
      const label = [variant, engine.name(), test.id].join(' ');
      await page.goto(origin + test.start + '?' + query);
      await page.waitForFunction(() => window.recentsReadsMounted && window.receiptReads.length > 0);
      const main = page.locator('main');
      const loading = main.locator('[role="status"][aria-busy="true"]');
      if (test.start === '/recent' && !test.warm) await expect(loading).toBeVisible();
      const before = await page.evaluate(() => [...window.receiptReads]);
      const expectedBefore = test.id === 'warm-workspace' ||
        ((test.id === 'cold-workspace' || test.fail) && variant === 'baseline') ? 2 : 1;
      assert.equal(before.length, expectedBefore, label);

      if (test.transition) {
        const layout = page.getByTestId('base-layout');
        await expect(page.getByTestId('account-fixture')).toBeVisible();
        await layout.evaluate(element => { window.originalRecentsLayout = element; });
        if (test.settled) {
          await page.evaluate(() => window.releaseRecents());
          await page.waitForFunction(() => window.recentsLoaded());
        }
        await page.evaluate(() => window.navigateRecents('/recent'));
        await page.waitForURL(origin + '/recent');
        assert.ok(await layout.evaluate(element => window.originalRecentsLayout === element), label);
        if (!test.settled) await expect(loading).toBeVisible();
      }
      const afterNavigation = await page.evaluate(() => [...window.receiptReads]);
      const expectedAfter = test.id === 'held-route-change' && variant === 'baseline' ? 2 : expectedBefore;
      assert.equal(afterNavigation.length, expectedAfter, label);
      assert.ok(afterNavigation.every(request => !request.passive && !Object.keys(request.params).length), label);

      if (test.fail) {
        const failure = main.getByText('Synthetic Recents load failure', { exact: true });
        const layout = page.getByTestId('base-layout');
        await layout.evaluate(element => { window.originalRecentsLayout = element; });
        await page.evaluate(() => window.releaseRecents());
        await expect(failure).toBeVisible();
        await expect(loading).toBeHidden();
        await expect(main.getByRole('heading', { name: 'No recent secrets', exact: true })).toHaveCount(0);
        assert.equal(await page.evaluate(() => window.recentsLoaded()), false, label);
        await page.evaluate(() => window.allowReceiptRetry());
        await page.evaluate(() => window.navigateRecents('/account'));
        await expect(page.getByTestId('account-fixture')).toBeVisible();
        await page.evaluate(() => window.navigateRecents('/recent'));
        await expect(main.getByText('Pending memo', { exact: true })).toBeVisible();
        await expect(failure).toHaveCount(0);
        assert.ok(await layout.evaluate(element => window.originalRecentsLayout === element), label);
        assert.equal(await page.evaluate(() => window.recentsLoaded()), true, label);
        const reads = await page.evaluate(() => [...window.receiptReads]);
        assert.deepEqual(reads.slice(expectedAfter), [{ passive: false, route: '/recent', params: {} }], label);
        assert.deepEqual(await page.evaluate(() => window.recentsReadsUnexpectedApi), [], label);
        const vueErrors = await page.evaluate(() => [...window.recentsReadsVueErrors]);
        console.log(label, JSON.stringify({
          before, reads, pageErrors: errors, vueErrors,
          errorWasVisible: true, layoutPreserved: true, retrySucceeded: true,
        }));
        assert.equal(errors.length, variant === 'baseline' ? 1 : 0, label);
        assert.equal(vueErrors.length, variant === 'candidate' ? 1 : 0, label);
        assert.ok([...errors, ...vueErrors.map(error => error.message)].every(message =>
          message.includes('Synthetic Recents load failure')), label);
        continue;
      }

      if (!test.warm) {
        await page.evaluate(() => window.releaseRecents());
        await expect(main.getByRole('heading', { name: 'No recent secrets', exact: true })).toBeVisible();
      } else {
        await expect(main.getByText('Pending memo', { exact: true })).toBeVisible();
      }
      await expect(loading).toBeHidden();
      assert.equal(await page.evaluate(() => window.receiptReads.length), expectedAfter, label);

      let visibilityReads;
      if (test.visibleRefresh) {
        await page.evaluate(() => window.changeVisibility('hidden', 'pending'));
        await expect(main.getByRole('heading', { name: 'No recent secrets', exact: true })).toBeVisible();
        assert.equal(await page.evaluate(() => window.receiptReads.length), expectedAfter, label);
        await page.evaluate(() => window.changeVisibility('visible', 'pending'));
        await expect(main.getByText('Pending memo', { exact: true })).toBeVisible();
        await expect(loading).toBeHidden();
        visibilityReads = await page.evaluate(() => [...window.receiptReads]);
        assert.deepEqual(visibilityReads.slice(expectedAfter), [{ passive: true, route: '/recent', params: {} }], label);
      }

      let cachedReturn;
      if (test.transition) {
        await page.evaluate(() => window.navigateRecents('/account'));
        await expect(page.getByTestId('account-fixture')).toBeVisible();
        await page.evaluate(() => window.navigateRecents('/recent'));
        await expect(main.getByRole('heading', { name: 'No recent secrets', exact: true })).toBeVisible();
        cachedReturn = await page.evaluate(() => [...window.receiptReads]);
        assert.deepEqual(cachedReturn, afterNavigation, label);
      }

      assert.deepEqual(await page.evaluate(() => window.recentsReadsUnexpectedApi), [], label);
      assert.deepEqual(await page.evaluate(() => window.recentsReadsVueErrors), [], label);
      assert.deepEqual(errors, [], label);
      console.log(label, JSON.stringify({ before, afterNavigation, visibilityReads, cachedReturn }));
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
if (failures.length > 0) throw new AggregateError(failures, 'Recents request checks failed');
