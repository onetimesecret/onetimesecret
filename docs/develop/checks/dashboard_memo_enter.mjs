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
assert.equal(variant, 'baseline', 'Run the diagnostic against the unmodified baseline');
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

const fixtures = ['enter', 'explicit-blur'];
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
    for (const trigger of fixtures) {
      const label = [variant, engine.name(), trigger].join(' ');
      await page.goto(origin + '/dashboard');
      await page.waitForFunction(() => window.dashboardMemoSavesMounted && window.memoState().loaded);
      const recent = page.locator('main section[aria-labelledby="recent-secrets-heading"]');
      const before = recent.getByRole('button', { name: 'Before memo', exact: true });
      const saved = recent.getByRole('button', { name: 'First memo', exact: true });
      const editor = recent.locator('li input[type="text"]');
      await before.click();
      await expect(editor).toBeFocused();
      await expect(editor).toHaveValue('Before memo');
      await editor.evaluate(el => {
        window.editorEvents = [];
        el.addEventListener('keydown', event => window.editorEvents.push({ type: event.type, key: event.key }));
        el.addEventListener('blur', event => window.editorEvents.push({ type: event.type }));
      });
      await editor.fill('First memo');
      if (trigger === 'enter') {
        await editor.press('Enter');
      } else {
        await recent.getByRole('heading', { name: 'Receipts', exact: true }).click();
      }
      await expect(editor).toHaveCount(0);
      await page.evaluate(() => new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r))));
      const pending = await state(page);
      const editorEvents = await page.evaluate(() => window.editorEvents);
      const duplicates = engine.name() === 'chromium' && trigger === 'enter';
      console.log(label, JSON.stringify({ pending, editorEvents }));
      assert.equal(pending.patches.length, duplicates ? 2 : 1, label);
      assert.ok(pending.patches.every(patch => patch.memo === 'First memo' &&
        patch.path === '/api/v3/receipt/dashboard-fixture-receipt'), label);
      assert.deepEqual(pending.acknowledgements, duplicates ? [{ id: 2, memo: 'First memo' }] : [], label);
      await page.evaluate(() => window.releaseFirstAck());
      await expect(saved).toBeVisible();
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
if (failures.length > 0) throw new AggregateError(failures, 'Dashboard memo Enter fixture failed');
