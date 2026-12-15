// Run from a test checkout with the D074 fixture entry and Playwright browsers.
import assert from 'node:assert/strict';
import { existsSync } from 'node:fs';
import { resolve } from 'node:path';
import { expect } from '@playwright/test';
import vue from '@vitejs/plugin-vue';
import { chromium, webkit } from 'playwright';
import { build } from 'vite';

assert.ok(existsSync('.test-mode'), 'Use a test checkout');
const variant = process.argv[2];
assert.ok(['baseline', 'candidate', 'placement', 'combined'].includes(variant));
const bundle = await build({
  configFile: false,
  envFile: false,
  publicDir: false,
  logLevel: 'error',
  plugins: [vue()],
  resolve: {
    alias: { '@': resolve('src'), '@generated': resolve('generated'), '@locales': resolve('locales') },
  },
  define: { __INTLIFY_PROD_DEVTOOLS__: false, __SENTRY_RELEASE__: JSON.stringify('probe') },
  build: {
    write: false,
    minify: false,
    rollupOptions: { output: { intro: 'const process = { env: { NODE_ENV: "production" } };' } },
    lib: { entry: resolve('tasks/develop/checks/footer_language_entry.ts'), formats: ['iife'], name: 'LanguageProbe' },
  },
});
const output = (Array.isArray(bundle) ? bundle[0] : bundle).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://footer.invalid';
const surfaces = ['/transactional', '/management', '/branded', '/secret-controls', '/settings'];
const html = '<!doctype html><title>D099</title><div id="app"></div><script src="/probe.js"></script>';
const fixed = variant === 'candidate' || variant === 'combined';

for (const engine of [chromium, webkit]) {
  const browser = await engine.launch();
  try {
    const page = await browser.newPage({ locale: 'en-US', serviceWorkers: 'block' });
    const errors = [];
    page.on('pageerror', error => errors.push(error.message));
    await page.route('**/*', route => {
      const url = new URL(route.request().url());
      if (url.origin === origin && surfaces.includes(url.pathname)) {
        return route.fulfill({ contentType: 'text/html', body: html });
      }
      if (url.href === origin + '/probe.js') {
        return route.fulfill({ contentType: 'text/javascript', body: entry.code });
      }
      errors.push(url.href);
      return route.abort();
    });
    for (const surface of surfaces) {
      await page.goto(origin + surface);
      await page.waitForFunction(() => window.d074Ready);
      const footer = page.locator('footer');
      const trigger = footer.getByTestId('language-toggle');
      const menu = footer.getByRole('menu');
      const items = menu.getByRole('menuitem');
      await trigger.focus();
      await page.keyboard.press('Enter');
      await expect(items).toHaveCount(5);
      await page.keyboard.press('Tab');
      await expect(items.first()).toBeFocused();
      const names = await items.evaluateAll(nodes => nodes.map(node => node.lang));
      const observed = [];
      for (const key of ['ArrowDown', 'ArrowUp', 'ArrowUp', 'ArrowDown']) {
        await page.keyboard.press(key);
        observed.push(await page.evaluate(() => document.activeElement.lang));
      }
      await page.keyboard.press('Escape');
      await expect(menu).toHaveCount(0);
      await trigger.focus();
      await page.keyboard.press('Space');
      await page.keyboard.press('Tab');
      await expect(items.first()).toBeFocused();
      await page.keyboard.press('ArrowUp');
      observed.push(await page.evaluate(() => document.activeElement.lang));
      await page.keyboard.press('Escape');
      await expect(menu).toHaveCount(0);
      await trigger.click();
      await expect(menu).toBeVisible();
      await page.locator('#outside-control').click();
      await expect(menu).toHaveCount(0);
      const vueErrors = await page.evaluate(() => window.d074Errors);
      console.log(JSON.stringify({ variant, browser: engine.name(), surface, names, observed, vueErrors }));
      assert.deepEqual(observed, fixed
        ? [names[1], names[0], names.at(-1), names[0], names.at(-1)]
        : Array(5).fill(names[0]));
      if (fixed) {
        assert.deepEqual(vueErrors, []);
      } else {
        assert.equal(vueErrors.length, 5);
        assert.ok(vueErrors.every(error => error.includes('focus')), vueErrors.join('\n'));
      }
      assert.deepEqual(errors, []);
    }
  } finally {
    await browser.close();
  }
}
