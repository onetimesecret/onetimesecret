// Run from a test checkout with the repository's Playwright browsers installed.
import assert from 'node:assert/strict';
import { isDeepStrictEqual } from 'node:util';
import { existsSync, readFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import vue from '@vitejs/plugin-vue';
import { build } from 'vite';
import { chromium, webkit } from 'playwright';
import { expect } from '@playwright/test';

assert.ok(existsSync('.test-mode'), 'Use a test checkout');
const variant = process.argv[2];
assert.ok(['baseline', 'candidate'].includes(variant), 'Specify baseline or candidate');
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
const html = '<!doctype html><html><head><title>D056</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');
const asset = '<svg viewBox="0 0 90 40" xmlns="http://www.w3.org/2000/svg"><rect width="90" height="40"/></svg>';

async function openPage(browser, width) {
  const page = await browser.newPage({ serviceWorkers: 'block', viewport: { width, height: 840 } });
  const errors = [];
  page.on('pageerror', e => errors.push(e.message));
  page.on('console', msg => {
    if (msg.type() === 'error' && !msg.text().startsWith('D048 offline fixture')) errors.push(msg.text());
  });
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
  return { page, errors };
}
async function fresh(page, path) {
  await page.goto(origin + path, { waitUntil: 'load', timeout: 60000 });
  await page.waitForFunction(() => !!window.headerProbe, undefined, { timeout: 12000 });
}
const go = (page, location) => page.evaluate(target => window.headerProbe.go(target), location);
async function measure(page) {
  const image = page.locator('header img');
  if (await image.count()) {
    await expect(image).toBeVisible();
    await expect.poll(() => image.evaluate(el => el.complete && el.naturalWidth > 0)).toBe(true);
  }
  await page.evaluate(async () => {
    await document.fonts.ready;
    await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
  });
  const footer = page.locator('footer');
  await footer.scrollIntoViewIfNeeded();
  await expect(footer).toBeInViewport();
  const credit = footer.locator('span[title] > a[target="_blank"]');
  if (await credit.count()) {
    await expect(credit).toBeVisible();
    await expect(credit).toBeInViewport();
  }
  const metrics = await page.evaluate(() => {
    const $ = sel => document.querySelector(sel);
    const { displayMasthead, displayNavigation, displayPoweredBy } = window.headerProbe.props();
    const header = $('header');
    const bar = $('footer > div > div');
    const anchor = $('footer span[title] > a[target="_blank"]');
    return {
      url: location.pathname + location.search + location.hash,
      masthead: displayMasthead, nav: displayNavigation, powered: displayPoweredBy,
      logo: $('header img')?.getAttribute('src') ?? null,
      shortcuts: Array.from(document.querySelectorAll('header nav a'), el => el.getAttribute('href')),
      height: header ? Math.round(header.getBoundingClientRect().height) : null,
      top: getComputedStyle($('main')).paddingTop,
      y: Math.round($('main p').getBoundingClientRect().top + window.scrollY),
      link: anchor ? [anchor.textContent.trim(), anchor.getAttribute('href')] : null,
      align: getComputedStyle(bar).justifyContent,
    };
  });
  await page.evaluate(() => window.scrollTo(0, 0));
  return metrics;
}

