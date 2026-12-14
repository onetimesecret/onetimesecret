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
      entry: resolve('tasks/develop/checks/scope_popup_entry.ts'),
      formats: ['iife'], name: 'ScopePopup',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://workspace.invalid';
const html = '<!doctype html><html><head><meta name="viewport" content="width=device-width, initial-scale=1"><title>D072</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');

const cases = process.argv[3] === '--reflow' ? [{ width: 320, kind: 'domain', tenant: true, reflow: true }]
  : process.argv[3] === '--long' ? [{ width: 320, kind: 'isolated', long: true }] : [
  ...[320, 375, 1024].flatMap(width => [
    { width, kind: 'org' }, { width, kind: 'domain' }, { width, kind: 'domain', tenant: true },
  ]),
  { width: 320, kind: 'isolated' },
  { width: 1024, kind: 'domain', resize: true },
];
const prefixes = { org: 'org-scope-switcher', domain: 'domain-context-switcher', isolated: 'local-scope' };
const asset = '<svg xmlns="http://www.w3.org/2000/svg" width="180" height="80"><rect width="180" height="80" fill="#123456"/></svg>';

async function measure(menu) {
  await expect.poll(() => menu.evaluate(el =>
    Math.abs(el.getBoundingClientRect().width - el.offsetWidth))).toBeLessThan(0.1);
  return menu.evaluate(el => {
    window.scrollTo(0, window.scrollY);
    const take = node => {
      const { left, right, top, bottom, width } = node.getBoundingClientRect();
      return { left, right, top, bottom, width };
    };
    const viewport = document.documentElement.clientWidth;
    return {
      viewport, scrollWidth: document.documentElement.scrollWidth,
      trigger: take(el.parentElement.querySelector('button')),
      menu: take(el),
      rows: [...el.querySelectorAll('[role="menuitem"]')].map(row => {
        const rect = take(row);
        const x = (Math.max(0, rect.left) + Math.min(viewport, rect.right)) / 2;
        const y = (rect.top + rect.bottom) / 2;
        const point = document.elementFromPoint(x, y);
        return { ...rect, hit: !!point && row.contains(point),
          name: row.textContent.trim(), testid: row.getAttribute('data-testid') };
      }),
    };
  });
}
function checkFit(result, label) {
  assert.ok(result.menu.left >= -0.5 && result.menu.right <= result.viewport + 0.5, label);
  assert.equal(result.scrollWidth, result.viewport, label);
  for (const row of result.rows) {
    assert.ok(row.left >= -0.5 && row.right <= result.viewport + 0.5, label);
    assert.ok(row.hit, label);
  }
}
async function checkBrowser(engine) {
  const browser = await engine.launch();
  const page = await browser.newPage({
    serviceWorkers: 'block', colorScheme: 'light', viewport: { width: 320, height: 620 },
  });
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
        if (url.pathname === '/logo.svg') return route.fulfill({ contentType: 'image/svg+xml', body: asset });
      }
      errors.push('Unexpected resource ' + url.pathname);
      return route.abort();
    });
    for (const test of cases) {
      const query = new URLSearchParams();
      if (test.tenant) query.set('tenant', '1');
      if (test.kind === 'isolated') query.set('isolated', '1');
      const label = [variant, engine.name(), test.tenant ? 'tenant' : 'canonical', test.kind,
        test.width, test.resize ? 'resize' : test.long ? 'long-label' : test.reflow ? 'logo-reflow' : 'fixed'].join(' ');
      await page.setViewportSize({ width: test.width, height: 620 });
      await page.goto(origin + '/dashboard?' + query);
      await page.waitForFunction(() => window.scopePopupReady);
      await page.evaluate(() => document.fonts.ready);
      const id = prefixes[test.kind];
      const trigger = page.getByTestId(id + '-trigger');
      const menu = page.getByTestId(id + '-dropdown');
      await expect(trigger).toHaveAccessibleName(/\S/);
      if (test.tenant) await expect(page.getByTestId('org-scope-switcher-trigger')).toHaveCount(0);
      if (test.reflow) {
        await page.getByTestId('header-logo-link').locator('img:visible').evaluate(el => {
          window.originalReflowWidth = el.style.width;
          el.style.width = '28px';
        });
      }
      const idle = await page.evaluate(() => document.documentElement.scrollWidth);
      await trigger.press('ArrowDown');
      await expect(trigger).toHaveAttribute('aria-expanded', 'true');
      await expect(menu).toBeFocused();
      if (test.kind === 'domain') {
        await expect(menu.getByRole('menuitem', { name: /vault\.example/ })).toBeVisible();
        await expect(menu.getByRole('menuitem', { name: /support\.example/ })).toBeVisible();
      }
      if (test.kind === 'org') {
        await expect(menu.getByRole('menuitem', { name: /Sample Workspace/ })).toBeVisible();
        await expect(menu.getByRole('menuitem', { name: /Other Workspace/ })).toBeVisible();
      }
      const initial = await measure(menu);
      if (variant !== 'baseline') checkFit(initial, label);
      if (test.width >= 1024 && test.kind !== 'isolated') {
        assert.ok(Math.abs(initial.trigger.left - initial.menu.left) < 0.5, label);
      }

      const active = () => menu.evaluate(el =>
        document.getElementById(el.getAttribute('aria-activedescendant'))?.textContent.trim());
      const first = await active();
      await menu.press('ArrowDown');
      const second = await active();
      assert.ok(first && second && first !== second, label);

      if (test.reflow) {
        const read = () => menu.evaluate(el => {
          const bounds = node => {
            const { left, right, width, height } = node.getBoundingClientRect();
            return { left, right, width, height };
          };
          const logo = document.querySelector('[data-testid="header-logo-link"]');
          return {
            logo: bounds(logo),
            anchor: bounds(el.offsetParent),
            trigger: bounds(el.offsetParent.querySelector('button')),
            popup: bounds(el),
            viewport: document.documentElement.clientWidth,
            documentWidth: document.documentElement.scrollWidth,
            scroll: [window.scrollX, window.scrollY],
          };
        });
        const before = await read();
        await page.getByTestId('header-logo-link').locator('img:visible').evaluate(el => {
          window.reflowEvents = { resize: 0, scroll: 0 };
          window.addEventListener('resize', () => window.reflowEvents.resize++, { once: true });
          window.addEventListener('scroll', () => window.reflowEvents.scroll++, { once: true, capture: true });
          el.style.width = window.originalReflowWidth;
        });
        await expect.poll(async () => (await read()).logo.width).toBeGreaterThan(before.logo.width);
        await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
        const after = await read();
        const events = await page.evaluate(() => ({ ...window.reflowEvents }));
        console.log(label, JSON.stringify({ before, after, events }));
        assert.ok(after.anchor.left > before.anchor.left, label);
        for (const box of ['anchor', 'trigger', 'popup']) {
          assert.equal(after[box].width, before[box].width, label);
          assert.equal(after[box].height, before[box].height, label);
        }
        assert.deepEqual(after.scroll, before.scroll, label);
        assert.deepEqual(events, { resize: 0, scroll: 0 }, label);
        await expect(menu).toBeFocused();
        assert.equal(await active(), second, label);
        if (variant !== 'baseline') {
          assert.ok(after.popup.left >= 7.9 && after.popup.right <= 312.1, label);
          assert.equal(after.documentWidth, after.viewport, label);
        }
      }

      let expandedLabel;
      if (test.long) {
        const longLabel = 'UnbrokenScopeLabel'.repeat(12);
        await page.evaluate(value => window.setSecondScopeLabel(value), longLabel);
        await expect(menu.getByTestId('local-option-second')).toHaveText(longLabel);
        if (variant !== 'baseline') {
          await expect.poll(async () => {
            const value = await measure(menu);
            return value.menu.width <= 304.1 && value.menu.left >= 7.9 && value.menu.right <= 312.1;
          }).toBe(true);
        }
        expandedLabel = await measure(menu);
        assert.ok(expandedLabel.menu.width > initial.menu.width, label);
        if (variant !== 'baseline') checkFit(expandedLabel, label);
        await expect(menu).toBeFocused();
        assert.equal(await active(), longLabel, label);
        await menu.press('ArrowUp');
        assert.equal(await active(), first, label);
        await menu.press('ArrowDown');
        assert.equal(await active(), longLabel, label);
      }

      const resized = [];
      if (test.resize) {
        for (const width of [320, 375, 1024]) {
          await page.setViewportSize({ width, height: 620 });
          await expect(menu).toBeFocused();
          if (variant !== 'baseline') {
            await expect.poll(async () => {
              const value = await measure(menu);
              return value.menu.left >= -0.5 && value.menu.right <= value.viewport + 0.5;
            }).toBe(true);
          }
          const m = await measure(menu);
          if (variant !== 'baseline') checkFit(m, label);
          assert.equal(await active(), second, label);
          resized.push(m);
        }
      }
      let keyboardSelectionFocus;
      if (test.kind === 'isolated') {
        await menu.press('Enter');
        assert.deepEqual(await page.evaluate(() => window.selectedScopePopupItems), ['second']);
        keyboardSelectionFocus = await trigger.evaluate(el => el === document.activeElement);
        await expect(menu).toBeHidden();
        await trigger.press('ArrowDown');
        await expect(menu).toBeFocused();
      }
      await menu.press('Escape');
      await expect(trigger).toBeFocused();
      await expect(trigger).toHaveAttribute('aria-expanded', 'false');
      await expect(menu).toBeHidden();

      await trigger.click();
      await expect(menu).toBeVisible();
      if (test.kind === 'isolated') {
        await menu.getByRole('menuitem', { name: 'First local option' }).click();
        await expect(menu).toBeHidden();
        assert.deepEqual(await page.evaluate(() => window.selectedScopePopupItems), ['second', 'first']);
      } else {
        await page.mouse.click(4, 220);
        await expect(menu).toBeHidden();
      }
      const closed = await page.evaluate(() => document.documentElement.scrollWidth);
      assert.equal(closed, idle, label);
      assert.deepEqual(await page.evaluate(() => window.scopePopupUnexpectedApi), [], label);
      assert.deepEqual(errors, [], label);
      console.log(label, JSON.stringify({ idle, initial, first, second, expandedLabel, resized, closed, keyboardSelectionFocus }));
    }
  } finally {
    await browser.close();
  }
}
for (const engine of [chromium, webkit]) await checkBrowser(engine);
