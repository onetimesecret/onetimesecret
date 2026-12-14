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
      entry: resolve('tasks/develop/checks/masthead_link_entry.ts'),
      formats: ['iife'], name: 'MastheadLink',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://logo.invalid';
const html = '<!doctype html><html><head><title>D058</title><link rel="stylesheet" href="/probe.css"></head><body style="padding:24px"><div id="app"></div><script src="/probe.js"></script></body></html>';

const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');

const cases = [
  { id: 'single-404', light: '/light-bad.svg' },
  { id: 'dual-404', light: '/light-bad.svg', dark: '/dark-bad.svg' },
  { id: 'working', light: '/light.svg' },
  { id: 'wordmark', light: '/light-bad.svg', name: true },
  { id: 'paired-dark', light: '/light-bad.svg', dark: '/dark.svg' },
  { id: 'blank-alt', light: '/light-bad.svg', alt: ' \u00a0 ', width: 320 },
  { id: 'long-alt', light: '/light-bad.svg', alt: 'North'.repeat(20), width: 320 },
  { id: 'wide-image', light: '/light-wide.svg', width: 320 },
];
const asset = '<svg xmlns="http://www.w3.org/2000/svg" width="180" height="80"><rect width="180" height="80" fill="#123456"/></svg>';

async function focusPixels(page, unfocused, focused) {
  return page.evaluate(async ([before, after]) => {
    async function pixels(data) {
      const image = new Image();
      image.src = 'data:image/png;base64,' + data;
      await image.decode();
      const canvas = new OffscreenCanvas(image.width, image.height);
      const context = canvas.getContext('2d');
      context.drawImage(image, 0, 0);
      return context.getImageData(0, 0, image.width, image.height);
    }
    const [a, b] = await Promise.all([pixels(before), pixels(after)]);
    let count = 0;
    let minX = a.width;
    let minY = a.height;
    let maxX = 0;
    let maxY = 0;
    for (let i = 0; i < a.data.length; i += 4) {
      if (a.data[i] === b.data[i] && a.data[i + 1] === b.data[i + 1] &&
          a.data[i + 2] === b.data[i + 2] && a.data[i + 3] === b.data[i + 3]) continue;
      const x = (i / 4) % a.width;
      const y = Math.floor(i / 4 / a.width);
      count++;
      minX = Math.min(minX, x);
      minY = Math.min(minY, y);
      maxX = Math.max(maxX, x);
      maxY = Math.max(maxY, y);
    }
    return { count, width: count ? maxX - minX + 1 : 0, height: count ? maxY - minY + 1 : 0 };
  }, [unfocused.toString('base64'), focused.toString('base64')]);
}

