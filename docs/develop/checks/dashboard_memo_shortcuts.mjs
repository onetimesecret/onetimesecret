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
      entry: resolve('tasks/develop/checks/dashboard_memo_shortcuts_entry.ts'),
      formats: ['iife'], name: 'DashboardMemoShortcuts',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://workspace.invalid';
const html = '<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>D088</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');

const fixtures = [
  { id: 'memo-control-enter', key: 'Control+Enter', memo: true, enabled: true },
  { id: 'memo-meta-enter', key: 'Meta+Enter', memo: true, enabled: true },
  { id: 'textarea-control-enter', key: 'Control+Enter', enabled: true },
  { id: 'textarea-meta-enter', key: 'Meta+Enter', enabled: true },
  { id: 'submit-control-enter', key: 'Control+Enter', enabled: true, button: true },
  { id: 'submit-meta-enter', key: 'Meta+Enter', enabled: true, button: true },
  { id: 'disabled-memo-control-enter', key: 'Control+Enter', memo: true },
  { id: 'disabled-memo-meta-enter', key: 'Meta+Enter', memo: true },
  { id: 'memo-plain-enter', key: 'Enter', memo: true, enabled: true },
  { id: 'textarea-plain-enter', key: 'Enter', enabled: true },
];
const memoDraft = 'Updated fixture memo';
const creationDraft = 'Synthetic creation draft';
const endpoint = '/api/v3/receipt/dashboard-fixture-receipt';
async function installEventTrace(page) {
  await page.evaluate(() => {
    const describe = element => ({
      tag: element?.tagName ?? null,
      type: element?.getAttribute('type') ?? null,
      testId: element?.getAttribute('data-testid') ?? null,
      title: element?.getAttribute('title') ?? null,
      text: element?.tagName === 'BUTTON' ? element.innerText.trim() : null,
    });
    const keys = [];
    const submits = [];
    const focus = [];
    document.addEventListener('keydown', event => {
      if (event.key !== 'Enter') return;
      const key = {
        key: event.key, control: event.ctrlKey, meta: event.metaKey,
        alt: event.altKey, shift: event.shiftKey, trusted: event.isTrusted,
        target: describe(event.target),
      };
      keys.push(key);
    }, true);
    document.addEventListener('submit', event => {
      submits.push({ submitter: describe(event.submitter), active: describe(document.activeElement) });
    }, true);
    document.addEventListener('focusin', event => focus.push(describe(event.target)), true);
    window.shortcutTrace = () => ({ active: describe(document.activeElement), keys, submits, focus });
  });
}
async function state(page) {
  return page.evaluate(() => ({
    ...window.shortcutTrace(),
    receipt: window.memoState(),
    reads: [...window.receiptReads],
    acknowledgements: [...window.acknowledgements],
    patches: [...window.patches],
    posts: [...window.posts],
    events: [...window.events],
  }));
}
async function checkBrowser(engine) {
  const browser = await engine.launch();
  const page = await browser.newPage({
    serviceWorkers: 'block', colorScheme: 'light', viewport: { width: 900, height: 800 },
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
      await page.waitForFunction(() => window.dashboardMemoShortcutsMounted && window.memoState().loaded);
      const entries = variant === 'combined' ? 1 : 2;
      const main = page.locator('main');
      const recent = main.locator('section[aria-labelledby="recent-secrets-heading"]');
      const memo = recent.getByRole('button', { name: 'Before memo', exact: true });
      const saved = recent.getByRole('button', { name: memoDraft, exact: true });
      const editor = recent.locator('li input[type="text"]');
      const submit = main.getByTestId('split-button-submit');
      const textarea = main.locator('form').filter({ has: page.getByTestId('split-button-submit') })
        .locator('textarea');
      const created = recent.getByText('Created fixture receipt', { exact: true });
      const workspace = main.getByRole('checkbox', { name: 'Stay on page', exact: true });
      const flushFrame = () => page.evaluate(() =>
        new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
      await expect(memo).toBeVisible();
      await workspace.check();
      if (test.enabled) {
        await textarea.fill(creationDraft);
        await expect(submit).toBeEnabled();
      } else {
        await expect(textarea).toHaveValue('');
        await expect(submit).toBeDisabled();
      }
      if (test.memo) {
        await memo.focus();
        await page.keyboard.press('Enter');
        await expect(editor).toBeFocused();
        await editor.fill(memoDraft);
        await expect(editor).toBeFocused();
      } else if (test.button) {
        await submit.focus();
        await expect(submit).toBeFocused();
      } else {
        await textarea.focus();
        await textarea.evaluate(input => input.setSelectionRange(input.value.length, input.value.length));
        await expect(textarea).toBeFocused();
      }
      await installEventTrace(page);
      const before = await state(page);
      assert.equal(before.reads.length, entries, label);
      assert.deepEqual(before.posts, [], label);
      assert.deepEqual(before.patches, [], label);

      await page.keyboard.press(test.key);
      await flushFrame();
      const afterKey = await state(page);
      console.log(label, 'after-key', JSON.stringify({ before, afterKey }));
      const event = afterKey.keys[0];
      assert.equal(afterKey.keys.length, 1, label);
      assert.equal(event.trusted, true, label);
      assert.equal(event.target.tag, test.memo ? 'INPUT' : test.button ? 'BUTTON' : 'TEXTAREA', label);
      assert.equal(event.control, test.key === 'Control+Enter', label);
      assert.equal(event.meta, test.key === 'Meta+Enter', label);
      assert.equal(event.alt, false, label);
      assert.equal(event.shift, false, label);

      const submits = test.enabled && test.key !== 'Enter' && (!test.memo || variant === 'baseline');
      assert.equal(afterKey.submits.length, submits ? 1 : 0, label);
      assert.equal(afterKey.posts.length, submits ? 1 : 0, label);
      if (submits) {
        assert.equal(afterKey.submits[0].submitter.testId, 'split-button-submit', label);
        assert.deepEqual(afterKey.posts, [{
          method: 'POST', path: '/api/v3/secret/conceal', kind: 'conceal', ttl: 3600, sampleContent: true,
        }], label);
        await expect(created).toBeVisible();
        await expect(textarea).toHaveValue('');
      } else {
        await expect(created).toHaveCount(0);
        await expect(textarea).toHaveValue(!test.enabled ? ''
          : test.memo ? creationDraft : creationDraft + '\n');
      }
      if (test.memo) {
        await expect(editor).toHaveCount(0);
        assert.ok(afterKey.patches.length >= 1, label);
        if (variant === 'combined') assert.equal(afterKey.patches.length, 1, label);
        assert.ok(afterKey.patches.every(patch => patch.path === endpoint && patch.memo === memoDraft), label);
      } else {
        assert.deepEqual(afterKey.patches, [], label);
      }
      await page.evaluate(() => window.releaseFirstAck());
      if (test.memo) await expect(saved).toBeVisible();
      else await expect(memo).toBeVisible();
      await flushFrame();
      const final = await state(page);
      console.log(label, 'settled', JSON.stringify(final));
      assert.deepEqual(final.posts, afterKey.posts, label);
      assert.deepEqual(final.patches, afterKey.patches, label);
      assert.equal(final.acknowledgements.length, final.patches.length, label);
      assert.equal(final.reads.length, entries + (submits ? 1 : 0), label);
      assert.equal(new URL(page.url()).pathname, '/dashboard', label);
      assert.deepEqual(await page.evaluate(() => window.dashboardMemoShortcutsUnexpectedApi), [], label);
      assert.deepEqual(await page.evaluate(() => window.dashboardMemoShortcutsVueErrors), [], label);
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
if (failures.length > 0) throw new AggregateError(failures, 'Dashboard memo and create keyboard fixture failed');
