// Run from a test checkout with the repository's Playwright browsers installed.
import assert from 'node:assert/strict';
import { existsSync, readFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import vue from '@vitejs/plugin-vue';
import { build } from 'vite';
import { chromium, firefox, webkit } from 'playwright';
import { expect } from '@playwright/test';

assert.ok(existsSync('.test-mode'), 'Use a test checkout');
const variant = process.argv[2];
assert.ok(['baseline', 'D033'].includes(variant), 'Specify baseline or D033');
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
      entry: resolve('tasks/develop/checks/recipient_copy_entry.ts'),
      formats: ['iife'], name: 'RecipientCopy',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://copy.invalid';
const html = '<!doctype html><html><head><title>D039</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';


const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');
async function observe(browser, layout, mode) {
  const page = await browser.newPage({ serviceWorkers: 'block' });
  const errors = [];
  page.on('pageerror', error => errors.push(error.message.slice(0, 180)));
  await page.addInitScript(() => {
    const probe = { writes: [], statuses: [], finish: null };
    const clipboard = {
      writeText: text => new Promise((resolve, reject) => {
        probe.writes.push(text === 'Synthetic **selection**\nSecond line');
        probe.finish = success => {
          probe.finish = null;
          if (success) resolve(); else reject(new Error('Synthetic denial'));
        };
      }),
    };
    Object.defineProperty(navigator, 'clipboard', { value: clipboard });
    if (navigator.clipboard !== clipboard) throw Error('Clipboard mock unavailable');
    window.copyProbe = probe;
    new MutationObserver(() => {
      for (const node of document.querySelectorAll('[role="status"]')) {
        const msg = node.textContent.trim();
        if (/^(Secret content copied|Could not copy)/.test(msg) && !probe.statuses.includes(msg)) probe.statuses.push(msg);
      }
    }).observe(document, { childList: true, characterData: true, subtree: true });
  });
  await page.route('**/*', route => {
    const url = new URL(route.request().url());
    if (url.origin !== origin) return route.abort();
    if (url.pathname === '/probe.js') return route.fulfill({ contentType: 'text/javascript; charset=utf-8', body: entry.code });
    if (url.pathname === '/probe.css') return route.fulfill({ contentType: 'text/css', body: css });
    if (url.pathname === '/view') return route.fulfill({ contentType: 'text/html; charset=utf-8', body: html });
    return route.abort();
  });
  try {
    await page.goto(origin + '/view?' + layout + '&' + mode, { waitUntil: 'load', timeout: 60000 });
    assert.ok(await page.evaluate(() => !!window.copyProbe), 'clipboard mock must be installed');
    const field = page.getByTestId('secret-content');
    const copy = page.locator('button[title][aria-pressed]');
    await expect(copy).toHaveCount(1);
    const initialTitle = await copy.getAttribute('title');
    const success = 'Secret content copied to clipboard';
    if (mode === 'markdown') await expect(page.getByTestId('secret-content-markdown')).toBeVisible();
    await copy.click();
    await page.waitForFunction(() => window.copyProbe.writes.length === 1);
    const focus = page.getByRole('button', { name: 'Keep focus', exact: true });
    await focus.focus();
    if (variant === 'D033') {
      await expect(copy).toHaveAttribute('aria-busy', 'true');
      await expect(copy).toHaveAttribute('aria-disabled', 'true');
    }
    await page.evaluate(() => window.copyProbe.finish(false));
    await page.waitForFunction(() => window.copyProbe.statuses.length > 0, undefined, { timeout: 10000 });
    const [status] = await page.evaluate(() => window.copyProbe.statuses);
    await expect(focus).toBeFocused();
    if (variant === 'baseline') {
      assert.equal(status, success);
    } else {
      assert.match(status, /^Could not copy\./);
      if (mode === 'markdown') assert.match(status, /Source/);
      await expect(copy).toHaveAttribute('aria-busy', 'false');
    }
    if (mode === 'markdown') await page.getByTestId('secret-markdown-view-source').click();
    await expect(field).toHaveValue('Synthetic **selection**\nSecond line');
    await field.hover();
    const style = await field.evaluate(element => {
      const { cursor, pointerEvents, userSelect } = getComputedStyle(element);
      return { cursor, pointerEvents, userSelect, readOnly: element.readOnly, disabled: element.disabled };
    });
    assert.notEqual(style.cursor, 'not-allowed');
    assert.notEqual(style.pointerEvents, 'none');
    assert.notEqual(style.userSelect, 'none');
    assert.ok(style.readOnly && !style.disabled);
    await field.focus();
    await field.press('ControlOrMeta+a');
    assert.ok(await field.evaluate(el => el.selectionStart === 0 && el.selectionEnd === el.value.length));
    await copy.click();
    await page.waitForFunction(() => window.copyProbe.writes.length === 2);
    await page.evaluate(() => window.copyProbe.finish(true));
    await expect(copy).toHaveAttribute('aria-pressed', 'true');
    assert.deepEqual(await page.evaluate(() => window.copyProbe.writes), [true, true]);
    if (variant === 'D033') {
      await expect(page.getByText(success, { exact: true })).toHaveCount(1);
      assert.notEqual(initialTitle, 'Copied');
    }
    assert.deepEqual(errors, []);
    console.log(JSON.stringify({ browser: browser.browserType().name(), layout, mode, style, initialTitle, status }));
  } catch (error) {
    console.error(errors);
    throw error;
  } finally {
    await page.close();
  }
}
const names = process.argv.length > 3 ? process.argv.slice(3) : ['chromium'];
for (const name of names) {
  const engine = { chromium, webkit, firefox }[name];
  assert.ok(engine, 'Unknown browser');
  const browser = await engine.launch({ headless: true, timeout: 30000 });
  try {
    for (const layout of ['canonical', 'branded']) {
      for (const mode of ['text', 'markdown']) await observe(browser, layout, mode);
    }
  } finally {
    await browser.close();
  }
}
