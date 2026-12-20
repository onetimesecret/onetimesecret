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
      entry: resolve('tasks/develop/checks/creation_menu_focus_entry.ts'),
      formats: ['iife'], name: 'CreationMenuFocus',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://workspace.invalid';
const html = '<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>D091</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');

const fixtures = [
  { id: 'enter-generate', choice: 'generate', key: 'Enter' },
  { id: 'space-generate', choice: 'generate', key: 'Space' },
  { id: 'enter-create', choice: 'create', key: 'Enter', startGenerate: true },
  { id: 'space-create', choice: 'create', key: 'Space', startGenerate: true },
  { id: 'escape-option', escape: true },
  { id: 'tab-out', tabOut: true },
  { id: 'outside-click', outside: true },
  { id: 'pointer-generate', pointer: true },
];
const toggleTestId = 'split-button-dropdown-toggle';
async function installTrace(toggle) {
  await toggle.evaluate(button => {
    const group = button.closest('[role="group"]');
    const form = button.closest('form');
    const describe = element => ({
      tag: element?.tagName ?? null,
      testId: element?.getAttribute('data-testid') ?? null,
      role: element?.getAttribute('role') ?? null,
      title: element?.getAttribute('title') ?? null,
      label: element?.getAttribute('aria-label') ?? null,
      id: element?.id || null,
      type: element?.getAttribute('type') ?? null,
      labelText: element?.labels?.[0]?.innerText.trim() ?? null,
      text: ['A', 'BUTTON'].includes(element?.tagName) ? element.innerText.trim() : null,
      insideGroup: group.contains(element),
    });
    const focused = [];
    const keys = [];
    const clicks = [];
    const submits = [];
    document.addEventListener('focusin', event => focused.push(describe(event.target)), true);
    document.addEventListener('keydown', event => {
      keys.push({ key: event.key, target: describe(event.target), trusted: event.isTrusted });
    }, true);
    document.addEventListener('click', event => {
      const target = event.target.closest?.('button');
      if (target && group.contains(target)) {
        clicks.push({ detail: event.detail, target: describe(target), trusted: event.isTrusted });
      }
    }, true);
    document.addEventListener('submit', event => {
      if (event.target === form) submits.push(describe(event.submitter));
    }, true);
    window.creationMenuTrace = () => ({
      active: describe(document.activeElement),
      expanded: button.getAttribute('aria-expanded'),
      keys: [...keys],
      focused: [...focused],
      clicks: [...clicks],
      submits: [...submits],
    });
  });
}
async function state(page) {
  return page.evaluate(() => ({
    ...window.creationMenuTrace(),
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
      const cases = surface === 'tenant'
        ? [{ id: 'capability-create-only', choice: 'create', key: 'Enter', capability: true }]
        : fixtures;
      for (const test of cases) {
        const label = [variant, engine.name(), surface, test.id].join(' ');
        await checkCase(page, { surface, test, label });
        assert.deepEqual(await page.evaluate(() => window.creationMenuUnexpectedApi), [], label);
        assert.deepEqual(await page.evaluate(() => window.creationMenuVueErrors), [], label);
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
  await page.waitForFunction(() => window.creationMenuMounted && window.creationMenuReady());
  const main = page.locator('main');
  const form = main.locator('form').filter({ has: page.getByTestId('split-button-submit') });
  const submit = form.getByTestId('split-button-submit');
  const toggle = form.getByTestId(toggleTestId);
  const create = form.getByTestId('split-button-option-create-link');
  const generate = form.getByTestId('split-button-option-generate-password');
  const textarea = form.locator('textarea');
  const generateHeading = form.locator('#generatedPasswordHeader');
  const flushFrame = () => page.evaluate(() =>
    new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
  const open = async key => {
    await toggle.focus();
    await page.keyboard.press(key);
    await expect(toggle).toHaveAttribute('aria-expanded', 'true');
    await expect(toggle).toBeFocused();
    await expect(create).toBeVisible();
    if (test.capability) await expect(generate).toHaveCount(0);
    else await expect(generate).toBeVisible();
  };
  const reach = async choice => {
    await page.keyboard.press('Tab');
    await expect(create).toBeFocused();
    if (choice === 'generate') {
      await page.keyboard.press('Tab');
      await expect(generate).toBeFocused();
    }
  };
  const mode = async choice => {
    if (choice === 'generate') {
      await expect(generateHeading).toBeVisible();
      await expect(textarea).toBeHidden();
      await expect(submit).toBeEnabled();
    } else {
      await expect(generateHeading).toBeHidden();
      await expect(textarea).toBeVisible();
      await expect(submit).toBeDisabled();
    }
  };

  await expect(textarea).toBeVisible();
  await expect(toggle).toBeEnabled();
  await installTrace(toggle);
  if (test.startGenerate) {
    await open('Enter');
    await reach('generate');
    await page.keyboard.press('Enter');
    await expect(toggle).toHaveAttribute('aria-expanded', 'false');
    await mode('generate');
  }

  if (test.choice) {
    await open(test.key);
    await reach(test.choice);
    const before = await state(page);
    await page.keyboard.press(test.key);
    await expect(toggle).toHaveAttribute('aria-expanded', 'false');
    await mode(test.choice);
    await flushFrame();
    const closed = await state(page);
    await page.keyboard.press('Tab');
    await flushFrame();
    const next = await state(page);
    console.log(label, 'selection', JSON.stringify({ before, closed, next }));
    const selected = closed.clicks.at(-1);
    const optionId = test.choice === 'generate' ? 'split-button-option-generate-password' : 'split-button-option-create-link';
    assert.equal(before.active.testId, optionId, label);
    assert.equal(selected.target.testId, optionId, label);
    assert.equal(selected.detail, 0, label);
    assert.equal(selected.trusted, true, label);
    if (variant === 'baseline') assert.equal(closed.active.tag, 'BODY', label);
    else {
      assert.equal(closed.active.testId, toggleTestId, label);
      assert.equal(next.active.insideGroup, false, label);
    }
  } else if (test.escape) {
    await open('Enter');
    await reach('create');
    await page.keyboard.press('Escape');
    await flushFrame();
    const afterEscape = await state(page);
    console.log(label, 'escape', JSON.stringify(afterEscape));
    await expect(toggle).toHaveAttribute('aria-expanded', 'true');
    await expect(create).toBeFocused();
    await page.keyboard.press('Shift+Tab');
    await expect(toggle).toBeFocused();
    await page.keyboard.press('Enter');
    await expect(toggle).toHaveAttribute('aria-expanded', 'false');
    await expect(toggle).toBeFocused();
  } else if (test.tabOut) {
    await open('Enter');
    await reach('generate');
    await page.keyboard.press('Tab');
    await flushFrame();
    const next = await state(page);
    console.log(label, 'tab-out', JSON.stringify(next));
    assert.equal(next.active.insideGroup, false, label);
    await expect(toggle).toHaveAttribute('aria-expanded', 'true');
    await page.keyboard.press('Shift+Tab');
    await expect(generate).toBeFocused();
  } else if (test.outside) {
    await open('Enter');
    await reach('generate');
    await textarea.click();
    await expect(toggle).toHaveAttribute('aria-expanded', 'false');
    await expect(textarea).toBeFocused();
    console.log(label, 'outside', JSON.stringify(await state(page)));
  } else if (test.pointer) {
    await toggle.click();
    await expect(toggle).toHaveAttribute('aria-expanded', 'true');
    await generate.click();
    await expect(toggle).toHaveAttribute('aria-expanded', 'false');
    await mode('generate');
    await expect(toggle).not.toBeFocused();
    const current = await state(page);
    assert.equal(current.clicks.at(-1).detail, 1, label);
    console.log(label, 'pointer', JSON.stringify(current));
  }
  const final = await state(page);
  assert.deepEqual(final.posts, [], label);
  assert.deepEqual(final.submits, [], label);
  assert.equal(final.path, route, label);
}

const failures = [];
for (const engine of [chromium, webkit]) {
  try { await checkBrowser(engine); }
  catch (error) { failures.push(error); }
}
if (failures.length > 0) throw new AggregateError(failures, 'Creation action-menu focus fixture failed');
