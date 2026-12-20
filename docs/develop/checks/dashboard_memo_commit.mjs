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
      entry: resolve('tasks/develop/checks/dashboard_memo_enter_entry.ts'),
      formats: ['iife'], name: 'DashboardMemoEnter',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://workspace.invalid';
const html = '<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>D083</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');

const fixtures = [
  { id: 'enter-pending', commit: 'Enter' },
  { id: 'explicit-blur', commit: 'blur' },
  { id: 'escape-then-new-edit', commit: 'blur', escape: true },
  { id: 'unchanged-enter', unchanged: true, commit: 'Enter' },
  { id: 'empty-memo-enter', empty: true, commit: 'Enter' },
];
const endpoint = '/api/v3/receipt/dashboard-fixture-receipt';
async function state(page) {
  return page.evaluate(() => ({
    receipt: window.memoState(),
    reads: [...window.receiptReads],
    acknowledgements: [...window.acknowledgements],
    patches: [...window.patches],
    events: [...window.events],
    editorEvents: [...(window.editorEvents ?? [])],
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
      await page.goto(origin + '/dashboard' + (test.empty ? '?empty=1' : ''));
      await page.waitForFunction(() => window.dashboardMemoEnterMounted && window.memoState().loaded);
      const entries = variant === 'combined' ? 1 : 2;
      const recent = page.locator('main section[aria-labelledby="recent-secrets-heading"]');
      const initialMemo = test.empty ? '' : 'Before memo';
      const before = recent.getByRole('button', { name: test.empty ? 'demo' : initialMemo, exact: true });
      const first = recent.getByRole('button', { name: 'First memo', exact: true });
      const second = recent.getByRole('button', { name: 'Second memo', exact: true });
      const editor = recent.locator('li input[type="text"]');
      const heading = recent.getByRole('heading', { name: 'Receipts', exact: true });
      const badge = page.locator('[data-viewport-bottom-bar] a[href="/recent"] span[aria-label]');
      const flushFrame = () => page.evaluate(() =>
        new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
      const open = async (trigger, value) => {
        await trigger.click();
        await expect(editor).toBeFocused();
        await expect(editor).toHaveValue(value);
        await editor.evaluate(input => {
          window.editorEvents = [];
          input.addEventListener('keydown', event => {
            window.editorEvents.push({ type: event.type, key: event.key });
          }, { capture: true });
          input.addEventListener('blur', event => {
            window.editorEvents.push({ type: event.type });
          });
        });
      };
      const commit = async (mode, value) => {
        await editor.fill(value);
        if (mode === 'blur') await heading.click();
        else await editor.press(mode);
        await expect(editor).toHaveCount(0);
        await flushFrame();
      };

      await expect(before).toBeVisible();
      await expect(badge).toHaveText('1');
      assert.equal((await state(page)).reads.length, entries, label);
      await open(before, initialMemo);
      let cancelled;
      if (test.escape) {
        await commit('Escape', 'Discard this memo');
        await expect(before).toBeVisible();
        cancelled = await state(page);
        assert.deepEqual(cancelled.patches, [], label);
        assert.equal(cancelled.receipt.memo, initialMemo, label);
        assert.deepEqual(cancelled.editorEvents.filter(event => event.type === 'keydown'),
          [{ type: 'keydown', key: 'Escape' }], label);
        await open(before, initialMemo);
      }

      await commit(test.commit, test.unchanged ? '  Before memo   ' : ' First memo  ');
      const pending = await state(page);
      const duplicate = variant === 'baseline' && engine.name() === 'chromium' && test.commit === 'Enter' && !test.unchanged;
      const expected = test.unchanged ? 0 : duplicate ? 2 : 1;
      console.log(label, 'pending', JSON.stringify({ cancelled, pending }));
      assert.equal(pending.patches.length, expected, label);
      assert.ok(pending.patches.every(patch => patch.path === endpoint && patch.memo === 'First memo'), label);
      assert.deepEqual(pending.acknowledgements, duplicate ? [{ id: 2, memo: 'First memo' }] : [], label);
      assert.deepEqual(pending.editorEvents.filter(event => event.type === 'keydown'),
        test.commit === 'Enter' ? [{ type: 'keydown', key: 'Enter' }] : [], label);
      if (test.commit === 'blur' || duplicate) {
        assert.equal(pending.editorEvents.filter(event => event.type === 'blur').length, 1, label);
      }
      if (duplicate) await expect(first).toBeVisible();
      else await expect(before).toBeVisible();

      await page.evaluate(() => window.releaseFirstAck());
      if (test.unchanged) {
        await expect(before).toBeVisible();
        assert.equal(pending.receipt.backendMemo, initialMemo, label);
      } else {
        await expect(first).toBeVisible();
        await flushFrame();
        const settled = await state(page);
        assert.equal(settled.receipt.memo, 'First memo', label);
        assert.deepEqual(settled.acknowledgements, (duplicate ? [2, 1] : [1])
          .map(id => ({ id, memo: 'First memo' })), label);
        if (test.escape) {
          await open(first, 'First memo');
          await commit('blur', 'Second memo');
          await expect(second).toBeVisible();
          const reopened = await state(page);
          assert.deepEqual(reopened.patches, [
            { id: 1, path: endpoint, memo: 'First memo' },
            { id: 2, path: endpoint, memo: 'Second memo' },
          ], label);
          assert.deepEqual(reopened.acknowledgements, [
            { id: 1, memo: 'First memo' }, { id: 2, memo: 'Second memo' },
          ], label);
        }
      }
      const final = await state(page);
      console.log(label, 'final', JSON.stringify(final));
      await expect(badge).toHaveText('1');
      assert.equal(final.reads.length, entries, label);
      assert.equal(new URL(page.url()).pathname, '/dashboard', label);
      assert.deepEqual(await page.evaluate(() => window.dashboardMemoEnterUnexpectedApi), [], label);
      assert.deepEqual(await page.evaluate(() => window.dashboardMemoEnterVueErrors), [], label);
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
