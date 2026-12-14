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
assert.ok(['baseline', 'D015'].includes(variant), 'Specify baseline or D015');
const root = process.cwd();
const result = await build({
  configFile: false,
  envFile: false,
  publicDir: false,
  logLevel: 'error',
  plugins: [vue(), {
    name: 'message-only',
    enforce: 'pre',
    resolveId(id) {
      for (const stub of ['AuthView', 'AuthMethodSelector', 'OIcon']) {
        if (id.endsWith('/' + stub + '.vue')) return '\0stub:' + stub;
      }
    },
    load(id) {
      if (id === '\0stub:AuthView') return "export default { setup(_, { slots }) { return () => slots.form?.(); } }";
      if (id.startsWith('\0stub:')) return 'export default { render() { return null; } }';
    },
  }],
  resolve: { alias: {
    '@': join(root, 'src'), '@generated': join(root, 'generated'), '@locales': join(root, 'locales'),
  } },
  define: { 'process.env.NODE_ENV': JSON.stringify('production'), __INTLIFY_PROD_DEVTOOLS__: false, __SENTRY_RELEASE__: JSON.stringify('probe') },
  build: {
    write: false,
    minify: false,
    rollupOptions: { output: { intro: 'const process = { env: { NODE_ENV: "production" } };' } },
    lib: {
      entry: resolve('tasks/develop/checks/signin_history_entry.ts'),
      formats: ['iife'], name: 'SigninHistory',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://history.invalid';
const html = '<!doctype html><html><head><title>D036</title></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

async function observe(browser, scenario) {
  const page = await browser.newPage({ serviceWorkers: 'block' });
  const errors = [];
  page.on('pageerror', error => errors.push(error.message.slice(0, 180)));
  await page.route('**/*', route => {
    const url = new URL(route.request().url());
    if (url.origin !== origin) return route.abort();
    if (url.pathname === '/probe.js') return route.fulfill({ contentType: 'text/javascript', body: entry.code });
    if (url.pathname.endsWith('/signin')) return route.fulfill({ contentType: 'text/html', body: html });
    return route.abort();
  });
  const base = scenario === 'both' ? '/embedded/' : '/';
  const start = new URL(base + 'signin', origin);
  start.searchParams.set('keep', 'a b');
  start.hash = 'section';
  const clean = start.href;
  const error = scenario !== 'notice';
  const notice = scenario !== 'error';
  if (error) start.searchParams.set('auth_error', 'sso_failed');
  if (notice) start.searchParams.set('auth_notice', 'link_verification_sent');
  const check = async (e, n) => {
    await expect(page.getByTestId('signin-auth-error')).toHaveCount(Number(e));
    await expect(page.getByTestId('signin-auth-notice')).toHaveCount(Number(n));
  };
  const next = page.getByRole('button', { name: 'Next page' });
  const other = page.getByText('Second page', { exact: true });
  try {
    await page.goto(start.href, { waitUntil: 'domcontentloaded', timeout: 60000 });
    await expect(next).toBeVisible();
    await expect(page).toHaveURL(clean);
    await check(error, notice);
    const current = () => page.evaluate(() => history.state?.current ?? '');
    const initialState = await current();
    await next.click();
    await expect(other).toBeVisible();
    await page.goBack();
    await expect(other).toHaveCount(0);
    await expect(page).toHaveURL(clean);
    await check(error && variant === 'baseline', notice && variant === 'baseline');
    const afterBack = await current();
    await page.goForward();
    await expect(other).toBeVisible();
    await expect(page).toHaveURL(origin + base + 'signup');
    await page.goBack();
    await expect(other).toHaveCount(0);
    await expect(page).toHaveURL(clean);
    await check(false, false);
    await page.reload({ waitUntil: 'domcontentloaded' });
    await expect(next).toBeVisible();
    await check(false, false);
    for (const state of [initialState, afterBack]) {
      assert.equal(state.includes('auth_'), variant === 'baseline');
      assert.ok(state.includes('keep=') && state.endsWith('#section'));
    }
    assert.deepEqual(errors, []);
    console.log(JSON.stringify({ browser: browser.browserType().name(), scenario, initialState, afterBack }));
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
    for (const scenario of ['error', 'notice', 'both']) await observe(browser, scenario);
  } finally {
    await browser.close();
  }
}
