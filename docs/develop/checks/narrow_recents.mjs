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
      entry: resolve('tasks/develop/checks/narrow_recents_entry.ts'),
      formats: ['iife'], name: 'NarrowRecents',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://workspace.invalid';
const html = '<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>D070</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');

const fixtures = [
  ...[320, 335, 336, 351, 352, 375, 1024].flatMap(width =>
    ['empty', 'records'].map(scenario => ({ width, scenario }))),
  { width: 320, scenario: 'records', tenant: true },
  { width: 320, scenario: 'empty', tenant: true },
  { width: 320, scenario: 'long' },
  { width: 375, scenario: 'long' },
];
const selected = process.argv[3] === '--related' ? [
  { width: 320, scenario: 'previewed' }, { width: 320, scenario: 'previewed', russian: true },
  { width: 1024, scenario: 'previewed' },
  ...fixtures.filter(x => x.width === 320 && !x.tenant),
] : process.argv[3] === '--quick' ? fixtures.filter(x => x.width === 320) : fixtures;
const asset = '<svg xmlns="http://www.w3.org/2000/svg" width="180" height="80"><rect width="180" height="80" fill="#123456"/></svg>';
async function measure(section) {
  return section.evaluate(el => {
    window.scrollTo(0, window.scrollY);
    const bounds = node => {
      const { left, right, top, bottom, width, height } = node.getBoundingClientRect();
      return { left, right, top, bottom, width, height,
        clientWidth: node.clientWidth, scrollWidth: node.scrollWidth,
        overflowX: getComputedStyle(node).overflowX };
    };
    const main = el.closest('main');
    const wrapper = el.parentElement;
    const cards = [...el.querySelectorAll('section ul')].map(list => list.parentElement);
    const controls = [...el.querySelectorAll('a, button')].map(control => {
      const rect = bounds(control);
      const x = (rect.left + rect.right) / 2;
      const y = (rect.top + rect.bottom) / 2;
      const hit = document.elementFromPoint(x, y);
      const card = control.closest('ul')?.parentElement;
      return {
        ...rect,
        name: control.getAttribute('aria-label') || control.getAttribute('title') || control.textContent.trim(),
        hit: !!hit && control.contains(hit),
        card: card ? { left: bounds(card).left + 1, right: bounds(card).right - 1 } : null,
      };
    });
    const email = 'recipient-with-a-long-address@example.invalid';
    const metadata = [...el.querySelectorAll('span')].find(node => node.textContent.includes(email));
    let metadataText;
    let metadataContents;
    if (metadata) {
      const text = [...metadata.childNodes].find(node => node.nodeType === Node.TEXT_NODE && node.textContent.includes(email));
      if (text) {
        const emailRange = document.createRange();
        const start = text.textContent.indexOf(email);
        emailRange.setStart(text, start);
        emailRange.setEnd(text, start + email.length);
        const { left, right, width } = emailRange.getBoundingClientRect();
        metadataText = { left, right, width };
        const fullRange = document.createRange();
        fullRange.selectNodeContents(metadata);
        const full = fullRange.getBoundingClientRect();
        metadataContents = { left: full.left, right: full.right, width: full.width };
      }
    }
    const memo = [...el.querySelectorAll('li span')].find(node =>
      node.childElementCount === 0 && node.textContent.trim() === 'Pending memo');
    const statusText = [...el.querySelectorAll('li span')].find(node => node.childElementCount === 0 &&
      ['NEW', 'PREVIEWED', 'ПРЕДПРОСМОТРЕН'].includes(node.textContent.trim()));
    return {
      viewport: document.documentElement.clientWidth,
      scrollWidth: document.documentElement.scrollWidth,
      main: bounds(main), wrapper: bounds(wrapper), wrapperMinimum: getComputedStyle(wrapper).minWidth,
      cards: cards.map(bounds), controls, metadata: metadataText ?? null,
      metadataContents: metadataContents ?? null,
      status: statusText ? { ...bounds(statusText), text: statusText.textContent.trim() } : null,
      memo: memo ? { ...bounds(memo), textOverflow: getComputedStyle(memo).textOverflow } : null,
      labels: [el, ...el.querySelectorAll('section[aria-labelledby]')].map(node => {
        const id = node.getAttribute('aria-labelledby');
        return { id, text: document.getElementById(id)?.textContent.trim() ?? null };
      }),
    };
  });
}
async function checkBrowser(engine) {
  const browser = await engine.launch();
  const page = await browser.newPage({
    serviceWorkers: 'block', colorScheme: 'light', viewport: { width: 320, height: 800 },
  });
  const errors = [];
  page.on('pageerror', error => errors.push(error.message));
  try {
    await page.addInitScript(() => { localStorage.clear(); sessionStorage.clear(); });
    await page.route('**/*', async route => {
      const url = new URL(route.request().url());
      if (url.origin === origin) {
        if (url.pathname === '/recent') return route.fulfill({ contentType: 'text/html', body: html });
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
    for (const test of selected) {
      const query = new URLSearchParams({ records: test.scenario });
      if (test.tenant) query.set('tenant', '1');
      if (test.russian) query.set('russian', '1');
      const label = [variant, engine.name(), test.tenant ? 'tenant' : 'canonical',
        test.width, test.scenario, ...(test.russian ? ['ru'] : [])].join(' ');
      await page.setViewportSize({ width: test.width, height: 800 });
      await page.goto(origin + '/recent?' + query);
      await page.waitForFunction(() => window.narrowRecentsMounted);
      await page.evaluate(() => document.fonts.ready);
      const section = page.locator('main section[id^="dashboard-recent-"]');
      const current = section.locator('a[href="/receipt/pending-sample"]');
      const create = section.locator('a[href="/"]');
      if (test.scenario === 'empty') {
        await expect(create).toHaveAccessibleName(/\S/);
        await expect(section.locator('ul')).toHaveCount(0);
      } else {
        await expect(section.getByRole('heading', { level: 2 })).toBeVisible();
        await expect(current).toHaveAccessibleName(/\S/);
        await expect(section.getByText('Pending memo')).toBeVisible();
        await expect(section.getByText('Revealed memo')).toBeVisible();
        await expect(section.locator('ul')).toHaveCount(2);
        if (test.scenario === 'previewed') {
          await expect(section.getByText(test.russian ? 'ПРЕДПРОСМОТРЕН' : 'PREVIEWED', { exact: true })).toBeVisible();
        }
      }
      const initial = await measure(section);
      assert.equal(initial.viewport, test.width, label);
      if (variant === 'baseline') {
        assert.equal(initial.wrapper.width, Math.min(672, Math.max(initial.main.width, 320)), label);
      } else {
        assert.equal(initial.scrollWidth, test.width, label);
        assert.ok(initial.wrapper.left >= initial.main.left && initial.wrapper.right <= initial.main.right, label);
        if (test.width < 400) {
          assert.equal(initial.wrapper.left, initial.main.left, label);
          assert.equal(initial.wrapper.right, initial.main.right, label);
        }
        for (const control of initial.controls) {
          const insideViewport = control.left >= 0 && control.right <= test.width + 0.5;
          const insideCard = !control.card ||
            (control.left >= control.card.left - 0.5 && control.right <= control.card.right + 0.5);
          if (!(insideViewport && control.hit && insideCard)) {
            console.error(label + ' failed-action-containment', JSON.stringify(initial));
          }
          assert.ok(insideViewport && control.hit && insideCard, [label, control.name].join(' '));
        }
        if (['records', 'previewed'].includes(test.scenario)) {
          const copy = initial.controls.find(control => control.name ===
            (test.russian ? 'Копировать в буфер обмена' : 'Copy to clipboard'));
          assert.ok(copy && initial.status, label);
          const inline = copy.top < initial.status.bottom - 0.5 &&
            copy.bottom > initial.status.top + 0.5;
          if (test.russian) {
            assert.ok(!inline && copy.top >= initial.status.bottom - 0.5, label);
            assert.ok(initial.memo && initial.memo.overflowX === 'hidden' &&
              initial.memo.textOverflow === 'ellipsis' &&
              initial.memo.right <= initial.cards[0].right - 0.5, label);
            assert.equal(initial.cards[0].scrollWidth, initial.cards[0].clientWidth, label);
          }
          if (test.scenario === 'records' || test.width === 1024) assert.ok(inline, label);
        }
        if (test.scenario === 'long') {
          assert.ok(initial.metadata && initial.metadataContents, label);
          assert.ok(initial.metadataContents.left >= initial.cards[0].left + 0.5 &&
            initial.metadataContents.right <= initial.cards[0].right - 0.5, label);
        }
      }
      if (test.width === 320 || test.width === 1024) {
        const selectors = test.scenario === 'empty' ? [create] : [current,
          section.locator('button[title]'),
          section.locator('a[target="_blank"]'),
          section.locator('a[href="/burn/pending-sample"]'),
          section.locator('a[href="/receipt/revealed-sample"]')];
        for (const action of selectors) {
          await expect(action).toHaveAccessibleName(/\S/);
          await action.focus();
          await expect(action).toBeFocused();
        }
      }
      const localized = initial.metadata && initial.cards[0] ? initial.metadata.right - initial.cards[0].right : null;
      assert.deepEqual(await page.evaluate(() => window.narrowRecentsUnexpectedApi), [], label);
      assert.deepEqual(errors, [], label);
      console.log(label, JSON.stringify({
        initial, metadataBeyondCard: localized,
        ...(process.argv[3] === '--related' ? { ariaHead: (await section.ariaSnapshot()).split('\n').slice(0, 6) } : {}),
      }));
    }
  } finally {
    await browser.close();
  }
}
const failures = [];
for (const engine of [chromium, webkit]) {
  try {
    await checkBrowser(engine);
  } catch (error) {
    failures.push(error);
  }
}
if (failures.length > 0) throw new AggregateError(failures, 'Recents browser checks failed');