async function scenario(browser, test, darkTheme) {
  const page = await browser.newPage({
    serviceWorkers: 'block', colorScheme: 'light', viewport: { width: test.width ?? 800, height: 500 },
  });
  const query = new URLSearchParams({ light: test.light });
  if (test.dark) query.set('dark', test.dark);
  if (test.name) query.set('name', '1');
  if (test.alt) query.set('alt', test.alt);
  const label = [variant, browser.browserType().name(), test.id, darkTheme ? 'dark' : 'light'].join(' ');
  const errors = [];
  const responses = [];
  const pendingDark = test.id === 'paired-dark' && variant === 'combined' && darkTheme;
  let releaseDark;
  const darkResponse = new Promise(resolve => { releaseDark = resolve; });
  page.on('pageerror', error => errors.push(error.message));
  try {
    await page.route('**/*', async route => {
      const url = new URL(route.request().url());
      if (url.origin === origin) {
        if (url.pathname === '/sample') {
          return route.fulfill({ contentType: 'text/html', body: html.replace('<html>', darkTheme ? '<html class="dark">' : '<html>') });
        }
        if (url.pathname === '/probe.js') return route.fulfill({ contentType: 'text/javascript', body: entry.code });
        if (url.pathname === '/probe.css') return route.fulfill({ contentType: 'text/css', body: css });
        if (/^\/dist\/assets\/[\w.-]+\.woff2$/.test(url.pathname)) {
          return route.fulfill({ path: join(dist, url.pathname.slice(6)), contentType: 'font/woff2' });
        }
        if (/^\/(light|dark)(-bad|-new|-wide)?\.svg$/.test(url.pathname)) {
          if (pendingDark && url.pathname === test.dark) await darkResponse;
          const status = url.pathname.endsWith('-bad.svg') ? 404 : 200;
          responses.push([url.pathname, status]);
          const svg = url.pathname.endsWith('-wide.svg') ? asset.replaceAll('180', '1200') : asset;
          return route.fulfill({ status, contentType: 'image/svg+xml', body: status === 200 ? svg : '' });
        }
      }
      errors.push('Unexpected resource ' + url.pathname);
      return route.abort();
    });
    await page.goto(origin + '/sample?' + query, { waitUntil: pendingDark ? 'domcontentloaded' : 'load' });
    await page.waitForFunction(() => typeof window.setLogos === 'function');
    const link = page.getByTestId('header-logo-link');
    const images = link.locator('img:visible');
    if (pendingDark) {
      await expect.poll(() => link.innerText()).toBe('North emblem');
      await expect(link).toHaveAccessibleName('North emblem');
      await expect(images).toHaveCount(0);
      releaseDark();
      await page.waitForLoadState('load');
    }
    await page.evaluate(() => document.fonts.ready);
    const healthyLight = test.id === 'working' || test.id === 'wide-image';
    const imageExpected = healthyLight || (test.id === 'paired-dark' && variant === 'combined' && darkTheme);
    await expect(images).toHaveCount(imageExpected ? 1 : 0);
    if (imageExpected) await expect.poll(() => images.evaluate(img => img.complete && img.naturalWidth > 0)).toBe(true);
    const name = test.id === 'blank-alt' ? (variant === 'baseline' ? '' : 'Open link') : test.alt ?? 'North emblem';
    const visibleText = test.name ? 'North Studio' : (!imageExpected && variant !== 'baseline' ? name : '');
    await expect(link).toHaveAccessibleName(name);
    await expect(link).toHaveAttribute('href', '/welcome');
    assert.equal(await link.innerText(), visibleText);
    assert.ok(responses.some(([path, status]) => path === test.light && status === (healthyLight ? 200 : 404)));
    if (test.dark) assert.ok(responses.some(([path, status]) => path === test.dark && status === (test.id === 'paired-dark' ? 200 : 404)));

    const geometry = await link.evaluate(el => {
      const { x, y, width, height } = el.getBoundingClientRect();
      return { x, y, width, height };
    });
    if (imageExpected || visibleText) assert.ok(geometry.width > 0 && geometry.height > 0, label);
    else assert.deepEqual([geometry.width, geometry.height], [0, 0], label);
    const viewport = await page.evaluate(() => ({
      width: document.documentElement.clientWidth, scrollWidth: document.documentElement.scrollWidth,
    }));
    if (test.id === 'long-alt') assert.equal(viewport.scrollWidth, viewport.width, label);

    const clip = {
      x: Math.max(0, Math.floor(geometry.x - 5)), y: Math.max(0, Math.floor(geometry.y - 5)),
      width: Math.min(viewport.width - Math.max(0, Math.floor(geometry.x - 5)), Math.ceil(geometry.width + 12)),
      height: Math.ceil(geometry.height + 12),
    };
    const unfocused = await page.screenshot({ clip, animations: 'disabled' });
    await page.locator('#before').focus();
    await page.keyboard.press('Tab');
    const active = await page.evaluate(() => document.activeElement?.getAttribute('data-testid') || document.activeElement?.id);
    const tabReached = active === 'header-logo-link';
    if (browser.browserType().name() === 'chromium') assert.ok(tabReached, label);
    if (!tabReached) await link.focus();
    await expect(link).toBeFocused();
    const focusStyle = await link.evaluate(el => {
      const style = getComputedStyle(el);
      return { matches: el.matches(':focus-visible'), style: style.outlineStyle, width: style.outlineWidth };
    });
    const focused = await page.screenshot({ clip, animations: 'disabled' });
    const focus = await focusPixels(page, unfocused, focused);
    if (tabReached && focusStyle.matches && geometry.width && geometry.height) assert.ok(focus.count > 0, label);

    await link.evaluate(el => {
      window.originalLink = el;
      el.addEventListener('click', event => {
        event.preventDefault();
        window.activatedHref = el.getAttribute('href');
      }, { once: true });
    });
    await page.keyboard.press('Enter');
    assert.equal(await page.evaluate(() => window.activatedHref), '/welcome');
    if (!test.name && !healthyLight) {
      await page.evaluate(() => window.setLogos('/light-new.svg', null));
      await expect(images).toHaveCount(1);
      await expect.poll(() => images.evaluate(img => img.complete && img.naturalWidth > 0)).toBe(true);
      assert.equal(await link.innerText(), '');
      assert.ok(await link.evaluate(el => el === window.originalLink));
      await expect(link).toBeFocused();
    }
    assert.deepEqual(errors, []);
    console.log(label, JSON.stringify({
      ...geometry, viewport, name, href: '/welcome', visibleText, tabReached, active, focusStyle, focus, responses,
      pendingDark,
    }));
  } finally {
    releaseDark();
    await page.close();
  }
}

for (const engine of [chromium, webkit]) {
  const browser = await engine.launch();
  try {
    for (const test of cases) {
      for (const darkTheme of [false, true]) await scenario(browser, test, darkTheme);
    }
  } finally {
    await browser.close();
  }
}
