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
      entry: resolve('tasks/develop/checks/privacy_sheet_entry.ts'),
      formats: ['iife'], name: 'PrivacySheetProbe',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://workspace.invalid';
const html = '<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>D073</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');

async function bounds(panel) {
  return panel.evaluate(node => {
    const read = target => {
      if (!target) return null;
      const { left, top, bottom, right } = target.getBoundingClientRect();
      const hit = document.elementFromPoint((left + right) / 2, (top + bottom) / 2);
      return { left, top, bottom, right, hit: !!hit && target.contains(hit) };
    };
    return {
      panel: read(node), viewport: innerHeight, pageScroll: scrollY,
      panelScroll: node.scrollTop, clientHeight: node.clientHeight, scrollHeight: node.scrollHeight,
      overflowY: getComputedStyle(node).overflowY,
      title: read(node.querySelector('h2')),
      lifetimeLabel: read(node.querySelector('label[for="sheet-ttl-select"]')),
      ttl: read(node.querySelector('#sheet-ttl-select')),
      done: read([...node.querySelectorAll('button')].find(el => el.textContent.trim() === 'Done')),
      focus: document.activeElement?.getAttribute('id') ?? null,
    };
  });
}

for (const engine of [chromium, webkit]) {
  const browser = await engine.launch();
  const page = await browser.newPage({ serviceWorkers: 'block', reducedMotion: 'reduce' });
  const errors = [];
  page.on('pageerror', error => errors.push(error.message));
  try {
    await page.addInitScript(() => { localStorage.clear(); sessionStorage.clear(); });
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

    for (const viewport of [{ width: 568, height: 320 }, { width: 480, height: 250 }, { width: 390, height: 800 }]) {
      const short = viewport.height < 400;
      await page.setViewportSize(viewport);
      await page.goto(origin + '/dashboard');
      await page.waitForFunction(() => window.receiptTransitionMounted && window.receiptTransitionReady());
      await page.evaluate(() => document.fonts.ready);
      const opener = page.getByRole('button', { name: /privacy options/i });
      await opener.focus();
      await page.keyboard.press('Enter');
      const dialog = page.getByRole('dialog', { name: /privacy options/i });
      const panel = dialog.locator('[id^="headlessui-dialog-panel-"]');
      await expect(panel).toBeVisible();
      const ttl = dialog.locator('#sheet-ttl-select');
      const input = dialog.locator('#sheet-passphrase-input');
      const done = dialog.getByRole('button', { name: 'Done', exact: true });
      await expect(ttl).toHaveAccessibleName(/\S/);
      await expect(input).toHaveAccessibleName(/\S/);
      await expect(dialog.getByTestId('sheet-passphrase-hint')).toBeVisible();
      await expect(ttl).toBeFocused();
      await expect.poll(async () => Math.abs((await bounds(panel)).panel.bottom - viewport.height)).toBeLessThan(2);
      const opened = await bounds(panel);
      if (variant === 'baseline' && short) {
        assert.ok(opened.panel.top < 0 && opened.title.top < 0, JSON.stringify(opened));
        assert.equal(opened.overflowY, 'visible');
      } else {
        assert.ok(opened.panel.top >= -1 && opened.panel.bottom <= viewport.height + 1);
        assert.ok(opened.title.top >= -1 && opened.lifetimeLabel.top >= -1);
        if (short) {
          assert.equal(opened.overflowY, 'auto');
          assert.ok(opened.scrollHeight > opened.clientHeight);
          await page.mouse.move(viewport.width / 2, viewport.height / 2);
          await page.mouse.wheel(0, 180);
          await expect.poll(() => panel.evaluate(node => node.scrollTop)).toBeGreaterThan(0);
          assert.equal(await page.evaluate(() => scrollY), opened.pageScroll);
          await panel.evaluate(node => { node.scrollTop = 0; });
        } else {
          assert.equal(opened.scrollHeight, opened.clientHeight);
        }
      }

      await ttl.selectOption('60');
      await input.fill('abcdefgh');
      await expect(dialog.getByTestId('sheet-passphrase-error')).toBeVisible();
      const visited = [];
      for (let count = 0; count < 8; count++) {
        if (await done.evaluate(el => el === document.activeElement)) break;
        await page.keyboard.press('Tab');
        visited.push(await dialog.evaluate(el => el.contains(document.activeElement)));
      }
      await expect(done).toBeFocused();
      assert.ok(visited.length > 0 && visited.every(Boolean), 'Expected the modal tab sequence');
      const expanded = await bounds(panel);
      assert.ok(expanded.done.hit && expanded.done.bottom <= viewport.height + 1, 'Expected a reachable Done action');
      if (variant === 'candidate' && short) assert.ok(expanded.panelScroll > 0);
      await page.keyboard.press('Enter');
      await expect(dialog).toHaveCount(0);
      await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
      const doneRestored = await opener.evaluate(el => el === document.activeElement);
      await opener.focus();
      await page.keyboard.press('Enter');
      await expect(ttl).toHaveValue('60');
      await expect(input).toHaveValue('abcdefgh');
      await page.keyboard.press('Escape');
      await expect(dialog).toHaveCount(0);
      await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
      const escapeRestored = await opener.evaluate(el => el === document.activeElement);
      console.log(JSON.stringify({ variant, engine: engine.name(), viewport, opened, expanded, visited, doneRestored, escapeRestored }));
      assert.deepEqual(await page.evaluate(() => window.receiptTransitionUnexpectedApi), []);
      assert.deepEqual(await page.evaluate(() => window.receiptTransitionVueErrors), []);
      assert.equal(await page.evaluate(() => window.posts.length), 0);
      assert.deepEqual(errors, []);
    }
  } finally {
    await browser.close();
  }
}
