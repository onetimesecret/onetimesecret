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
      entry: resolve('tasks/develop/checks/dashboard_memo_composition_entry.ts'),
      formats: ['iife'], name: 'DashboardMemoComposition',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://workspace.invalid';
const html = '<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>D085</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');

const fixtures = [
  { id: 'composing-enter', compose: true, key: 'Enter', finish: 'blur' },
  { id: 'composing-escape', compose: true, key: 'Escape', finish: 'Escape' },
  { id: 'plain-enter-after-composition', compose: true, finish: 'Enter' },
  { id: 'legacy-229-enter', legacy: true, key: 'Enter', finish: 'blur' },
  { id: 'legacy-229-escape', legacy: true, key: 'Escape', finish: 'Escape' },
  { id: 'plain-escape', finish: 'Escape' },
  { id: 'plain-blur-after-composition', compose: true, finish: 'blur' },
];
const endpoint = '/api/v3/receipt/dashboard-fixture-receipt';
const initialMemo = 'Before memo';
const priorDraft = 'Previously typed memo';
const convertedDraft = '変換後のメモ';

// These are synthetic composition events on the real editor, independent of OS input methods.
async function startComposition(editor) {
  await editor.evaluate((input, draft) => {
    input.dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true }));
    input.value = draft;
    input.dispatchEvent(new InputEvent('input', {
      bubbles: true, data: draft, inputType: 'insertCompositionText', isComposing: true,
    }));
  }, convertedDraft);
}
async function endComposition(editor) {
  await editor.evaluate((input, draft) => {
    input.dispatchEvent(new CompositionEvent('compositionend', { bubbles: true, data: draft }));
  }, convertedDraft);
}
async function dispatchCompositionKey(editor, { key, legacy }) {
  return editor.evaluate((input, { key, legacy }) => {
    const event = new KeyboardEvent('keydown', {
      key, bubbles: true, cancelable: true, isComposing: !legacy, keyCode: legacy ? 229 : 0,
    });
    const override = legacy && event.keyCode !== 229;
    if (override) Object.defineProperty(event, 'keyCode', { value: 229 });
    const detail = {
      key: event.key, isComposing: event.isComposing, keyCode: event.keyCode,
      isTrusted: event.isTrusted, legacyFieldOverridden: Boolean(override),
    };
    input.dispatchEvent(event);
    return detail;
  }, { key, legacy: Boolean(legacy) });
}
async function state(page) {
  return page.evaluate(() => ({
    receipt: window.memoState(),
    reads: [...window.receiptReads],
    acknowledgements: [...window.acknowledgements],
    patches: [...window.patches],
    events: [...window.events],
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
      await page.waitForFunction(() => window.dashboardMemoCompositionMounted && window.memoState().loaded);
      const entries = variant === 'combined' ? 1 : 2;
      const recent = page.locator('main section[aria-labelledby="recent-secrets-heading"]');
      const before = recent.getByRole('button', { name: initialMemo, exact: true });
      const editor = recent.locator('li input[type="text"]');
      const heading = recent.getByRole('heading', { name: 'Receipts', exact: true });
      const badge = page.locator('[data-viewport-bottom-bar] a[href="/recent"] span[aria-label]');
      const flushFrame = () => page.evaluate(() =>
        new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
      const release = () => page.evaluate(() => window.releaseFirstAck());
      await expect(before).toBeVisible();
      await expect(badge).toHaveText('1');
      await before.click();
      await expect(editor).toBeFocused();
      await expect(editor).toHaveValue(initialMemo);
      await editor.fill(priorDraft);
      if (test.compose) {
        await startComposition(editor);
        await expect(editor).toHaveValue(convertedDraft);
      }

      let keyEvent;
      let afterKey;
      let desiredMemo;
      let prematureMemos;
      if (test.key) {
        keyEvent = await dispatchCompositionKey(editor, test);
        await flushFrame();
        afterKey = await state(page);
        assert.equal(keyEvent.key, test.key, label);
        assert.equal(keyEvent.isComposing, !test.legacy, label);
        assert.equal(keyEvent.keyCode, test.legacy ? 229 : 0, label);
        assert.equal(keyEvent.isTrusted, false, label);
        console.log(label, 'after-key', JSON.stringify({ keyEvent, afterKey }));
        if (variant === 'baseline') {
          await expect(editor).toHaveCount(0);
          prematureMemos = [];
          if (test.key === 'Enter') {
            prematureMemos.push(priorDraft);
            if (engine.name() === 'chromium') {
              prematureMemos.push(test.compose ? convertedDraft : priorDraft);
            }
          } else if (test.compose && engine.name() === 'chromium') {
            // Removing the composing field results in a change/blur save on Chromium.
            prematureMemos.push(convertedDraft);
          }
          assert.deepEqual(afterKey.patches.map(patch => patch.memo), prematureMemos, label);
          assert.deepEqual(afterKey.acknowledgements, prematureMemos.length === 2
            ? [{ id: 2, memo: prematureMemos[1] }] : [], label);
          desiredMemo = prematureMemos[0] ?? initialMemo;
          await release();
        } else {
          await expect(editor).toBeFocused();
          await expect(editor).toHaveValue(test.compose ? convertedDraft : priorDraft);
          assert.deepEqual(afterKey.patches, [], label);
          assert.equal(afterKey.receipt.backendMemo, initialMemo, label);
        }
      }

      if (!test.key || variant !== 'baseline') {
        if (test.compose) await endComposition(editor);
        await release();
        if (test.finish === 'blur') await heading.click();
        else await editor.press(test.finish);
        await expect(editor).toHaveCount(0);
        desiredMemo = test.finish === 'Escape' ? initialMemo : test.compose ? convertedDraft : priorDraft;
      }
      await expect(recent.getByRole('button', { name: desiredMemo, exact: true })).toBeVisible();
      await expect(badge).toHaveText('1');
      await flushFrame();
      const final = await state(page);
      console.log(label, 'complete', JSON.stringify({ keyEvent, desiredMemo, final }));
      assert.equal(final.receipt.memo, desiredMemo, label);
      assert.equal(final.receipt.backendMemo, prematureMemos?.at(-1) ?? desiredMemo, label);
      if (desiredMemo === initialMemo) {
        assert.deepEqual(final.patches, [], label);
      } else {
        assert.ok(final.patches.length > 0, label);
        assert.ok(final.patches.every(patch => patch.path === endpoint), label);
        if (prematureMemos) assert.deepEqual(final.patches.map(patch => patch.memo), prematureMemos, label);
        else assert.ok(final.patches.every(patch => patch.memo === desiredMemo), label);
        assert.equal(final.acknowledgements.length, final.patches.length, label);
        if (variant === 'combined' || test.finish === 'blur' && (!test.key || variant !== 'baseline')) {
          assert.equal(final.patches.length, 1, label);
        }
      }
      assert.equal(final.reads.length, entries, label);
      assert.equal(new URL(page.url()).pathname, '/dashboard', label);
      assert.deepEqual(await page.evaluate(() => window.dashboardMemoCompositionUnexpectedApi), [], label);
      assert.deepEqual(await page.evaluate(() => window.dashboardMemoCompositionVueErrors), [], label);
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
if (failures.length > 0) throw new AggregateError(failures, 'Dashboard memo composition fixture failed');
