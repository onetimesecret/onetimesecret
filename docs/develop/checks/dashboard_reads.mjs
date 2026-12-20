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
      entry: resolve('tasks/develop/checks/dashboard_reads_entry.ts'),
      formats: ['iife'], name: 'DashboardReads',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://workspace.invalid';
const html = '<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>D079</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');

const fixtures = [
  { id: 'cold-workspace', start: '/dashboard', visibleRefresh: true },
  { id: 'cold-direct', start: '/dashboard', direct: true },
  { id: 'warm-direct', start: '/dashboard', direct: true, warm: true },
  { id: 'warm-workspace', start: '/dashboard', warm: true },
  { id: 'held-route-change', start: '/account', transition: true },
  { id: 'settled-route-change', start: '/account', transition: true, settled: true },
  { id: 'submit-during-entry', start: '/dashboard', submit: true },
];
const active = { method: 'GET', path: '/api/v3/receipt/recent', passive: false, route: '/dashboard', params: {} };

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
        if (['/dashboard', '/account'].includes(url.pathname)) return route.fulfill({ contentType: 'text/html', body: html });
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
      for (const key of ['direct', 'warm', 'submit']) if (test[key]) query.set(key, '1');
      const label = [variant, engine.name(), test.id].join(' ');
      await page.goto(origin + test.start + '?' + query);
      await page.waitForFunction(() => window.dashboardReadsMounted && window.receiptReads.length > 0);
      const main = page.locator('main');
      const empty = main.getByText('No recent secrets', { exact: true });
      const receiptBadge = page.locator('[data-viewport-bottom-bar] a[href="/recent"] span[aria-label]');
      const read = () => page.evaluate(() => [...window.receiptReads]);
      const before = await read();
      const expectedBefore = test.id === 'warm-workspace' && variant === 'baseline' ? 3
        : test.warm ? 2
        : (test.id === 'cold-workspace' || test.submit) && variant === 'baseline' ? 2 : 1;
      assert.equal(before.length, expectedBefore, label);

      if (test.transition) {
        const layout = page.getByTestId('base-layout');
        await expect(page.getByTestId('account-fixture')).toBeVisible();
        await layout.evaluate(element => { window.originalDashboardLayout = element; });
        if (test.settled) {
          await page.evaluate(() => window.releaseRecents());
          await page.waitForFunction(() => window.recentsLoaded());
        }
        await page.evaluate(() => window.navigateRecents('/dashboard'));
        await page.waitForURL(origin + '/dashboard');
        assert.ok(await layout.evaluate(element => window.originalDashboardLayout === element), label);
      }
      const afterNavigation = await read();
      const expectedAfter = test.transition && (test.settled || variant === 'baseline') ? 2 : expectedBefore;
      assert.equal(afterNavigation.length, expectedAfter, label);
      const equivalent = test.transition ? [{ ...active, route: '/account' },
        ...(expectedAfter === 2 ? [active] : [])] : Array(expectedAfter).fill(active);
      assert.deepEqual(afterNavigation, equivalent, label);

      if (test.submit) {
        const workspace = main.getByRole('checkbox', { name: 'Stay on page', exact: true });
        await workspace.check();
        const form = main.locator('form').filter({ has: page.getByTestId('split-button-submit') });
        const textarea = form.locator('textarea');
        const submit = form.getByTestId('split-button-submit');
        await expect(empty).toBeVisible();
        await expect(receiptBadge).toHaveCount(0);
        await textarea.fill('Synthetic Dashboard entry');
        await expect(textarea).toBeFocused();
        await expect(submit).toBeEnabled();
        await submit.click();
        await expect.poll(() => page.evaluate(() => window.posts.length)).toBe(1);
        const posts = await page.evaluate(() => [...window.posts]);
        assert.deepEqual(posts, [{ method: 'POST', path: '/api/v3/secret/conceal',
          kind: 'conceal', ttl: 3600, sampleContent: true }], label);
        await expect.poll(async () => (await read()).length).toBe(expectedAfter + 1);
        assert.deepEqual((await read()).slice(expectedAfter), [active], label);
        assert.equal(await page.evaluate(() => window.recentsLoaded()), false, label);
        await expect(textarea).toHaveValue('');
        await page.evaluate(() => window.releaseRecents());
        await expect(main.getByText('Created fixture receipt', { exact: true })).toBeVisible();
        await expect(receiptBadge).toBeVisible();
        await expect(receiptBadge).toHaveText('1');
        assert.equal(new URL(page.url()).pathname, '/dashboard', label);
      } else {
        if (!test.warm) {
          await page.evaluate(() => window.releaseRecents());
          await page.waitForFunction(() => window.recentsLoaded());
          await expect(empty).toBeVisible();
        } else {
          await expect(main.getByText('Mounted fixture receipt', { exact: true })).toBeVisible();
          await expect(main.getByText('Seeded fixture receipt', { exact: true })).toHaveCount(0);
        }
      }

      if (test.visibleRefresh) {
        await page.evaluate(() => window.changeVisibility('hidden', 'Visibility fixture receipt'));
        await expect(empty).toBeVisible();
        assert.equal((await read()).length, expectedAfter, label);
        await page.evaluate(() => window.changeVisibility('visible', 'Visibility fixture receipt'));
        await expect(main.getByText('Visibility fixture receipt', { exact: true })).toBeVisible();
        assert.deepEqual((await read()).slice(expectedAfter), [{ ...active, passive: true }], label);
      }

      assert.deepEqual(await page.evaluate(() => window.dashboardReadsUnexpectedApi), [], label);
      assert.deepEqual(await page.evaluate(() => window.dashboardReadsVueErrors), [], label);
      assert.deepEqual(errors, [], label);
      const stats = await page.evaluate(() => ({
        finalReads: [...window.receiptReads], posts: [...window.posts], events: [...window.events],
      }));
      if (test.submit) assert.deepEqual(stats.events, [...Array(expectedAfter).fill('GET'), 'POST', 'GET'], label);
      console.log(label, JSON.stringify({ before, afterNavigation, ...stats }));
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
if (failures.length > 0) throw new AggregateError(failures, 'Dashboard request checks failed');
