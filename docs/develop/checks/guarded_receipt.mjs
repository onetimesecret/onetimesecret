// Run from a test checkout with the repository's Playwright browsers installed.
import assert from 'node:assert/strict';
import { existsSync, readFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import vue from '@vitejs/plugin-vue';
import { build } from 'vite';
import { chromium, firefox, webkit } from 'playwright';
import { expect } from '@playwright/test';

assert.ok(existsSync('.test-mode'), 'Use a test checkout');
const variant = process.argv[2];
assert.ok(['D032', 'D042'].includes(variant), 'Specify D032 or D042');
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
      entry: resolve('tasks/develop/checks/guarded_receipt_entry.ts'),
      formats: ['iife'], name: 'GuardedReceipt',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://guard.invalid';
const html = '<!doctype html><html><head><title>D044</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';


const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');
async function observe(browser, form, outcome) {
  const page = await browser.newPage({ serviceWorkers: 'block' });
  const errors = [];
  page.on('pageerror', error => errors.push(error.message.slice(0, 180)));
  await page.route('**/*', route => {
    const url = new URL(route.request().url());
    if (url.origin !== origin) return route.abort();
    if (url.pathname === '/probe.js') return route.fulfill({ contentType: 'text/javascript; charset=utf-8', body: entry.code });
    if (url.pathname === '/probe.css') return route.fulfill({ contentType: 'text/css', body: css });
    if (url.pathname.startsWith('/receipt/')) return route.fulfill({ contentType: 'text/html; charset=utf-8', body: html });
    return route.abort();
  });
  const initial = '/receipt/first' + (form === 'page' ? '/burn' : '');
  try {
    await page.goto(origin + initial, { waitUntil: 'load', timeout: 60000 });
    const hook = form === 'page' ? 'burn-page-submit' : 'burn-secret-btn';
    await expect(page.getByTestId(hook)).toBeVisible();
    if (outcome !== 'in-place') {
      await page.getByRole('button', { name: 'Leave page', exact: true }).click();
      await page.waitForFunction(() => !!window.actionProbe.release);
    }
    if (form === 'embedded') await page.getByTestId('burn-secret-btn').click();
    const action = page.getByTestId(form === 'page' ? 'burn-page-submit' : 'burn-confirm-btn');
    await expect(action).toBeEnabled();
    await action.click();
    await page.waitForFunction(() => !!window.actionProbe.finish);
    await page.evaluate(() => window.actionProbe.finish());
    const redirect = variant === 'D032' || outcome === 'in-place';
    if (redirect) {
      await page.waitForFunction(() => window.actionProbe.reads === 2);
      assert.match(page.url(), /\/receipt\/first\?ts=\d+$/);
    }
    await page.waitForFunction(() => window.actionProbe.terminal());
    if (outcome !== 'in-place') {
      await page.evaluate(accept => window.actionProbe.release(accept), outcome === 'accept');
      await page.waitForFunction(() => window.actionProbe.finished);
      if (!redirect) await expect(page).toHaveURL(origin + (outcome === 'accept' ? '/away' : initial));
      if (!redirect && outcome === 'cancel') {
        assert.ok(await page.evaluate(() => window.actionProbe.terminal()));
        await expect(page.getByTestId(hook)).toHaveCount(0);
      }
    }
    const actual = await page.evaluate(() => {
      const { actions, reads, arrived } = window.actionProbe;
      return { actions, reads, arrived };
    });
    assert.deepEqual(actual, {
      actions: 1, reads: redirect ? 2 : 1, arrived: !redirect && outcome === 'accept',
    });
    assert.deepEqual(errors, []);
    console.log(JSON.stringify({ engine: browser.browserType().name(), form, outcome, ...actual }));
  } catch (error) {
    console.error(errors);
    throw error;
  } finally {
    await page.close();
  }
}
const names = process.argv.length > 3 ? process.argv.slice(3) : ['chromium'];
for (const name of names) {
  const engine = { chromium, webkit, firefox }[name];
  assert.ok(engine, 'Unknown browser');
  const browser = await engine.launch({ headless: true, timeout: 30000 });
  try {
    for (const layout of ['embedded', 'page']) {
      for (const mode of ['in-place', 'accept', 'cancel']) await observe(browser, layout, mode);
    }
  } finally {
    await browser.close();
  }
}
