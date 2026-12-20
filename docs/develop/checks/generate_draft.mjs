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
      entry: resolve('tasks/develop/checks/generate_draft_entry.ts'),
      formats: ['iife'], name: 'GenerateDraft',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://workspace.invalid';
const html = '<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>D089</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');

const surfaces = ['workspace', 'canonical'];
const draft = 'Synthetic Create Link draft';
const fixtures = [
  { id: 'draft-switchback', value: draft, switchBack: true },
  { id: 'draft-generate', value: draft },
  { id: 'draft-generate-keyboard', value: draft, keyboard: true },
  { id: 'empty-switchback', value: '', switchBack: true },
  { id: 'empty-generate', value: '', keyboard: true },
  { id: 'whitespace-generate', value: '   ' },
];
async function installTrace(textarea) {
  await textarea.evaluate(input => {
    const describe = element => ({
      tag: element?.tagName ?? null,
      id: element?.id ?? null,
      testId: element?.getAttribute('data-testid') ?? null,
      text: element?.tagName === 'BUTTON' ? element.innerText.trim() : null,
    });
    const submits = [];
    const focus = [];
    const submit = input.closest('form')?.querySelector('[data-testid="split-button-submit"]');
    document.addEventListener('submit', event => submits.push({
      submitter: describe(event.submitter), focused: describe(document.activeElement),
    }), true);
    document.addEventListener('focusin', event => focus.push(describe(event.target)), true);
    window.generateTrace = () => ({
      active: describe(document.activeElement),
      textareaConnected: input.isConnected,
      textareaValue: input.value,
      submitDisabled: submit?.disabled ?? null,
      submits: [...submits],
      focus: [...focus],
    });
  });
}
async function state(page) {
  return page.evaluate(() => ({
    ...window.generateTrace(),
    path: location.pathname,
    reads: [...window.receiptReads],
    posts: [...window.posts],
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
    for (const surface of surfaces) {
      for (const test of fixtures) {
        const label = [variant, engine.name(), surface, test.id].join(' ');
        const route = surface === 'workspace' ? '/dashboard' : '/';
        await page.goto(origin + route);
        await page.waitForFunction(() => window.generateDraftMounted && window.generateDraftReady());
        const main = page.locator('main');
        const form = main.locator('form').filter({ has: page.getByTestId('split-button-submit') });
        const submit = form.getByTestId('split-button-submit');
        const toggle = form.getByTestId('split-button-dropdown-toggle');
        const create = form.getByTestId('split-button-option-create-link');
        const generate = form.getByTestId('split-button-option-generate-password');
        const textarea = form.locator('textarea');
        const heading = form.locator('#generatedPasswordHeader');
        const stay = main.getByRole('checkbox', { name: 'Stay on page', exact: true });
        const flushFrame = () => page.evaluate(() =>
          new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
        const open = async keyboard => {
          if (keyboard) {
            await toggle.focus();
            await page.keyboard.press('Enter');
          } else {
            await toggle.click();
          }
          await expect(toggle).toHaveAttribute('aria-expanded', 'true');
          await expect(create).toBeVisible();
          await expect(generate).toBeEnabled();
        };
        const switchBack = async () => {
          await open(false);
          await create.click();
          await expect(textarea).toBeVisible();
          await expect(textarea).toHaveValue(test.value);
          await expect(heading).toBeHidden();
        };

        await expect(textarea).toBeVisible();
        await expect(heading).toBeHidden();
        await stay.check();
        if (test.value) await textarea.fill(test.value);
        await expect(textarea).toHaveValue(test.value);
        if (test.value.trim()) await expect(submit).toBeEnabled();
        else await expect(submit).toBeDisabled();
        await installTrace(textarea);
        const initial = await state(page);
        assert.deepEqual(initial.posts, [], label);
        await open(test.keyboard);

        if (test.keyboard) {
          await page.keyboard.press('Tab');
          await expect(create).toBeFocused();
          await page.keyboard.press('Tab');
          await expect(generate).toBeFocused();
          await page.keyboard.press('Enter');
        } else {
          await generate.click();
        }
        await expect(toggle).toHaveAttribute('aria-expanded', 'false');
        await expect(heading).toBeVisible();
        await expect(textarea).toBeHidden();
        await expect(textarea).toHaveValue(test.value);
        const selected = await state(page);
        assert.deepEqual(selected.posts, [], label);
        assert.deepEqual(selected.submits, [], label);
        console.log(label, 'generate-selected', JSON.stringify({ initial, selected }));

        const prevented = variant !== 'baseline' && Boolean(test.value.trim());
        if (prevented) {
          await expect(submit).toBeDisabled();
          assert.equal(await submit.evaluate(button => button.disabled), true, label);
          if (test.keyboard) {
            await page.keyboard.press('Control+Enter');
          } else if (!test.switchBack) {
            const box = await submit.boundingBox();
            await page.mouse.click(box.x + box.width / 2, box.y + box.height / 2);
          }
          await expect(textarea).toHaveValue(test.value);
          await expect(heading).toBeVisible();
        } else {
          await expect(submit).toBeEnabled();
        }

        if (test.switchBack || prevented) {
          await switchBack();
          const final = await state(page);
          console.log(label, 'switched-back', JSON.stringify(final));
          assert.deepEqual(final.posts, [], label);
          assert.deepEqual(final.submits, [], label);
          assert.equal(final.path, route, label);
        } else {
          if (test.keyboard) {
            await submit.focus();
            await page.keyboard.press('Enter');
          } else {
            await submit.click();
          }
          await page.waitForFunction(() => window.posts.length > 0);
          if (surface === 'workspace') {
            await expect(main.getByTestId('receipt-fixture')).toBeVisible();
          } else {
            await expect(textarea).toHaveValue('');
          }
          await flushFrame();
          const final = await state(page);
          console.log(label, 'generated', JSON.stringify(final));
          const endpoint = surface === 'workspace' ? '/api/v3/secret/generate' : '/api/v3/guest/secret/generate';
          assert.equal(final.posts.length, 1, label);
          assert.equal(final.submits.length, 1, label);
          assert.equal(final.submits[0].submitter.testId, 'split-button-submit', label);
          assert.equal(final.posts[0].method, 'POST', label);
          assert.equal(final.posts[0].path, endpoint, label);
          assert.equal(final.posts[0].kind, 'generate', label);
          assert.equal(final.posts[0].ttl, 3600, label);
          if (variant === 'baseline') assert.equal(final.posts[0].secret, test.value, label);
          else assert.ok(final.posts[0].secret === test.value || final.posts[0].secret == null, label);
          assert.equal(final.textareaValue, '', label);
          assert.equal(final.path, surface === 'workspace' ? '/receipt/created-fixture-receipt' : '/', label);
          assert.equal(final.textareaConnected, surface !== 'workspace', label);
        }
        assert.deepEqual(await page.evaluate(() => window.generateDraftUnexpectedApi), [], label);
        assert.deepEqual(await page.evaluate(() => window.generateDraftVueErrors), [], label);
        assert.deepEqual(errors, [], label);
      }
    }
  } finally {
    await browser.close();
  }
}

const failures = [];
for (const engine of [chromium, webkit]) {
  try { await checkBrowser(engine); }
  catch (error) { failures.push(error); }
}
if (failures.length > 0) throw new AggregateError(failures, 'Generate creation draft fixture failed');
