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
assert.ok(['baseline', 'prior', 'candidate', 'combined'].includes(variant), 'Specify baseline, prior, candidate or combined');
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
      entry: resolve('tasks/develop/checks/footer_language_entry.ts'),
      formats: ['iife'], name: 'PrivacySheetProbe',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://footer.invalid';
const html = '<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>D074</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');

async function measurement(menu) {
  return menu.evaluate(node => {
    const box = node.getBoundingClientRect();
    const anchor = node.parentElement.querySelector('[data-testid="language-toggle"]').getBoundingClientRect();
    const item = node.querySelector('[role="menuitem"]');
    const slot = item.getBoundingClientRect();
    const text = item.querySelector('[title]');
    const label = document.createRange();
    label.selectNodeContents(text);
    const labelLeft = label.getBoundingClientRect().left;
    const hit = document.elementFromPoint(slot.left + slot.width / 2, slot.top + slot.height / 2);
    return {
      start: box.left, end: box.right, width: box.width, top: box.top, bottom: box.bottom,
      openerLeft: anchor.left, openerRight: anchor.right, openerTop: anchor.top,
      itemHit: !!hit && item.contains(hit), labelLeft, viewport: document.documentElement.clientWidth,
      documentWidth: document.documentElement.scrollWidth,
    };
  });
}

const surfaces = ['/transactional', '/management', '/branded', '/secret-controls', '/settings'];
const widths = [320, 375, 640, 768, 1100];
const configModes = ['', 'regions=1', 'contact=1', 'regions=1&contact=1'];
const inViewport = box => box.start >= 0 && box.end <= box.viewport + 0.5;
for (const engine of [chromium, webkit]) {
  const browser = await engine.launch();
  try {
    const page = await browser.newPage({ serviceWorkers: 'block', reducedMotion: 'reduce', viewport: { width: 320, height: 900 } });
    const unexpected = [];
    page.on('pageerror', error => unexpected.push(error.message));
    await page.route('**/*', async route => {
      const url = new URL(route.request().url());
      if (url.origin === origin) {
        if (surfaces.includes(url.pathname)) return route.fulfill({ contentType: 'text/html', body: html });
        if (url.pathname === '/probe.js') return route.fulfill({ contentType: 'text/javascript', body: entry.code });
        if (url.pathname === '/probe.css') return route.fulfill({ contentType: 'text/css', body: css });
        if (/^\/dist\/assets\/[\w.-]+\.woff2$/.test(url.pathname)) {
          return route.fulfill({ path: join(dist, url.pathname.slice(6)), contentType: 'font/woff2' });
        }
      }
      unexpected.push('Unexpected resource ' + url.pathname);
      return route.abort();
    });
    for (const surface of surfaces) {
      const configs = ['/transactional', '/management', '/branded'].includes(surface) ? configModes : [''];
      for (const config of configs) {
        await page.setViewportSize({ width: 320, height: 900 });
        await page.goto(origin + surface + (config ? '?' + config : ''));
        await page.waitForFunction(() => window.d074Ready);
        await page.evaluate(() => document.fonts.ready);
        const footer = page.locator('footer');
        const trigger = footer.getByTestId('language-toggle');
        const menu = footer.getByRole('menu');
        await expect(trigger).toHaveAttribute('aria-expanded', 'false');
        if (['/transactional', '/management', '/branded'].includes(surface)) {
          await expect(footer.locator('#jurisdiction-button')).toHaveCount(config.includes('regions') ? 1 : 0);
          await expect(footer.getByTestId('contact-link')).toHaveCount(config.includes('contact') ? 1 : 0);
        }

        await trigger.focus();
        await page.keyboard.press('Enter');
        await expect(menu.getByRole('menuitem')).toHaveCount(5);
        await expect(trigger).toHaveAttribute('aria-expanded', 'true');
        const observations = [];
        for (const width of widths) {
          await page.setViewportSize({ width, height: 900 });
          await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
          observations.push({ width, ...await measurement(menu) });
        }
        await page.setViewportSize({ width: 320, height: 900 });
        await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
        const resizedBack = await measurement(menu);
        assert.ok(Math.abs(resizedBack.start - observations[0].start) <= 0.5);
        let reflow = null;
        if (surface === '/transactional' && !config) {
          await page.evaluate(() => window.d074ShowContact());
          await expect(footer.getByTestId('contact-link')).toBeVisible();
          await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
          reflow = await measurement(menu);
          assert.ok(reflow.openerRight < resizedBack.openerRight);
          if (variant === 'candidate') assert.ok(inViewport(reflow));
        }
        await page.keyboard.press('Tab');
        await expect(menu.getByRole('menuitem').first()).toBeFocused();
        await page.keyboard.press('Escape');
        await expect(menu).toHaveCount(0);
        await expect(trigger).toHaveAttribute('aria-expanded', 'false');

        await trigger.click();
        await expect(menu).toBeVisible();
        await page.locator('#outside-control').click();
        await expect(menu).toHaveCount(0);
        assert.deepEqual(await page.evaluate(() => window.d074Errors), []);
        assert.deepEqual(unexpected, []);
        console.log(JSON.stringify({ variant, engine: engine.name(), surface, config, observations, resizedBack, reflow }));
        if (variant === 'candidate') {
          for (const box of observations) {
            assert.ok(inViewport(box) && box.itemHit && box.labelLeft >= 0, JSON.stringify({ surface, config, ...box }));
            assert.ok(Math.abs(box.width - 224) <= 0.5);
            if (box.width && box.viewport >= 768) assert.ok(Math.abs(box.end - box.openerRight) <= 0.5);
          }
        }
      }
    }
    await page.goto(origin + '/transactional?locale-off=1');
    await page.waitForFunction(() => window.d074Ready);
    await expect(page.locator('footer').getByTestId('language-toggle')).toHaveCount(0);
    await page.goto(origin + '/transactional');
    await page.waitForFunction(() => window.d074Ready);
    const trigger = page.locator('footer').getByTestId('language-toggle');
    await trigger.focus();
    await page.keyboard.press('Enter');
    await page.keyboard.press('Tab');
    await expect(page.getByRole('menuitem').first()).toBeFocused();
    await page.keyboard.press('ArrowDown');
    const arrowErrors = await page.evaluate(() => window.d074Errors);
    console.log(JSON.stringify({ variant, engine: engine.name(), arrowErrors, related: true }));
    await page.close();
  } finally {
    await browser.close();
  }
}
