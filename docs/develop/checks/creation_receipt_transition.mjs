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
      entry: resolve('tasks/develop/checks/creation_receipt_transition_entry.ts'),
      formats: ['iife'], name: 'CreationReceiptTransition',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://workspace.invalid';
const html = '<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>D092</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');

const cases = [
  { id: 'held-receipt-click', hold: true },
  { id: 'held-receipt-shortcut', hold: true, keyboard: true },
  { id: 'ordinary-workspace-receipt' },
  { id: 'canonical-stay', canonical: true },
  { id: 'aborted-workspace-receipt', hold: true, abort: true },
];
const protectedRoute = variant === 'candidate' || variant === 'combined';
const receiptPath = id => '/receipt/created-fixture-receipt-' + id;

async function installTrace(submit) {
  await submit.evaluate(button => {
    const form = button.closest('form');
    const toggle = form.querySelector('[data-testid="split-button-dropdown-toggle"]');
    const submits = [];
    document.addEventListener('submit', event => {
      if (event.target === form) submits.push({
        submitter: event.submitter?.getAttribute('data-testid') ?? null,
        busy: form.getAttribute('aria-busy'),
        disabled: button.disabled,
      });
    }, true);
    window.receiptTransitionTrace = () => ({
      connected: form.isConnected,
      busy: form.getAttribute('aria-busy'),
      submitDisabled: button.disabled,
      toggleDisabled: toggle.disabled,
      submits: [...submits],
      receiptLinks: [...document.querySelectorAll('main a[href^="/receipt/created-fixture-receipt-"]')]
        .map(link => link.getAttribute('href')),
    });
  });
}
async function state(page) {
  return page.evaluate(() => ({
    ...window.receiptTransitionTrace(),
    path: location.pathname,
    posts: [...window.posts],
    succeeded: [...window.succeeded],
    httpPending: window.pendingRequestIds(),
    routePending: window.pendingRouteIds(),
    routeStarts: [...window.routeStarts],
    navigated: [...window.navigated],
    notification: window.notification(),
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
    for (const test of cases) {
      const label = [variant, engine.name(), test.id].join(' ');
      await checkCase(page, test, label);
      assert.deepEqual(await page.evaluate(() => window.receiptTransitionUnexpectedApi), [], label);
      assert.deepEqual(await page.evaluate(() => window.receiptTransitionVueErrors), [], label);
      assert.deepEqual(errors, [], label);
    }
  } finally {
    await browser.close();
  }
}
async function checkCase(page, test, label) {
  const start = test.canonical ? '/' : '/dashboard';
  await page.goto(origin + start + (test.hold ? '?holdReceipt=1' : ''));
  await page.waitForFunction(() => window.receiptTransitionMounted && window.receiptTransitionReady());
  const main = page.locator('main');
  const form = main.locator('form').filter({ has: page.getByTestId('split-button-submit') });
  const submit = form.getByTestId('split-button-submit');
  const toggle = form.getByTestId('split-button-dropdown-toggle');
  const stay = main.getByRole('checkbox', { name: 'Stay on page', exact: true });
  const result = main.getByTestId('receipt-fixture');
  const recentLink = id => main.locator('a[href="' + receiptPath(id) + '"]').first();
  const success = id => page.evaluate(id => window.resolveCreationRequest(id, true), id);
  const allowRoute = (id, allowed = true) =>
    page.evaluate(({ id, allowed }) => window.resolveReceiptRoute(id, allowed), { id, allowed });
  const waitHttp = id => page.waitForFunction(id => window.pendingRequestIds().includes(id), id);
  const waitRoute = id => page.waitForFunction(id => window.pendingRouteIds().includes(id), id);
  const flushFrame = () => page.evaluate(() =>
    new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
  const arrived = async id => {
    await expect(page).toHaveURL(origin + receiptPath(id));
    await expect(result).toBeVisible();
  };

  await stay.check();
  await toggle.click();
  await form.getByTestId('split-button-option-generate-password').click();
  await expect(submit).toBeEnabled();
  await installTrace(submit);
  await submit.click();
  await waitHttp(1);
  await expect(form).toHaveAttribute('aria-busy', 'true');
  const http = await state(page);
  console.log(label, 'http-pending', JSON.stringify(http));
  assert.deepEqual(http.httpPending, [1], label);
  assert.deepEqual(http.routePending, [], label);
  assert.equal(http.submits.length, 1, label);
  assert.equal(http.submitDisabled, variant !== 'baseline', label);

  await success(1);
  let expectedReceipts = [1];
  if (test.hold) {
    await waitRoute(1);
    await expect(recentLink(1)).toBeVisible();
    await flushFrame();
    const held = await state(page);
    console.log(label, 'route-pending', JSON.stringify(held));
    assert.deepEqual(held.httpPending, [], label);
    assert.deepEqual(held.routePending, [1], label);
    assert.equal(held.path, start, label);
    assert.equal(held.connected, true, label);
    assert.equal(held.busy, protectedRoute ? 'true' : 'false', label);
    assert.equal(held.submitDisabled, protectedRoute, label);
    if (test.abort) {
      await allowRoute(1, false);
      await page.waitForFunction(path => window.navigated.some(entry => entry.to === path && entry.failure !== null),
        receiptPath(1));
      await expect(form).toHaveAttribute('aria-busy', 'false');
      await expect(submit).toBeEnabled();
      const blocked = await state(page);
      console.log(label, 'route-aborted', JSON.stringify(blocked));
      assert.deepEqual(blocked.routePending, [], label);
      assert.equal(blocked.path, start, label);
      assert.equal(blocked.posts.length, 1, label);
      await recentLink(1).click();
      await waitRoute(1);
      await allowRoute(1);
      await arrived(1);
    } else {
      if (test.keyboard) {
        await page.keyboard.press('Control+Enter');
      } else {
        const box = await submit.boundingBox();
        assert.ok(box, label);
        await page.mouse.click(box.x + box.width / 2, box.y + box.height / 2);
      }
      await flushFrame();
      const repeated = await state(page);
      console.log(label, 'after-repeat', JSON.stringify(repeated));
      assert.equal(repeated.posts.length, protectedRoute ? 1 : 2, label);
      assert.equal(repeated.submits.length, protectedRoute ? 1 : 2, label);
      assert.deepEqual(repeated.httpPending, protectedRoute ? [] : [2], label);
      assert.deepEqual(repeated.routePending, [1], label);
      if (protectedRoute) {
        await allowRoute(1);
        await arrived(1);
      } else {
        await success(2);
        await waitRoute(2);
        await expect(recentLink(2)).toBeVisible();
        const overlapping = await state(page);
        console.log(label, 'overlapping-receipts', JSON.stringify(overlapping));
        assert.deepEqual(overlapping.routePending, [1, 2], label);
        await allowRoute(1);
        await page.waitForFunction(path => window.navigated.some(entry => entry.to === path && entry.failure !== null),
          receiptPath(1));
        await allowRoute(2);
        await arrived(2);
        expectedReceipts = [1, 2];
      }
    }
  } else if (test.canonical) {
    await expect(recentLink(1)).toBeVisible();
    await expect(form).toHaveAttribute('aria-busy', 'false');
    await expect(submit).toBeEnabled();
    const firstSettled = await state(page);
    console.log(label, 'first-stay-settled', JSON.stringify(firstSettled));
    assert.deepEqual(firstSettled.routeStarts, [], label);
    assert.equal(firstSettled.path, '/', label);
    await submit.click();
    await waitHttp(2);
    await success(2);
    await expect(recentLink(2)).toBeVisible();
    await expect(form).toHaveAttribute('aria-busy', 'false');
    await expect(submit).toBeEnabled();
    expectedReceipts = [1, 2];
  } else {
    await arrived(1);
  }
  await flushFrame();
  const final = await state(page);
  console.log(label, 'settled', JSON.stringify(final));
  assert.deepEqual(final.httpPending, [], label);
  assert.deepEqual(final.routePending, [], label);
  assert.deepEqual(final.succeeded, expectedReceipts, label);
  assert.equal(final.posts.length, expectedReceipts.length, label);
  assert.equal(final.submits.length, final.posts.length, label);
  assert.equal(final.notification.visible, false, label);
  assert.ok(final.posts.every(post => post.method === 'POST' && post.kind === 'generate' && post.secret === '' &&
    post.path === (test.canonical ? '/api/v3/guest/secret/generate' : '/api/v3/secret/generate')), label);
}

const failures = [];
for (const engine of [chromium, webkit]) {
  try { await checkBrowser(engine); }
  catch (error) { failures.push(error); }
}
if (failures.length > 0) throw new AggregateError(failures, 'Creation receipt-transition fixture failed');
