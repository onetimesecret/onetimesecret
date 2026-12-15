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
      entry: resolve('tasks/develop/checks/privacy_focus_entry.ts'),
      formats: ['iife'], name: 'PrivacySheetProbe',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://workspace.invalid';
const html = '<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>D096</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');

function active() {
  const node = document.activeElement;
  return { tag: node?.tagName, id: node?.id, text: node?.textContent?.trim().slice(0, 80) };
}

for (const engine of [chromium, webkit]) {
  const browser = await engine.launch();
  try {
    for (const reducedMotion of ['reduce', 'no-preference']) {
      const page = await browser.newPage({ serviceWorkers: 'block', reducedMotion });
      const errors = [];
      page.on('pageerror', error => errors.push(error.message));
      await page.route('**/*', async route => {
        const url = new URL(route.request().url());
        if (url.origin === origin) {
          if (url.pathname === '/dashboard') return route.fulfill({ contentType: 'text/html', body: html });
          if (url.pathname === '/probe.js') return route.fulfill({ contentType: 'text/javascript', body: entry.code });
          if (url.pathname === '/probe.css') return route.fulfill({ contentType: 'text/css', body: css });
          if (/^\/dist\/assets\/[\w.-]+\.woff2$/.test(url.pathname)) {
            return route.fulfill({ path: join(dist, url.pathname.slice(6)), contentType: 'font/woff2' });
          }
        }
        errors.push('Unexpected resource ' + url.pathname);
        return route.abort();
      });
      for (const viewport of [{ width: 568, height: 320 }, { width: 390, height: 800 }]) {
        await page.setViewportSize(viewport);
        await page.goto(origin + '/dashboard');
        await page.waitForFunction(() => window.receiptTransitionMounted && window.receiptTransitionReady());
        await page.evaluate(() => document.fonts.ready);
        const opener = page.getByRole('button', { name: /privacy options/i });
        const dialog = page.getByRole('dialog', { name: /privacy options/i, includeHidden: true });
        const ttl = dialog.locator('#sheet-ttl-select');
        await opener.focus();
        await page.keyboard.press('Tab');
        const nextFromOpener = await page.evaluate(active);
        const focusResults = [];

        for (const method of viewport.height === 800 ? ['done', 'escape', 'outside'] : ['done', 'escape']) {
          await opener.focus();
          await expect(opener).toBeFocused();
          await page.keyboard.press('Enter');
          const panel = dialog.locator('[id^="headlessui-dialog-panel-"]');
          await expect(ttl).toBeFocused();
          await expect.poll(() => panel.evaluate(el => Math.abs(el.getBoundingClientRect().bottom - innerHeight))).toBeLessThan(2);

          if (method === 'done') {
            const done = dialog.getByRole('button', { name: 'Done', exact: true });
            await ttl.selectOption('60');
            await dialog.locator('#sheet-passphrase-input').fill('abcdefgh');
            for (let count = 0; count < 8; count++) {
              if (await done.evaluate(el => el === document.activeElement)) break;
              await page.keyboard.press('Tab');
            }
            await expect(done).toBeFocused();
            await page.keyboard.press('Enter');
          } else {
            await expect(ttl).toHaveValue('60');
            await expect(dialog.locator('#sheet-passphrase-input')).toHaveValue('abcdefgh');
            if (method === 'escape') await page.keyboard.press('Escape');
            else {
              const box = await panel.boundingBox();
              assert.ok(box.y > 40);
              await page.mouse.click(viewport.width / 2, 20);
            }
          }
          await expect(dialog).toHaveCount(0);
          await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
          const restored = await opener.evaluate(el => el === document.activeElement);
          const afterClose = await page.evaluate(active);
          await page.keyboard.press('Tab');
          const next = await page.evaluate(active);
          const resumes = JSON.stringify(next) === JSON.stringify(nextFromOpener);
          focusResults.push({ method, restored, afterClose, next, resumes });
        }

        const helpTrigger = page.getByRole('button', { name: /need help/i });
        const help = page.getByRole('dialog', { name: /help/i, includeHidden: true });
        await helpTrigger.focus();
        await page.keyboard.press('Enter');
        await expect(help.getByRole('button', { name: 'Close' }).first()).toBeFocused();
        await page.keyboard.press('Escape');
        await expect(help).toHaveCount(0);
        const needHelpRestored = await helpTrigger.evaluate(el => el === document.activeElement);

        await page.evaluate(() => {
          const trigger = document.createElement('button');
          trigger.textContent = 'Native comparison';
          const dialog = document.createElement('dialog');
          const close = document.createElement('button');
          close.textContent = 'Native Close';
          dialog.append(close);
          document.body.append(trigger, dialog);
          trigger.addEventListener('click', () => dialog.showModal());
          close.addEventListener('click', () => dialog.close());
        });
        const nativeTrigger = page.getByRole('button', { name: 'Native comparison' });
        await nativeTrigger.focus();
        await page.keyboard.press('Enter');
        await expect(page.getByRole('button', { name: 'Native Close' })).toBeFocused();
        await page.keyboard.press('Escape');
        await expect(nativeTrigger).toBeFocused();

        console.log(JSON.stringify({ variant, engine: engine.name(), reducedMotion, viewport, focusResults, needHelpRestored, nativeRestored: true }));

        await opener.focus();
        await page.keyboard.press('Enter');
        await expect(ttl).toBeFocused();
        const originalTrigger = await page.getByRole('button', { name: /privacy options/i, includeHidden: true }).elementHandle();
        await page.setViewportSize({ width: 800, height: viewport.height });
        await expect(opener).toHaveCount(0);
        if (await dialog.count()) {
          await page.keyboard.press('Escape');
          await expect(dialog).toHaveCount(0);
        }
        assert.equal(await originalTrigger?.evaluate(el => el.isConnected), false);
        await expect(page.getByRole('button', { name: /minute/i }).first()).toBeVisible();

        console.log('Wide control passed');
        const shouldRestore = ['candidate', 'combined'].includes(variant);
        for (const check of focusResults) {
          assert.equal(check.restored, shouldRestore, JSON.stringify(check));
          if (shouldRestore) assert.ok(check.resumes, JSON.stringify(check));
        }
        assert.deepEqual(await page.evaluate(() => window.receiptTransitionUnexpectedApi), []);
        assert.deepEqual(await page.evaluate(() => window.receiptTransitionVueErrors), []);
        assert.equal(await page.evaluate(() => window.posts.length), 0);
        assert.deepEqual(errors, []);
      }
      await page.close();
    }
  } finally {
    await browser.close();
  }
}
