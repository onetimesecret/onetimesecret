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
      entry: resolve('tasks/develop/checks/creation_menu_escape_entry.ts'),
      formats: ['iife'], name: 'CreationMenuEscape',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://workspace.invalid';
const html = '<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>D093</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');

const fixtures = [
  { id: 'escape-toggle', target: 'toggle' },
  { id: 'escape-create-option', target: 'create' },
  { id: 'escape-generate-option', target: 'generate' },
  { id: 'escape-primary', target: 'primary', startGenerate: true },
  { id: 'escape-outside', target: 'textarea' },
  { id: 'escape-repeat', target: 'create', repeat: true },
  { id: 'escape-closed', target: 'toggle', closed: true },
  { id: 'outside-pointer', target: 'create', pointer: true },
];
const toggleTestId = 'split-button-dropdown-toggle';
async function installTrace(toggle) {
  await toggle.evaluate(button => {
    const group = button.closest('[role="group"]');
    const form = button.closest('form');
    const describe = element => ({
      tag: element?.tagName ?? null,
      testId: element?.getAttribute('data-testid') ?? null,
      type: element?.getAttribute('type') ?? null,
      label: element?.getAttribute('aria-label') ?? null,
      insideGroup: group.contains(element),
    });
    const keys = [];
    const focus = [];
    const submits = [];
    document.addEventListener('keydown', event => {
      if (event.key !== 'Escape') return;
      const info = {
        key: event.key, repeat: event.repeat, trusted: event.isTrusted,
        target: describe(event.target), defaultPrevented: event.defaultPrevented,
      };
      keys.push(info);
      setTimeout(() => { info.defaultPrevented = event.defaultPrevented; }, 0);
    }, true);
    document.addEventListener('focusin', event => focus.push({
      target: describe(event.target),
      popupPresent: group.querySelector('#split-button-dropdown') !== null,
    }), true);
    document.addEventListener('submit', event => {
      if (event.target === form) submits.push(describe(event.submitter));
    }, true);
    window.creationMenuEscapeTrace = () => ({
      active: describe(document.activeElement),
      expanded: button.getAttribute('aria-expanded'),
      keys: keys.map(key => ({ ...key })),
      focus: [...focus],
      submits: [...submits],
    });
  });
}
async function state(page) {
  return page.evaluate(() => ({
    ...window.creationMenuEscapeTrace(),
    path: location.pathname,
    posts: [...window.posts],
  }));
}

async function checkBrowser(engine) {
  const browser = await engine.launch();
  const page = await browser.newPage({
    serviceWorkers: 'block', colorScheme: 'light', viewport: { width: 900, height: 800 },
  });
  page.setDefaultTimeout(10000);
  const errors = [];
  page.on('pageerror', error => errors.push(error.message));
  try {
    await page.addInitScript(() => { localStorage.clear(); sessionStorage.clear(); });
    await page.route('**/*', async route => {
      const url = new URL(route.request().url());
      if (url.origin === origin) {
        if (url.pathname === '/dashboard' || url.pathname === '/') {
          return route.fulfill({ contentType: 'text/html; charset=utf-8', body: html });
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
    for (const surface of ['workspace', 'canonical', 'tenant']) {
      const cases = surface === 'tenant' ? fixtures.filter(test =>
        ['escape-toggle', 'escape-create-option', 'escape-outside'].includes(test.id)) : fixtures;
      for (const test of cases) {
        const label = [variant, engine.name(), surface, test.id].join(' ');
        await checkCase(page, { surface, test, label });
        assert.deepEqual(await page.evaluate(() => window.creationMenuEscapeUnexpectedApi), [], label);
        assert.deepEqual(await page.evaluate(() => window.creationMenuEscapeVueErrors), [], label);
        assert.deepEqual(errors, [], label);
      }
    }
  } finally {
    await browser.close();
  }
}
async function checkCase(page, { surface, test, label }) {
  const route = surface === 'workspace' ? '/dashboard' : '/';
  await page.goto(origin + route + (surface === 'tenant' ? '?tenant=1' : ''));
  await page.waitForFunction(() => window.creationMenuEscapeMounted && window.creationMenuEscapeReady());
  const main = page.locator('main');
  const form = main.locator('form').filter({ has: page.getByTestId('split-button-submit') });
  const primary = form.getByTestId('split-button-submit');
  const toggle = form.getByTestId(toggleTestId);
  const create = form.getByTestId('split-button-option-create-link');
  const generate = form.getByTestId('split-button-option-generate-password');
  const textarea = form.locator('textarea');
  const heading = form.locator('#generatedPasswordHeader');
  const targets = { toggle, primary, create, generate, textarea };
  await expect(textarea).toBeVisible();
  if (test.startGenerate) {
    await toggle.click();
    await generate.click();
    await expect(heading).toBeVisible();
    await expect(primary).toBeEnabled();
  }
  const initialAction = await primary.innerText();
  await installTrace(toggle);
  await toggle.focus();
  if (!test.closed) {
    await page.keyboard.press('Enter');
    await expect(toggle).toHaveAttribute('aria-expanded', 'true');
    await expect(create).toBeVisible();
    if (surface === 'tenant') await expect(generate).toHaveCount(0);
    if (test.target === 'create' || test.target === 'generate') await page.keyboard.press('Tab');
    if (test.target === 'generate') await page.keyboard.press('Tab');
    if (test.target === 'primary') await page.keyboard.press('Shift+Tab');
    if (test.target === 'textarea') await textarea.focus();
  }
  await expect(targets[test.target]).toBeFocused();
  const before = await state(page);
  if (test.pointer) {
    await textarea.click();
  } else if (test.repeat) {
    await page.keyboard.down('Escape');
    await page.keyboard.down('Escape');
    await page.keyboard.up('Escape');
  } else {
    await page.keyboard.press('Escape');
  }
  await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
  const after = await state(page);
  console.log(label, JSON.stringify({ initialAction, before, after }));
  const dismisses = variant !== 'baseline' && !test.closed && test.target !== 'textarea';
  const expectedExpanded = !(test.closed || test.pointer || dismisses);
  const optionHadFocus = test.target === 'create' || test.target === 'generate';
  assert.equal(after.expanded, String(expectedExpanded), label);
  if (test.pointer) await expect(textarea).toBeFocused();
  else if (dismisses && optionHadFocus) await expect(toggle).toBeFocused();
  else await expect(targets[test.target]).toBeFocused();
  assert.equal(await primary.innerText(), initialAction, label);
  if (test.startGenerate) await expect(heading).toBeVisible();
  else await expect(textarea).toBeVisible();
  assert.deepEqual(after.keys.map(key => key.repeat), test.pointer ? [] : test.repeat ? [false, true] : [false], label);
  assert.ok(after.keys.every(key => key.key === 'Escape' && key.trusted), label);
  if (test.closed || test.target === 'textarea') {
    assert.ok(after.keys.every(key => !key.defaultPrevented), label);
  }
  assert.deepEqual(after.posts, [], label);
  assert.deepEqual(after.submits, [], label);
  assert.equal(after.path, route, label);
}

const failures = [];
for (const engine of [chromium, webkit]) {
  try { await checkBrowser(engine); }
  catch (error) { failures.push(error); }
}
if (failures.length > 0) throw new AggregateError(failures, 'Creation action-menu Escape fixture failed');
