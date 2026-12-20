// Run from a test checkout with the repository's Playwright browsers installed.
import assert from 'node:assert/strict';
import { existsSync } from 'node:fs';
import { join, resolve } from 'node:path';
import vue from '@vitejs/plugin-vue';
import { build } from 'vite';
import { chromium, firefox, webkit } from 'playwright';
import { expect } from '@playwright/test';

assert.ok(existsSync('.test-mode'), 'Use a test checkout');
const variant = process.argv[2];
assert.ok(['baseline', 'D025', 'D027'].includes(variant), 'Specify baseline, D025 or D027');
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
      entry: resolve('tasks/develop/checks/receipt_frames_entry.ts'),
      formats: ['iife'], name: 'ReceiptFrames',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://receipt.invalid';
const html = '<!doctype html><html><head><title>D027</title></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

async function observe(browser, scenario) {
  const page = await browser.newPage({ serviceWorkers: 'block' });
  const errors = [];
  page.on('pageerror', error => errors.push(error.stack?.slice(0, 260) ?? error.message));
  await page.route('**/*', route => {
    const url = new URL(route.request().url());
    if (url.origin !== origin) return route.abort();
    if (url.pathname === '/probe.js') return route.fulfill({ contentType: 'text/javascript', body: entry.code });
    if (url.pathname.startsWith('/receipt/')) return route.fulfill({ contentType: 'text/html', body: html });
    return route.abort();
  });
  try {
    const initial = scenario === 'preload' ? 'second' : 'first';
    await page.goto(origin + '/receipt/' + initial + '?run=' + scenario, { waitUntil: 'domcontentloaded', timeout: 60000 });
    const finish = id => page.evaluate(key => window.receiptProbe.finish(key), id);
    const ready = key => page.waitForFunction(id => window.receiptProbe?.requests.includes(id), key, { timeout: 30000 });
    const field = page.getByRole('textbox', { name: '', exact: true });
    await ready(initial);
    if (scenario === 'ordered') {
      await finish('first');
      await expect(field).toHaveValue('first');
    }
    if (initial === 'first') {
      await page.getByRole('button', { name: 'Open second', exact: true }).click();
      await ready('second');
    }
    await page.waitForFunction(() => window.receiptProbe.frames.length === 3);
    const pending = await page.evaluate(() => {
      const { mounts, frames, requests, valueOnPage } = window.receiptProbe;
      return { mounts, frames, requests, pending: valueOnPage() };
    });
    await finish('second');
    await expect(field).toHaveValue('second');
    if (scenario === 'late') {
      await finish('first');
      await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
    }
    const settled = await page.evaluate(() => window.receiptProbe.valueOnPage());
    const summary = { browser: browser.browserType().name(), scenario, ...pending, settled };
    console.log(JSON.stringify(summary));
    assert.deepEqual(pending.requests, initial === 'first' ? ['first', 'second'] : ['second']);
    assert.deepEqual(pending.frames, ['absent', 'absent', 'absent']);
    assert.equal(pending.pending, 'absent');
    assert.equal(settled, scenario === 'late' && variant === 'baseline' ? 'first' : 'second');
    const expectedMounts = pending.requests.map(id =>
      id === 'second' && variant !== 'D027' && scenario !== 'late' ? 'first' : 'absent'
    );
    assert.deepEqual(pending.mounts, expectedMounts);
    assert.deepEqual(errors, []);
  } catch (error) {
    if (errors.length) console.error(errors.slice(0, 3));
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
    for (const scenario of ['ordered', 'preload', 'late']) await observe(browser, scenario);
  } finally {
    await browser.close();
  }
}
