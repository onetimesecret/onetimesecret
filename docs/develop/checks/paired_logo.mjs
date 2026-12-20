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
      entry: resolve('tasks/develop/checks/paired_logo_entry.ts'),
      formats: ['iife'], name: 'PairedLogo',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://logo.invalid';
const html = '<!doctype html><html class="dark"><head><title>D054</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');
const views = ['mast', 'mast-name', 'minimal', 'v1', 'tenant-minimal', 'tenant-v1', 'hero', 'closed'];
const swap = (page, light, dark) => page.evaluate(([l, d]) => window.setLogos(l, d), [light, dark]);
const theme = (page, enabled) => page.evaluate(dark => document.documentElement.classList.toggle('dark', dark), enabled);
const asset = dark => '<svg xmlns="http://www.w3.org/2000/svg" width="180" height="80"><rect width="180" height="80" fill="' + (dark ? '#fbbf24' : '#123456') + '"/></svg>';

async function scenario(browser, view, kind) {
  const detached = kind.startsWith('late-');
  const early = kind === 'early' || detached;
  const page = await browser.newPage({ serviceWorkers: 'block', colorScheme: 'light', viewport: { width: 1280, height: 850 } });
  const errors = [];
  const failed = new Set();
  const requested = new Set();
  let release, releaseNew;
  const nextGate = new Promise(resolve => { releaseNew = resolve; });
  let slow = false;
  const gate = new Promise(resolve => { release = resolve; });
  page.on('pageerror', error => errors.push(error.message));
  page.on('console', msg => {
    if (msg.type() === 'error' && !msg.text().includes('404')) errors.push(msg.text().slice(0, 160));
  });
  try {
    await page.route('**/*', async route => {
      const url = new URL(route.request().url());
      if (url.origin === origin) {
        if (url.pathname === '/sample') return route.fulfill({ contentType: 'text/html', body: html });
        if (url.pathname === '/probe.js') return route.fulfill({ contentType: 'text/javascript', body: entry.code });
        if (url.pathname === '/probe.css') return route.fulfill({ contentType: 'text/css', body: css });
        if (/^\/dist\/assets\/[\w.-]+\.woff2$/.test(url.pathname)) {
          return route.fulfill({ path: join(dist, url.pathname.slice(6)), contentType: 'font/woff2' });
        }
        if (/^\/(light|dark)(-bad|-new)?\.svg$/.test(url.pathname)) {
          requested.add(url.pathname);
          if (early && url.pathname === '/dark.svg') {
            const timeout = setTimeout(() => { slow = true; release(); }, 12000);
            await gate;
            clearTimeout(timeout);
          }
          if (detached && url.pathname === '/dark-new.svg') {
            const timeout = setTimeout(() => { slow = true; releaseNew(); }, 12000);
            await nextGate;
            clearTimeout(timeout);
          }
          const bad = url.pathname.includes('-bad') || (kind === 'late-error' && url.pathname === '/dark.svg');
          if (bad) failed.add(url.pathname);
          return route.fulfill({
            status: bad ? 404 : 200, contentType: 'image/svg+xml',
            body: bad ? '' : asset(url.pathname.startsWith('/dark')),
          });
        }
      }
      errors.push('Unexpected resource ' + url.pathname);
      return route.abort();
    });
    await page.goto(origin + '/sample?view=' + view + (early ? '&early' : ''), {
      waitUntil: early ? 'domcontentloaded' : 'load', timeout: 60000,
    });
    await page.waitForFunction(() => !!window.setLogos, undefined, { timeout: 10000, polling: 50 });
    if (!early) await page.evaluate(() => document.fonts.ready);

    const images = page.locator('main img');
    const light = page.locator('main img:not([data-testid="logo-dark"])');
    const dark = page.locator('main img[data-testid="logo-dark"]');
    const hero = view === 'hero';
    const mast = view.startsWith('mast');
    const named = view === 'mast-name';
    const tenant = view.startsWith('tenant-');
    const disabled = !mast && !hero;
    const link = mast ? page.getByTestId('header-logo-link') : page.locator('main a[href="/"]');
    const alt = hero ? 'Acme Corp' : tenant ? 'Acme Corp logo' : 'North emblem';
    const fallback = page.locator('main > div > div > div:first-child div[aria-hidden="true"]');
    const label = [variant, browser.browserType().name(), view, kind].join(' ');
    if (view === 'closed') {
      await expect(images).toHaveCount(0);
      assert.equal(requested.size, 0);
      assert.deepEqual(errors, []);
      console.log(label, 'no logo');
      return;
    }
    let checks = 0;
    const dimensions = async el => el.evaluate(node => [node.offsetWidth, node.offsetHeight]);
    async function loaded(el) {
      await expect.poll(() => el.evaluate(img => img.complete && img.naturalWidth > 0)).toBe(true);
    }
    async function check(show, recovered = false) {
      const visible = page.locator('main img:visible');
      await expect(visible).toHaveCount(show ? 1 : 0);
      if (show) {
        const img = show === 'dark' ? dark : light;
        await loaded(img);
        await expect(img).toBeVisible();
        await expect(img).toHaveAccessibleName(alt);
        const file = '/' + show + (recovered ? '-new.svg' : '.svg');
        assert.equal(await img.evaluate(el => new URL(el.src).pathname), file);
        const height = hero ? 80 : view.endsWith('v1') ? 96 : 48;
        assert.equal((await dimensions(img))[1], height);
      }
      if (disabled) {
        if (show) await expect(fallback).toBeHidden();
        else {
          await expect(fallback).toBeVisible();
          assert.equal((await dimensions(fallback))[1], view.endsWith('v1') ? 112 : 56);
          if (tenant) await expect(fallback).toHaveText('A');
          else await expect(fallback.locator('svg')).toBeVisible();
        }
      } else {
        const text = hero && !show && variant === 'combined' ? 'Return home' : '';
        await expect(link).toHaveAccessibleName(show || mast ? alt : text);
        await expect(link).toHaveAttribute('href', hero ? '/' : '/welcome');
        if (hero && !show && text) await expect(link).toHaveText(text);
        const [w, h] = await dimensions(link);
        if (show || named || text) assert.ok(w > 0 && h > 0);
        else assert.deepEqual([w, h], [0, 0]);
      }
      checks++;
    }
    async function fail(which, otherBroken = false) {
      const url = '/' + which + '-bad.svg';
      if (disabled) {
        // The dispatcher did not refresh its bound URLs after a store-only change.
        // Replace the image source directly and let the browser fire a real error.
        await (which === 'light' ? light : dark).evaluate((img, src) => { img.src = src; }, url);
      } else {
        const other = which === 'dark' ? 'light' : 'dark';
        const otherUrl = '/' + other + (otherBroken ? '-bad' : '') + '.svg';
        await swap(page, ...(which === 'light' ? [url, otherUrl] : [otherUrl, url]));
      }
      await expect.poll(() => failed.has(url)).toBe(true);
      await expect(which === 'light' ? light : dark).toHaveCount(0);
    }
    if (detached) {
      await expect.poll(() => failed.has('/light-bad.svg')).toBe(true);
      await expect(light).toHaveCount(0);
      await expect.poll(() => requested.has('/dark.svg')).toBe(true);
      await dark.evaluate(img => {
        for (const type of ['load', 'error']) {
          img.addEventListener(type, e => { window.finishedOld = [type, e.target.isConnected]; }, { once: true });
        }
      });
      await swap(page, '/light-bad.svg', null);
      await expect(dark).toHaveCount(0);
      await swap(page, '/light-bad.svg', '/dark-new.svg');
      await expect.poll(() => requested.has('/dark-new.svg')).toBe(true);
      await expect(dark).toBeHidden();
      assert.equal(await dark.evaluate(img => img.naturalWidth), 0);
      release();
      await page.waitForFunction(() => !!window.finishedOld, undefined, { polling: 40, timeout: 5000 });
      const event = await page.evaluate(() => window.finishedOld);
      assert.deepEqual(event, [kind === 'late-error' ? 'error' : 'load', false]);
      await expect(dark).toHaveCount(1);
      await expect(dark).toBeHidden();
      assert.equal(await dark.evaluate(img => img.naturalWidth), 0);
      await check(null);
      assert.ok(!slow);
      releaseNew();
      await check('dark', true);
      await theme(page, false);
      await check(null);
      assert.deepEqual(errors, []);
      console.log(label, 'checks=' + checks);
      return;
    }
    if (!early) {
      await expect(images).toHaveCount(2);
      await loaded(light);
      await loaded(dark);
      await check('dark');
      await theme(page, false);
      await check('light');
      await theme(page, true);
      await dark.evaluate(el => { window.originalDark = el; });
      if (!disabled) {
        await link.focus();
        await expect(link).toBeFocused();
        await link.evaluate(el => { window.originalLink = el; });
      }
    }
    if (kind === 'dark') {
      await fail('dark');
      await check('light');
      await theme(page, false);
      await check('light');
      await theme(page, true);
      await fail('light', true);
      await check(null);
      await theme(page, false);
      await check(null);
    } else {
      if (early) {
        await expect.poll(() => failed.has('/light-bad.svg')).toBe(true);
        await expect(light).toHaveCount(0);
        await expect.poll(() => requested.has('/dark.svg')).toBe(true);
        if (variant !== 'baseline') {
          await expect(dark).toHaveCount(1);
          await expect(dark).toBeHidden();
          assert.equal(await dark.evaluate(img => img.naturalWidth), 0);
        }
        await check(null);
        assert.ok(!slow, 'Light error did not precede the delayed dark response');
        release();
        await page.waitForLoadState('load', { timeout: 12000 });
        await page.evaluate(() => document.fonts.ready);
      } else {
        if (disabled) {
          await swap(page, '/light-new.svg', '/dark.svg');
          await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
          await expect(light).toHaveAttribute('src', '/light.svg');
          assert.ok(!requested.has('/light-new.svg'));
        }
        await fail('light');
      }
      const keep = variant !== 'baseline';
      await check(keep ? 'dark' : null);
      if (keep && !early) assert.ok(await dark.evaluate(el => el === window.originalDark));
      if (!disabled && !early) {
        assert.ok(await link.evaluate(el => el === window.originalLink));
        await expect(link).toBeFocused();
        console.log(label, 'dark box', (await dimensions(link)).join('x'));
      }
      await theme(page, false);
      await check(null);
      await theme(page, true);
      await check(keep ? 'dark' : null);
      if (keep) {
        await fail('dark', true);
        await check(null);
        await theme(page, false);
        await check(null);
      }
    }
    if (!disabled) {
      await swap(page, '/light-new.svg', '/dark-new.svg');
      await theme(page, false);
      await check('light', true);
      await theme(page, true);
      await check('dark', true);
    }
    assert.deepEqual(errors, []);
    console.log(label, 'checks=' + checks);

  } catch (error) {
    console.error(view, errors);
    throw error;
  } finally {
    release();
    releaseNew();
    await page.close();
  }
}
for (const engine of [chromium, webkit]) {
  const browser = await engine.launch();
  try {
    for (const view of views) {
      const kinds = view === 'closed' ? ['control'] : ['light', 'dark', 'early'];
      if (variant !== 'baseline' && ['mast', 'hero'].includes(view)) {
        kinds.push('late-load', 'late-error');
      }
      for (const kind of kinds) await scenario(browser, view, kind);
    }
  } finally { await browser.close(); }
}
