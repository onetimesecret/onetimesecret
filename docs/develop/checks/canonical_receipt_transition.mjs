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
      entry: resolve('tasks/develop/checks/canonical_receipt_transition_entry.ts'),
      formats: ['iife'], name: 'CanonicalReceiptTransition',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://workspace.invalid';
const html = '<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>D095</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');

const draft = 'Synthetic first Create Link draft';
const freshDraft = 'Separate fresh Create Link draft';
const receiptPath = id => '/receipt/created-fixture-receipt-' + id;
const protectedRoute = variant === 'candidate' || variant === 'combined';
const cases = [
  { id: 'held-generate-click', hold: true },
  { id: 'held-generate-shortcut', hold: true, shortcut: true },
  { id: 'held-create-empty-click', hold: true, create: true },
  { id: 'held-create-empty-shortcut', hold: true, create: true, shortcut: true },
  { id: 'held-create-new-draft', hold: true, create: true, newDraft: true },
  { id: 'ordinary-canonical-receipt' },
  { id: 'stay-canonical', stay: true },
  { id: 'refused-canonical-receipt', hold: true, abort: true },
  { id: 'branded-create-empty', hold: true, create: true, branded: true },
];

async function attachTrace(textarea) {
  await textarea.evaluate(input => {
    const form = input.closest('form');
    const button = form.querySelector('[data-testid="split-button-submit"]');
    const submits = [];
    document.addEventListener('submit', event => {
      if (event.target === form) submits.push({
        submitter: event.submitter?.getAttribute('data-testid') ?? null,
        busy: form.getAttribute('aria-busy'),
        value: input.value,
      });
    }, true);
    window.canonicalReceiptTrace = () => ({
      formConnected: form.isConnected,
      busy: form.getAttribute('aria-busy'),
      submitDisabled: button.disabled,
      draft: input.value,
      textareaDisabled: input.disabled,
      submits: [...submits],
      receiptLinks: [...document.querySelectorAll('main a[href^="/receipt/created-fixture-receipt-"]')]
        .map(link => link.getAttribute('href')),
    });
  });
}
async function state(page) {
  return page.evaluate(() => ({
    ...window.canonicalReceiptTrace(),
    path: location.pathname,
    posts: [...window.posts],
    succeeded: [...window.succeeded],
    routeStarts: [...window.routeStarts],
    navigated: [...window.navigated],
    httpPending: window.pendingHttpIds(),
    routePending: window.pendingRouteIds(),
    notificationVisible: window.notificationVisible(),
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
        if (url.pathname === '/') return route.fulfill({ contentType: 'text/html; charset=utf-8', body: html });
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
      assert.deepEqual(await page.evaluate(() => window.unexpected), [], label);
      assert.deepEqual(await page.evaluate(() => window.vueErrors), [], label);
      assert.deepEqual(errors, [], label);
    }
  } finally {
    await browser.close();
  }
}
async function checkCase(page, test, label) {
  const query = new URLSearchParams();
  if (test.hold) query.set('holdReceipt', '1');
  if (test.branded) query.set('tenant', '1');
  await page.goto(origin + '/' + (query.size ? '?' + query : ''));
  await page.waitForFunction(() => window.canonicalReceiptMounted);
  const main = page.locator('main');
  const form = main.locator('form').filter({ has: page.getByTestId('split-button-submit') });
  const submit = form.getByTestId('split-button-submit');
  const textarea = form.locator('textarea');
  const stay = main.getByRole('checkbox', { name: 'Stay on page', exact: true });
  const recentLink = id => main.locator('a[href="' + receiptPath(id) + '"]').first();
  const grantHttp = id => page.evaluate(id => window.resolveHttp(id), id);
  const grantRoute = (id, allowed = true) =>
    page.evaluate(({ id, allowed }) => window.resolveRoute(id, allowed), { id, allowed });
  const waitHttp = id => page.waitForFunction(id => window.pendingHttpIds().includes(id), id);
  const waitRoute = id => page.waitForFunction(id => window.pendingRouteIds().includes(id), id);
  const flush = () => page.evaluate(() =>
    new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
  const arrived = async id => {
    await expect(page).toHaveURL(origin + receiptPath(id));
    await expect(main.getByTestId('receipt-fixture')).toBeVisible();
  };
  const repeat = async () => {
    if (test.shortcut) {
      await page.keyboard.press('Control+Enter');
    } else {
      const box = await submit.boundingBox();
      assert.ok(box, label);
      await page.mouse.click(box.x + box.width / 2, box.y + box.height / 2);
    }
    await flush();
  };
  const expectedKind = test.create ? 'conceal' : 'generate';
  const expectedSecrets = [test.create ? draft : ''];

  await expect(textarea).toBeVisible();
  if (test.branded) await expect(stay).toHaveCount(0);
  else if (test.stay) await stay.check();
  else await stay.uncheck();
  if (test.create) await textarea.fill(draft);
  else {
    await form.getByTestId('split-button-dropdown-toggle').click();
    await form.getByTestId('split-button-option-generate-password').click();
    await expect(form.locator('#generatedPasswordHeader')).toBeVisible();
  }
  await expect(submit).toBeEnabled();
  await attachTrace(textarea);
  await submit.click();
  await waitHttp(1);
  await expect(form).toHaveAttribute('aria-busy', 'true');
  const pending = await state(page);
  console.log(label, 'http-pending', JSON.stringify(pending));
  assert.deepEqual(pending.routePending, [], label);
  assert.equal(pending.submitDisabled, variant !== 'baseline', label);
  assert.equal(pending.submits.length, 1, label);

  await grantHttp(1);
  if (test.hold) {
    await waitRoute(1);
    if (test.branded) await expect(recentLink(1)).toHaveCount(0);
    else await expect(recentLink(1)).toBeVisible();
    await flush();
    const held = await state(page);
    console.log(label, 'route-pending', JSON.stringify(held));
    assert.equal(held.path, '/', label);
    assert.equal(held.formConnected, true, label);
    assert.deepEqual(held.httpPending, [], label);
    assert.deepEqual(held.routePending, [1], label);
    assert.equal(held.busy, protectedRoute ? 'true' : 'false', label);
    assert.equal(held.textareaDisabled, protectedRoute, label);
    assert.equal(held.submitDisabled, Boolean(test.create) || protectedRoute, label);
    assert.equal(held.draft, '', label);

    if (test.abort) {
      await grantRoute(1, false);
      await page.waitForFunction(path => window.navigated.some(entry => entry.to === path && entry.failure !== null),
        receiptPath(1));
      await expect(form).toHaveAttribute('aria-busy', 'false');
      await expect(submit).toBeEnabled();
      const blocked = await state(page);
      console.log(label, 'route-refused', JSON.stringify(blocked));
      assert.equal(blocked.path, '/', label);
      assert.deepEqual(blocked.routePending, [], label);
      assert.equal(blocked.posts.length, 1, label);
      await recentLink(1).click();
      await waitRoute(1);
      await grantRoute(1);
      await arrived(1);
    } else {
      await repeat();
      const repeated = await state(page);
      console.log(label, 'empty-or-generate-repeat', JSON.stringify(repeated));
      const repeatedGenerate = !test.create && !protectedRoute;
      assert.equal(repeated.submits.length, repeatedGenerate ? 2 : 1, label);
      assert.equal(repeated.posts.length, repeatedGenerate ? 2 : 1, label);
      assert.deepEqual(repeated.httpPending, repeatedGenerate ? [2] : [], label);
      if (repeatedGenerate) expectedSecrets.push('');

      if (test.newDraft) {
        if (protectedRoute) {
          await expect(textarea).toBeDisabled();
        } else {
          await textarea.fill(freshDraft);
          await expect(submit).toBeEnabled();
          await submit.click();
          await waitHttp(2);
          expectedSecrets.push(freshDraft);
        }
        console.log(label, 'separate-new-draft', JSON.stringify(await state(page)));
      }

      if (expectedSecrets.length === 2) {
        await grantHttp(2);
        await waitRoute(2);
        await expect(recentLink(2)).toBeVisible();
        const twoReceipts = await state(page);
        console.log(label, 'overlapping-receipts', JSON.stringify(twoReceipts));
        assert.deepEqual(twoReceipts.routePending, [1, 2], label);
        await grantRoute(1);
        await page.waitForFunction(path => window.navigated.some(entry => entry.to === path && entry.failure !== null),
          receiptPath(1));
        await grantRoute(2);
        await arrived(2);
      } else {
        await grantRoute(1);
        await arrived(1);
      }
    }
  } else if (test.stay) {
    await expect(recentLink(1)).toBeVisible();
    await expect(form).toHaveAttribute('aria-busy', 'false');
    await expect(submit).toBeEnabled();
    const beforeNext = await state(page);
    console.log(label, 'first-stay-settled', JSON.stringify(beforeNext));
    assert.deepEqual(beforeNext.routeStarts, [], label);
    await submit.click();
    await waitHttp(2);
    await grantHttp(2);
    await expect(recentLink(2)).toBeVisible();
    await expect(form).toHaveAttribute('aria-busy', 'false');
    expectedSecrets.push('');
  } else {
    await arrived(1);
  }

  await flush();
  const final = await state(page);
  console.log(label, 'settled', JSON.stringify(final));
  assert.deepEqual(final.posts, expectedSecrets.map((secret, index) => ({
    id: index + 1, path: '/api/v3/guest/secret/' + expectedKind, kind: expectedKind, ttl: 3600, secret,
  })), label);
  assert.deepEqual(final.succeeded, expectedSecrets.map((_, index) => index + 1), label);
  assert.equal(final.submits.length, expectedSecrets.length, label);
  assert.deepEqual(final.httpPending, [], label);
  assert.deepEqual(final.routePending, [], label);
  assert.equal(final.notificationVisible, false, label);
  if (test.stay) {
    assert.equal(final.path, '/', label);
    assert.deepEqual(final.routeStarts, [], label);
  } else {
    assert.equal(final.formConnected, false, label);
  }
}

const failures = [];
for (const engine of [chromium, webkit]) {
  try { await checkBrowser(engine); }
  catch (error) { failures.push(error); }
}
if (failures.length > 0) throw new AggregateError(failures, 'Canonical receipt-transition fixture failed');
