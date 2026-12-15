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
      entry: resolve('tasks/develop/checks/creation_pending_entry.ts'),
      formats: ['iife'], name: 'CreationPending',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://workspace.invalid';
const html = '<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>D090</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');

const draft = 'Synthetic pending creation draft';
const failure = 'Synthetic creation request failed';
const receiptPath = id => '/receipt/created-fixture-receipt-' + id;
const surfaces = ['workspace', 'canonical'];
const actions = ['conceal', 'generate'];
const fixtures = [
  { id: 'second-click' },
  { id: 'second-shortcut', keyboard: true },
  { id: 'failure-retry', retry: true },
];
const modeOnly = process.argv[3] === '--mode-switch';
const openMenuOnly = process.argv[3] === '--open-menu';

async function installTrace(textarea) {
  await textarea.evaluate(input => {
    const form = input.closest('form');
    const submit = form.querySelector('[data-testid="split-button-submit"]');
    const toggle = form.querySelector('[data-testid="split-button-dropdown-toggle"]');
    const submits = [];
    document.addEventListener('submit', event => {
      if (event.target === form) submits.push({
        submitter: event.submitter?.getAttribute('data-testid') ?? null,
        busy: form.getAttribute('aria-busy'),
        disabled: submit.disabled,
      });
    }, true);
    window.pendingTrace = () => ({
      busy: form.getAttribute('aria-busy'),
      submitDisabled: submit.disabled,
      toggleDisabled: toggle.disabled,
      toggleExpanded: toggle.getAttribute('aria-expanded'),
      textareaValue: input.value,
      textareaDisabled: input.disabled,
      connected: form.isConnected,
      activeTag: document.activeElement?.tagName,
      submits: [...submits],
      receiptLinks: [...document.querySelectorAll('main a[href^="/receipt/created-fixture-receipt-"]')]
        .map(link => link.getAttribute('href')),
    });
  });
}
async function state(page) {
  return page.evaluate(() => ({
    ...window.pendingTrace(),
    path: location.pathname,
    posts: [...window.posts],
    succeeded: [...window.succeeded],
    rejected: [...window.rejected],
    navigating: [...window.navigated],
    pending: window.pendingRequestIds(),
    reads: [...window.receiptReads],
    events: [...window.events],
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
    for (const surface of modeOnly ? ['workspace'] : surfaces) {
      for (const action of modeOnly ? ['generate'] : openMenuOnly ? ['conceal'] : actions) {
        const cases = modeOnly ? [{ id: 'mode-switch', modeSwitch: true }]
          : openMenuOnly ? [{ id: 'open-menu', openMenu: true, keyboard: true }] : fixtures;
        for (const test of cases) {
          const label = [variant, engine.name(), surface, action, test.id].join(' ');
          await checkCase(page, { surface, action, test, label });
          assert.deepEqual(await page.evaluate(() => window.creationPendingUnexpectedApi), [], label);
          assert.deepEqual(await page.evaluate(() => window.creationPendingVueErrors), [], label);
          assert.deepEqual(errors, [], label);
        }
      }
    }
  } finally {
    await browser.close();
  }
}
async function checkCase(page, { surface, action, test, label }) {
  const route = surface === 'workspace' ? '/dashboard' : '/';
  await page.goto(origin + route);
  await page.waitForFunction(() => window.creationPendingMounted && window.creationPendingReady());
  const main = page.locator('main');
  const form = main.locator('form').filter({ has: page.getByTestId('split-button-submit') });
  const submit = form.getByTestId('split-button-submit');
  const toggle = form.getByTestId('split-button-dropdown-toggle');
  const textarea = form.locator('textarea');
  const heading = form.locator('#generatedPasswordHeader');
  const createOption = form.getByTestId('split-button-option-create-link');
  const generateOption = form.getByTestId('split-button-option-generate-password');
  const stay = main.getByRole('checkbox', { name: 'Stay on page', exact: true });
  const flushFrame = () => page.evaluate(() =>
    new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
  const settle = (id, success = true) =>
    page.evaluate(({ id, success }) => window.resolveCreationRequest(id, success), { id, success });
  const clickNatively = async button => {
    const box = await button.boundingBox();
    assert.ok(box, label);
    await page.mouse.click(box.x + box.width / 2, box.y + box.height / 2);
  };
  const successVisible = async (id, navigate) => {
    if (navigate) {
      await expect(page).toHaveURL(origin + receiptPath(id));
      await expect(main.getByTestId('receipt-fixture')).toBeVisible();
    } else {
      await expect(main.locator('a[href="' + receiptPath(id) + '"]').first()).toBeVisible();
    }
  };

  await expect(textarea).toBeVisible();
  await stay.check();
  if (action === 'conceal') {
    await textarea.fill(draft);
  } else {
    await toggle.click();
    await generateOption.click();
    await expect(heading).toBeVisible();
    await expect(textarea).toBeHidden();
  }
  await expect(submit).toBeEnabled();
  await expect(form).toHaveAttribute('aria-busy', 'false');
  await installTrace(textarea);
  if (test.openMenu) {
    await toggle.click();
    await expect(generateOption).toBeVisible();
  }
  if (test.keyboard) {
    await submit.focus();
    await page.keyboard.press('Control+Enter');
  } else {
    await submit.click();
  }
  await page.waitForFunction(() => window.posts.length > 0);
  await expect(form).toHaveAttribute('aria-busy', 'true');
  const firstPending = await state(page);
  console.log(label, 'first-pending', JSON.stringify(firstPending));
  assert.deepEqual(firstPending.pending, [1], label);
  assert.equal(firstPending.submits.length, 1, label);
  const endpoint = (surface === 'workspace' ? '/api/v3/secret/' : '/api/v3/guest/secret/') + action;
  const posted = action === 'conceal' ? draft : '';
  assert.deepEqual(firstPending.posts, [{
    id: 1, method: 'POST', path: endpoint, kind: action, ttl: 3600, secret: posted,
  }], label);
  assert.equal(firstPending.submitDisabled, variant !== 'baseline', label);
  assert.equal(firstPending.toggleDisabled, variant !== 'baseline', label);

  let receipts;
  if (test.openMenu) {
    await expect(toggle).toHaveAttribute('aria-expanded', variant === 'baseline' ? 'true' : 'false');
    await settle(1);
    await successVisible(1, false);
    await expect(toggle).toBeEnabled();
    if (await toggle.getAttribute('aria-expanded') === 'true') await toggle.click();
    await toggle.click();
    await expect(generateOption).toBeVisible();
    receipts = [1];
  } else if (test.modeSwitch) {
    await clickNatively(toggle);
    if (variant === 'baseline') {
      await expect(createOption).toBeVisible();
      await createOption.click();
      await expect(textarea).toBeVisible();
    } else {
      await expect(createOption).toHaveCount(0);
      await expect(heading).toBeVisible();
    }
    const afterSwitch = await state(page);
    console.log(label, 'after-mode-attempt', JSON.stringify(afterSwitch));
    assert.deepEqual(afterSwitch.pending, [1], label);
    assert.equal(afterSwitch.posts.length, 1, label);
    await settle(1);
    await successVisible(1, variant !== 'baseline');
    receipts = [1];
  } else if (test.retry) {
    await settle(1, false);
    await expect(page.getByText(failure, { exact: true }).first()).toBeVisible();
    await expect(form).toHaveAttribute('aria-busy', 'false');
    await expect(submit).toBeEnabled();
    await expect(toggle).toBeEnabled();
    await expect(textarea).toHaveValue(posted);
    const failed = await state(page);
    console.log(label, 'failed-settled', JSON.stringify(failed));
    assert.deepEqual(failed.rejected, [1], label);
    assert.deepEqual(failed.pending, [], label);
    assert.deepEqual(failed.receiptLinks, [], label);
    assert.equal(failed.path, route, label);
    await submit.click();
    await page.waitForFunction(() => window.posts.length >= 2);
    await expect(form).toHaveAttribute('aria-busy', 'true');
    assert.deepEqual((await state(page)).pending, [2], label);
    await settle(2);
    await successVisible(2, surface === 'workspace' && action === 'generate');
    receipts = [2];
  } else {
    if (test.keyboard) await page.keyboard.press('Control+Enter');
    else await clickNatively(submit);
    await flushFrame();
    const afterRepeat = await state(page);
    console.log(label, 'after-repeat', JSON.stringify(afterRepeat));
    const duplicate = variant === 'baseline';
    assert.deepEqual(afterRepeat.pending, duplicate ? [1, 2] : [1], label);
    assert.equal(afterRepeat.posts.length, duplicate ? 2 : 1, label);
    assert.equal(afterRepeat.submits.length, duplicate ? 2 : 1, label);
    assert.equal(afterRepeat.busy, 'true', label);
    const navigate = surface === 'workspace' && action === 'generate';
    await settle(1);
    await successVisible(1, navigate);
    await flushFrame();
    const firstSettled = await state(page);
    console.log(label, 'first-settled', JSON.stringify(firstSettled));
    assert.deepEqual(firstSettled.pending, duplicate ? [2] : [], label);
    if (!navigate) assert.equal(firstSettled.busy, 'false', label);
    if (duplicate) {
      await settle(2);
      await successVisible(2, navigate);
    }
    receipts = duplicate ? [1, 2] : [1];
  }
  await flushFrame();
  const final = await state(page);
  console.log(label, 'settled', JSON.stringify(final));
  assert.deepEqual(final.pending, [], label);
  assert.deepEqual(final.succeeded, receipts, label);
  assert.equal(final.textareaValue, '', label);
  assert.equal(final.posts.length, test.retry ? 2 : receipts.length, label);
  assert.ok(final.posts.every(post => post.path === endpoint && post.kind === action && post.secret === posted), label);
  if (final.connected) {
    assert.equal(final.busy, 'false', label);
    assert.equal(final.toggleDisabled, false, label);
  }
}

const failures = [];
for (const engine of [chromium, webkit]) {
  try { await checkBrowser(engine); }
  catch (error) { failures.push(error); }
}
if (failures.length > 0) throw new AggregateError(failures, 'Pending creation request fixture failed');
