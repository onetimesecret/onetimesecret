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
      entry: resolve('tasks/develop/checks/dashboard_memo_focus_entry.ts'),
      formats: ['iife'], name: 'DashboardMemoFocus',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://workspace.invalid';
const html = '<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>D087</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');

const fixtures = [
  { id: 'save-enter', key: 'Enter', input: 'Updated fixture memo', restore: true },
  { id: 'cancel-escape', key: 'Escape', input: 'Discarded fixture memo', restore: true },
  { id: 'unchanged-enter', key: 'Enter', restore: true },
  { id: 'outside-tab', key: 'Tab', input: 'Updated fixture memo', deliberate: true },
  { id: 'outside-shift-tab', key: 'Shift+Tab', input: 'Updated fixture memo', deliberate: true },
];
const endpoint = '/api/v3/receipt/dashboard-fixture-receipt';
const initialMemo = 'Before memo';
async function initializeFocusTrace(page) {
  await page.evaluate(() => {
    const describe = element => ({
      tag: element?.tagName ?? null,
      label: element?.getAttribute('aria-label') ?? null,
      title: element?.getAttribute('title') ?? null,
      text: ['A', 'BUTTON'].includes(element?.tagName) ? element.innerText.trim() : null,
    });
    const events = [];
    document.addEventListener('focusin', event => events.push(describe(event.target)), true);
    window.memoFocusSnapshot = () => ({
      active: describe(document.activeElement),
      events: [...events],
    });
  });
}
async function state(page) {
  return page.evaluate(() => ({
    ...window.memoFocusSnapshot(),
    receipt: window.memoState(),
    reads: [...window.receiptReads],
    acknowledgements: [...window.acknowledgements],
    patches: [...window.patches],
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
      await page.waitForFunction(() => window.dashboardMemoFocusMounted && window.memoState().loaded);
      const entries = variant === 'combined' ? 1 : 2;
      const recent = page.locator('main section[aria-labelledby="recent-secrets-heading"]');
      const before = recent.getByRole('button', { name: initialMemo, exact: true });
      const trigger = recent.getByRole('button', { name: /^(Before memo|Updated fixture memo)$/ });
      const editor = recent.locator('li input[type="text"]');
      const copy = recent.getByRole('button', { name: 'Copy to clipboard', exact: true });
      const previous = recent.getByRole('img', { name: 'Encrypted', exact: true });
      const badge = page.locator('[data-viewport-bottom-bar] a[href="/recent"] span[aria-label]');
      const flushFrame = () => page.evaluate(() =>
        new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
      await expect(before).toBeVisible();
      await expect(badge).toHaveText('1');
      await initializeFocusTrace(page);

      // Establish the initial control without pointer input, then use native browser keys.
      await before.focus();
      await expect(before).toBeFocused();
      await page.keyboard.press('Enter');
      await expect(editor).toBeFocused();
      await expect(editor).toHaveValue(initialMemo);
      if (test.input) await editor.fill(test.input);
      await expect(editor).toBeFocused();
      const editing = await state(page);
      assert.equal(editing.active.tag, 'INPUT', label);
      assert.deepEqual(editing.patches, [], label);

      await page.keyboard.press(test.key);
      await expect(editor).toHaveCount(0);
      await flushFrame();
      const closed = await state(page);
      console.log(label, 'closed', JSON.stringify({ editing, closed }));
      const shouldSave = Boolean(test.input) && test.key !== 'Escape';
      const savedMemo = shouldSave ? test.input : initialMemo;
      const expectedWrites = !shouldSave ? 0
        : test.key === 'Enter' && variant !== 'combined' && engine.name() === 'chromium' ? 2 : 1;
      assert.equal(closed.patches.length, expectedWrites, label);
      assert.ok(closed.patches.every(patch => patch.path === endpoint && patch.memo === savedMemo), label);
      if (test.restore) {
        if (variant === 'baseline') assert.equal(closed.active.tag, 'BODY', label);
        else await expect(trigger).toBeFocused();
        await page.keyboard.press('Tab');
        await flushFrame();
      }
      const navigated = await state(page);
      console.log(label, 'navigated', JSON.stringify(navigated));
      if (test.deliberate || variant !== 'baseline') {
        await expect(test.key === 'Shift+Tab' ? previous : copy).toBeFocused();
      } else {
        await expect(trigger).toBeFocused();
      }

      await page.evaluate(() => { window.memoActiveBeforeAck = document.activeElement; });
      await page.evaluate(() => window.releaseFirstAck());
      await expect(recent.getByRole('button', { name: savedMemo, exact: true })).toBeVisible();
      await flushFrame();
      const settled = await state(page);
      console.log(label, 'settled', JSON.stringify(settled));
      assert.equal(await page.evaluate(() => window.memoActiveBeforeAck === document.activeElement), true, label);
      assert.equal(settled.receipt.memo, savedMemo, label);
      assert.equal(settled.receipt.backendMemo, savedMemo, label);
      assert.deepEqual(settled.patches, closed.patches, label);
      assert.equal(settled.acknowledgements.length, expectedWrites, label);
      assert.equal(settled.reads.length, entries, label);
      assert.equal(new URL(page.url()).pathname, '/dashboard', label);
      assert.deepEqual(await page.evaluate(() => window.dashboardMemoFocusUnexpectedApi), [], label);
      assert.deepEqual(await page.evaluate(() => window.dashboardMemoFocusVueErrors), [], label);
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
if (failures.length > 0) throw new AggregateError(failures, 'Dashboard memo focus fixture failed');
