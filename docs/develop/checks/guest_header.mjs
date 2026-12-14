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
assert.ok(['baseline', 'D045', 'D048', 'combined'].includes(variant), 'Specify baseline, D045, D048 or combined');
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
      entry: resolve('tasks/develop/checks/guest_header_entry.ts'),
      formats: ['iife'], name: 'GuestHeader',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://guest.invalid';
const html = '<!doctype html><html><head><title>D048</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');
const asset = '<svg viewBox="0 0 90 40" xmlns="http://www.w3.org/2000/svg"><rect width="90" height="40"/></svg>';
const respectOperator = ['D045', 'combined'].includes(variant);
const respectRoute = ['D048', 'combined'].includes(variant);
const both = ['/signup', '/signin'];
async function scenario(browser, width, suffix) {
  const page = await browser.newPage({ serviceWorkers: 'block', viewport: { width, height: 840 } });
  const errors = [];
  page.on('pageerror', e => errors.push(e.message));
  page.on('console', msg => {
    if (msg.type() === 'error' && !msg.text().startsWith('D048 offline fixture')) errors.push(msg.text());
  });
  const bare = suffix === '?bare';
  const home = suffix === '?different' ? ['/signup'] : both;
  const receipt = bare || respectRoute ? [] : both;
  let checks = 0;
  try {
    await page.route('**/*', route => {
      const url = new URL(route.request().url());
      if (url.origin === origin) {
        if (url.pathname === '/probe.js') return route.fulfill({ contentType: 'text/javascript', body: entry.code });
        if (url.pathname === '/probe.css') return route.fulfill({ contentType: 'text/css', body: css });
        if (url.pathname === '/tenant.svg') return route.fulfill({ contentType: 'image/svg+xml', body: asset });
        if (/^\/dist\/assets\/[\w.-]+\.woff2$/.test(url.pathname)) {
          return route.fulfill({ path: join(dist, url.pathname.slice(6)), contentType: 'font/woff2' });
        }
        if (route.request().isNavigationRequest()) return route.fulfill({ contentType: 'text/html', body: html });
      }
      errors.push('Unexpected resource ' + url.pathname);
      return route.abort();
    });
    await page.goto(origin + '/receipt/first' + suffix, { waitUntil: 'load', timeout: 60000 });
    await page.waitForFunction(() => !!window.headerProbe, undefined, { timeout: 8000 });
    const go = path => page.evaluate(p => window.headerProbe.go(p), path);
    const override = value => page.evaluate(v => window.headerProbe.route(v), value);
    const install = value => page.evaluate(v => window.headerProbe.install(v), value);
    async function check(path, masthead, routeNav, expected) {
      const info = await page.evaluate(() => {
        const { displayMasthead, displayNavigation, displayPoweredBy } = window.headerProbe.props();
        return {
          path: location.pathname + location.search,
          masthead: displayMasthead, routeNav: displayNavigation, powered: displayPoweredBy,
          links: Array.from(document.querySelectorAll('header nav a'), a => a.getAttribute('href')),
          navs: document.querySelectorAll('header nav').length,
          images: document.querySelectorAll('header img').length,
        };
      });
      assert.deepEqual(info, {
        path, masthead, routeNav, powered: path !== '/receipt/first?ts=2' && path !== '/receipt/third',
        links: expected, navs: Number(expected.length > 0), images: Number(masthead),
      });
      // This checks the original route metadata even when a probe overrides the prop.
      for (const href of expected) {
        const link = page.locator('header nav a[href="' + href + '"]');
        await expect(link).toBeVisible();
        await expect(link).toBeInViewport();
      }
      if (masthead) {
        const img = page.locator('header a[href="/"] img[src="/tenant.svg"]');
        await expect(img).toBeVisible();
        await expect(img).toBeInViewport();
        await expect.poll(() => img.evaluate(el => el.complete && el.naturalWidth > 0)).toBe(true);
      }
      checks++;
    }
    const entryPath = '/receipt/first' + suffix;
    await check(entryPath, !bare, false, receipt);
    if (!bare) {
      await install(false);
      await check(entryPath, true, false, respectOperator ? [] : receipt);
      await install(true);
      await check(entryPath, true, false, receipt);
      await override(true);
      await check(entryPath, true, false, both);
      await install(false);
      await check(entryPath, true, false, respectOperator ? [] : both);
      await install(true);
      await check(entryPath, true, false, both);
      await page.evaluate(() => window.headerProbe.links(false, true));
      await check(entryPath, true, false, ['/signin']);
      await page.evaluate(() => window.headerProbe.links(true, false));
      await check(entryPath, true, false, ['/signup']);
      await page.evaluate(() => window.headerProbe.links(false, false));
      await check(entryPath, true, false, []);
      await page.evaluate(() => window.headerProbe.links(true, true));
      await override(undefined);
      await check(entryPath, true, false, receipt);
    }
    await go('/receipt/first?ts=2');
    await check('/receipt/first?ts=2', false, false, []);
    await go('/');
    await check('/', false, true, home);
    await install(false);
    await check('/', false, true, respectOperator ? [] : home);
    await install(true);
    await check('/', false, true, home);
    await go('/receipt/first/burn');
    await check('/receipt/first/burn', !bare, false, receipt);
    await go('/receipt/second/burn');
    await check('/receipt/second/burn', false, false, []);
    await go('/receipt/second');
    await check('/receipt/second', !bare, false, receipt);
    await go('/receipt/third');
    await check('/receipt/third', false, false, []);
    assert.deepEqual(errors, []);
    console.log([variant, browser.browserType().name(), width, suffix || 'logo',
      'receipt/burn=' + receipt.length, 'home=' + home.length, 'checks=' + checks].join(' '));
  } catch (error) {
    console.error('Browser errors', errors.map(text => text.slice(0, 160)));
    throw error;
  } finally {
    await page.close();
  }
}
for (const engine of [chromium, webkit]) {
  const browser = await engine.launch();
  try {
    for (const width of [1280, 390]) {
      for (const suffix of ['', '?bare', '?different']) await scenario(browser, width, suffix);
    }
  } finally {
    await browser.close();
  }
}