async function scenario(browser, width, mode) {
  const { page, errors } = await openPage(browser, width);
  const bare = mode === 'bare';
  const noHeader = mode === 'noHeader';
  const engine = browser.browserType().name();
  const tag = [variant, engine, width, mode].join(' ');
  let differences = 0;
  let logos = 0;
  let padding = 0;
  let credits = 0;
  let count = 0;
  try {
    await page.addInitScript(config => { window.receiptFixture = config; }, { bare, noHeader });
    await fresh(page, '/receipt/first');
    const initial = await measure(page);
    assert.equal(initial.masthead, !bare);
    assert.equal(initial.nav, false);
    assert.equal(initial.powered, true);
    assert.equal(initial.logo, !bare && !noHeader ? '/tenant.svg' : null);
    assert.deepEqual(initial.shortcuts, initial.logo ? ['/signup', '/signin'] : []);
    assert.equal(initial.top, bare ? '64px' : '32px');
    assert.ok(initial.link?.[0] && initial.link[1]);
    assert.equal(initial.align, 'space-between');
    assert.ok(noHeader ? initial.height === null : bare ? initial.height === 0 : initial.height > 0);
    assert.equal(initial.y, (initial.height ?? 0) + parseInt(initial.top, 10));

    const named = id => ({
      name: 'Receipt link', params: { receiptIdentifier: id }, query: { ts: '1700000000000' },
    });
    const ts = '?ts=1700000000000';
    const steps = [
      [named('first'), '/receipt/first' + ts, 'receipt'],
      ['/receipt/second' + ts, '/receipt/second' + ts, 'receipt'],
      ['/receipt/second' + ts + '#info', '/receipt/second' + ts + '#info', 'receipt'],
      ['/receipt/second/burn', '/receipt/second/burn', 'switch'],
      ['/receipt/third/burn', '/receipt/third/burn', 'burn'],
      ['/receipt/third/burn?view=1', '/receipt/third/burn?view=1', 'burn'],
      ['/receipt/third/burn?view=1#info', '/receipt/third/burn?view=1#info', 'burn'],
      [named('third'), '/receipt/third' + ts, 'switch'],
    ];
    function compare(hot, cold, kind) {
      const url = cold.url;
      assert.deepEqual(cold, { ...initial, url });
      const dropped = variant === 'baseline' && kind !== 'switch';
      const lostFooter = dropped && kind === 'receipt';
      const lostMasthead = dropped && !bare;
      const expected = { ...cold };
      if (lostMasthead) Object.assign(expected, {
        masthead: false, height: noHeader ? null : 0, logo: null, shortcuts: [], top: '64px', y: 64,
      });
      if (lostFooter) Object.assign(expected, { powered: false, link: null, align: 'center' });
      assert.deepEqual(hot, expected, tag + ' ' + url + ' ' + JSON.stringify(hot));
      if (!isDeepStrictEqual(hot, cold)) differences++;
      if (cold.logo && !hot.logo) logos++;
      if (cold.link && !hot.link) credits++;
      if (cold.top !== hot.top) padding++;
      if (count === 0 && engine === 'chromium' && width === 1280) {
        console.log(mode, 'named push vs reload', hot.y, cold.y, hot.align, cold.align, cold.link[0]);
      }
      count++;
    }
    async function reload(url) {
      await page.evaluate(() => { window.beforeReload = true; });
      await page.reload({ waitUntil: 'load', timeout: 60000 });
      await page.waitForFunction(() => !!window.headerProbe && !window.beforeReload, undefined, { timeout: 12000 });
      const cold = await measure(page);
      assert.equal(cold.url, url);
      return cold;
    }
    let lastFresh;
    for (const [target, url, kind] of steps) {
      await go(page, target);
      const hot = await measure(page);
      assert.equal(hot.url, url);
      lastFresh = await reload(url);
      compare(hot, lastFresh, kind);
    }
    // Compare Back with the preceding fresh page, Forward with a new reload.
    // Keep both history entries in the same document.
    const next = '/receipt/third?ts=1700000000001';
    await go(page, next);
    await page.evaluate(() => { window.sameDocument = true; });
    async function travel(delta, url) {
      await page.evaluate(n => history.go(n), delta);
      await page.waitForFunction(path => window.headerProbe?.current() === path, url, { timeout: 8000 });
      assert.equal(await page.evaluate(() => window.sameDocument), true);
      return measure(page);
    }
    compare(await travel(-1, lastFresh.url), lastFresh, 'receipt');
    compare(await travel(1, next), await reload(next), 'receipt');
    assert.deepEqual(errors, []);
    console.log(tag, 'comparisons=' + count, 'different=' + differences, 'logos=' + logos,
      'credits=' + credits, 'padding=' + padding);
  } catch (error) {
    console.error(tag, errors.map(text => text.slice(0, 140)));
    throw error;
  } finally {
    await page.close();
  }
}

for (const engine of [chromium, webkit]) {
  const browser = await engine.launch();
  try {
    for (const width of [1280, 390]) {
      for (const mode of ['logo', 'bare', 'noHeader']) await scenario(browser, width, mode);
    }
  } finally { await browser.close(); }
}
