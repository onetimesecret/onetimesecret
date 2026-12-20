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
      entry: resolve('tasks/develop/checks/need_help_focus_entry.ts'),
      formats: ['iife'], name: 'PrivacySheetProbe',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://transactional.invalid';
const html = '<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>D097</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');

function active() {
  const node = document.activeElement;
  return { tag: node?.tagName, id: node?.id, text: node?.textContent?.trim().slice(0, 65) };
}

for (const engine of [chromium, webkit]) {
  const browser = await engine.launch();
  try {
    for (const reducedMotion of ['reduce', 'no-preference']) {
      const page = await browser.newPage({ serviceWorkers: 'block', reducedMotion, viewport: { width: 480, height: 700 } });
      const errors = [];
      page.on('pageerror', error => errors.push(error.message));
      await page.route('**/*', async route => {
        const url = new URL(route.request().url());
        if (url.origin === origin) {
          if (['/confirmation', '/unavailable', '/'].includes(url.pathname)) {
            return route.fulfill({ contentType: 'text/html', body: html });
          }
          if (url.pathname === '/probe.js') return route.fulfill({ contentType: 'text/javascript', body: entry.code });
          if (url.pathname === '/probe.css') return route.fulfill({ contentType: 'text/css', body: css });
          if (/^\/dist\/assets\/[\w.-]+\.woff2$/.test(url.pathname)) {
            return route.fulfill({ path: join(dist, url.pathname.slice(6)), contentType: 'font/woff2' });
          }
        }
        errors.push('Unexpected resource ' + url.pathname);
        return route.abort();
      });

      for (const view of ['/confirmation', '/unavailable']) {
        await page.goto(origin + view);
        await page.waitForFunction(() => window.d097Ready);
        await page.evaluate(() => document.fonts.ready);
        const opener = page.getByRole('button', { name: /need help/i });
        const dialog = page.getByRole('dialog', { name: 'Help Section', includeHidden: true });
        const buttons = dialog.getByRole('button', { name: 'Close', exact: true });
        const panel = dialog.locator('[id^="headlessui-dialog-panel-"]');
        await expect(opener).toHaveCount(1);
        await opener.focus();
        await page.keyboard.press('Tab');
        const expectedNext = await page.evaluate(active);
        if (view === '/confirmation') assert.equal(expectedNext.id, 'passphrase-fixture-only');
        await page.evaluate(() => { window.d097ExpectedTab = document.activeElement; });

        const focusResults = [];
        for (const method of ['escape', 'header', 'footer', 'backdrop']) {
          await opener.focus();
          await expect(opener).toBeFocused();
          await page.keyboard.press('Enter');
          await expect(dialog).toHaveCount(1);
          await expect(buttons).toHaveCount(2);
          await expect(buttons.first()).toBeFocused();
          await expect(dialog.getByRole('heading', { name: 'F.A.Q.' })).toBeVisible();
          await expect.poll(() => panel.evaluate(el => {
            const box = el.getBoundingClientRect();
            const hit = document.elementFromPoint(box.left + box.width / 2, box.top + box.height / 2);
            return !!hit && el.contains(hit);
          })).toBe(true);

          if (method === 'escape') await page.keyboard.press('Escape');
          if (method === 'header') await page.keyboard.press('Enter');
          if (method === 'footer') {
            await page.keyboard.press('Tab');
            await expect(buttons.last()).toBeFocused();
            await page.keyboard.press('Enter');
          }
          if (method === 'backdrop') {
            const box = await panel.boundingBox();
            assert.ok(box.x > 5);
            await page.mouse.click(5, 5);
          }
          await expect(dialog).toHaveCount(0);
          await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
          const restored = await opener.evaluate(el => el === document.activeElement);
          const afterClose = await page.evaluate(active);
          await page.keyboard.press('Tab');
          const next = await page.evaluate(active);
          const resumes = await page.evaluate(() => window.d097ExpectedTab === document.activeElement);
          focusResults.push({ method, restored, afterClose, next, resumes });
        }

        const native = page.getByRole('button', { name: 'Native comparison' });
        await native.focus();
        await page.keyboard.press('Enter');
        await expect(page.getByRole('button', { name: 'Native close' })).toBeFocused();
        await page.keyboard.press('Escape');
        await expect(native).toBeFocused();

        await opener.focus();
        await page.keyboard.press('Enter');
        await expect(buttons.first()).toBeFocused();
        const connectedOpener = await page.getByRole('button', { name: /need help/i, includeHidden: true }).elementHandle();
        await page.keyboard.press('Escape');
        await page.evaluate(() => window.d097Home());
        await expect(page.locator('#home-target')).toBeVisible();
        await expect(dialog).toHaveCount(0);
        assert.equal(await connectedOpener.evaluate(node => node.isConnected), false);
        assert.deepEqual(await page.evaluate(() => window.d097Errors), []);
        assert.equal(await page.evaluate(() => window.d097Confirmations()), 0);

        await page.goto(origin + view + '?no-help=1');
        await page.waitForFunction(() => window.d097Ready);
        await expect(opener).toHaveCount(0);
        assert.deepEqual(await page.evaluate(() => window.d097Errors), []);
        assert.deepEqual(errors, []);

        console.log(JSON.stringify({ variant, engine: engine.name(), reducedMotion, view, expectedNext, focusResults, nativeRestored: true, unmounted: true, disabledHelp: true }));
        if (variant === 'candidate') {
          for (const result of focusResults) assert.ok(result.restored && result.resumes, JSON.stringify(result));
        }
      }
      await page.close();
    }
  } finally {
    await browser.close();
  }
}
