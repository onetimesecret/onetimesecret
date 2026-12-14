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
assert.ok(['baseline', 'D051'].includes(variant), 'Specify baseline or D051');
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
      entry: resolve('tasks/develop/checks/hero_failure_entry.ts'),
      formats: ['iife'], name: 'HeroFailure',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://hero.invalid';
const html = '<!doctype html><html><head><title>D051</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');
const asset = '<svg viewBox="0 0 90 40" xmlns="http://www.w3.org/2000/svg"><rect width="90" height="40"/></svg>';
const kinds = ['working', 'initial', 'light', 'title', 'pair', 'dark', 'bare', 'absent', 'other'];

async function check(browser, kind) {
  const page = await browser.newPage({ serviceWorkers: 'block' });
  const errors = [];
  const failures = new Set();
  const loaded = async image => {
    await expect.poll(() => image.evaluate(img => img.complete && img.naturalWidth > 0)).toBe(true);
  };
  page.on('pageerror', error => errors.push(error.message));
  const broken = !['working', 'absent', 'dark'].includes(kind);
  const linked = !['bare', 'absent'].includes(kind);
  try {
    await page.route('**/*', route => {
      const url = new URL(route.request().url());
      if (url.origin !== origin) return route.abort();
      if (url.pathname === '/show') return route.fulfill({ contentType: 'text/html', body: html });
      if (url.pathname === '/probe.js') return route.fulfill({ contentType: 'text/javascript', body: entry.code });
      if (url.pathname === '/probe.css') return route.fulfill({ contentType: 'text/css', body: css });
      if (['/light.svg', '/dark.svg', '/missing.svg', '/new.svg'].includes(url.pathname)) {
        const fail = url.pathname === '/missing.svg' || (kind === 'dark' && url.pathname === '/dark.svg');
        if (fail) failures.add(url.pathname);
        return route.fulfill({ status: fail ? 404 : 200, contentType: 'image/svg+xml', body: fail ? '' : asset });
      }
      return route.abort();
    });
    await page.goto(origin + '/show?case=' + kind, { waitUntil: 'load', timeout: 60000 });
    const link = page.locator('main a');
    const images = page.locator('main img');
    const first = page.locator('#before');
    await expect(first).toBeVisible();
    await expect(link).toHaveCount(linked ? 1 : 0);
    if (kind === 'dark') await expect.poll(() => failures.has('/dark.svg')).toBe(true);
    const initialFailure = kind === 'initial';
    await expect(images).toHaveCount(kind === 'absent' || initialFailure ? 0 : kind === 'pair' ? 2 : 1);
    if (kind !== 'absent' && !initialFailure) {
      await loaded(images.first());
      await expect(images.first()).toBeVisible();
    }
    if (kind === 'pair' || kind === 'dark') {
      await page.evaluate(() => document.documentElement.classList.add('dark'));
      if (kind === 'pair') {
        await loaded(images.last());
        await expect(images.last()).toBeVisible();
        await expect(images.first()).toBeHidden();
      }
    }
    if (linked && !initialFailure) {
      await expect(link).toHaveAccessibleName('Acme Corp');
      await link.focus();
      await expect(link).toBeFocused();
      await link.evaluate(el => { window.originalLink = el; });
    }
    if (broken) {
      if (!initialFailure) await page.evaluate(() => window.setLogo('/missing.svg'));
      await expect.poll(() => failures.has('/missing.svg')).toBe(true);
      await expect(images).toHaveCount(0);
      if (linked && !initialFailure) {
        await expect(link).toBeFocused();
        assert.ok(await link.evaluate(el => el === window.originalLink));
      }
    }
    if (kind === 'dark') {
      await expect(images.first()).not.toHaveClass(/dark:hidden/);
      await expect(images.first()).toHaveAttribute('src', '/light.svg');
    }
    if (kind === 'title' || kind === 'bare') {
      await expect(page.locator('h1')).toHaveText('Workspace');
      await expect(page.locator('p')).toHaveText('Share');
    }
    await first.focus();
    await page.keyboard.press('Tab');
    const tab = await page.evaluate(() => {
      const el = document.activeElement;
      return el.id || el.localName;
    });
    if (browser.browserType().name() === 'chromium') assert.equal(tab, linked ? 'a' : 'after');
    let size;
    if (linked) {
      const expected = !broken ? 'Acme Corp' : variant === 'baseline' ? '' : kind === 'other' ? 'Open link' : 'Return home';
      await expect(link).toHaveAccessibleName(expected);
      const box = await link.boundingBox();
      size = box && [Math.round(box.width), Math.round(box.height)];
      if (broken && variant === 'baseline') {
        assert.equal(await link.innerText(), '');
        assert.equal(box?.width ?? 0, 0);
      } else {
        await expect(link).toBeVisible();
        if (broken) await expect(link).toHaveText(expected);
      }
      await link.focus();
      await page.keyboard.press('Enter');
      await expect(page).toHaveURL(origin + (kind === 'other' ? '/team' : '/'));
    } else {
      await expect(link).toHaveCount(0);
      await expect(page.locator('main')).not.toContainText('Return home');
    }
    if (broken) {
      await page.evaluate(() => window.setLogo('/new.svg'));
      await expect(images.first()).toHaveAttribute('src', '/new.svg');
      await loaded(images.first());
      await page.evaluate(() => document.documentElement.classList.remove('dark'));
      await expect(images.first()).toBeVisible();
      if (linked) {
        await expect(link).toHaveAccessibleName('Acme Corp');
        await expect(link).toHaveText('');
      }
    }
    assert.deepEqual(errors, []);
    console.log(JSON.stringify({ browser: browser.browserType().name(), kind, tab, size }));
  } finally {
    await page.close();
  }
}

for (const engine of [chromium, webkit]) {
  const browser = await engine.launch();
  try {
    for (const kind of kinds) await check(browser, kind);
  } finally {
    await browser.close();
  }
}
