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
      entry: resolve('tasks/develop/checks/narrow_creation_entry.ts'),
      formats: ['iife'], name: 'NarrowCreation',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://hero.invalid';
const html = '<!doctype html><html><head><meta name="viewport" content="width=device-width, initial-scale=1"><title>D065</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');

const fixtures = [
  ...[320, 335, 336, 351, 352, 375, 768].map(width => ({ width, surface: 'tenant', logo: true })),
  { width: 320, surface: 'tenant', logo: false },
  { width: 320, surface: 'tenant-direct', logo: true },
  { width: 320, surface: 'tenant-direct', logo: false },
  { width: 375, surface: 'tenant-direct', logo: true },
  ...[320, 375, 768].map(width => ({ width, surface: 'canonical' })),
  ...[320, 375, 768].map(width => ({ width, surface: 'incoming', logo: true })),
];
const german = process.argv[3] === '--german';
const selected = german ? fixtures.filter(test => test.width === 320 && test.surface === 'tenant' && test.logo)
  : process.argv[3] === '--controls' ? fixtures.filter(test => test.width === 320) : fixtures;
const asset = '<svg xmlns="http://www.w3.org/2000/svg" width="180" height="80"><rect width="180" height="80" fill="#123456"/></svg>';

async function geometry(form) {
  return form.evaluate(el => {
    window.scrollTo(0, window.scrollY);
    const rect = node => {
      const { left, right, width, height } = node.getBoundingClientRect();
      return { left, right, width, height };
    };
    const wrapper = el.parentElement;
    const parent = wrapper.parentElement;
    const content = rect(parent);
    const style = getComputedStyle(parent);
    content.left += parseFloat(style.paddingLeft || '0');
    content.right -= parseFloat(style.paddingRight || '0');
    content.width = content.right - content.left;
    return {
      viewport: document.documentElement.clientWidth, scrollWidth: document.documentElement.scrollWidth,
      parent: content, wrapper: rect(wrapper), form: rect(el), minimum: getComputedStyle(wrapper).minWidth,
      controls: [...el.querySelectorAll('textarea, input, select, button')].filter(item => item.getClientRects().length)
        .map(item => ({ id: item.getAttribute('data-testid') || item.id,
          name: item.getAttribute('aria-label') || item.labels?.[0]?.textContent?.trim() || item.textContent.trim(),
          ...rect(item) })),
    };
  });
}
async function checkBrowser(engine) {
  const browser = await engine.launch();
  const page = await browser.newPage({
    serviceWorkers: 'block', colorScheme: 'light', viewport: { width: 320, height: 670 },
  });
  const errors = [];
  page.on('pageerror', error => errors.push(error.message));
  try {
    await page.addInitScript(() => {
      localStorage.clear();
      sessionStorage.clear();
    });
    await page.route('**/*', async route => {
      const url = new URL(route.request().url());
      if (url.origin === origin) {
        if (url.pathname === '/show') return route.fulfill({ contentType: 'text/html', body: html });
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
      const query = new URLSearchParams({ surface: test.surface });
      if (test.logo) query.set('logo', '1');
      if (german) query.set('german', '1');
      const label = [variant, engine.name(), test.surface, test.width, test.logo ? 'logo' : 'no-logo', ...(german ? ['de'] : [])].join(' ');
      const incoming = test.surface === 'incoming';
      await page.setViewportSize({ width: test.width, height: 670 });
      await page.goto(origin + '/show?' + query);
      await page.waitForFunction(() => !!window.narrowFormApi);
      await page.evaluate(() => document.fonts.ready);
      const form = page.getByTestId(incoming ? 'incoming-form' : 'secret-form');
      const textarea = form.getByTestId('secret-content-input');
      await expect(form).toBeVisible();
      if (test.surface !== 'canonical') {
        await expect(page.locator('img[alt="Acme Corp"]')).toHaveCount(test.logo ? 1 : 0);
      }
      await expect(textarea).toHaveAccessibleName(/\S/);
      const initial = await geometry(form);
      assert.equal(initial.viewport, test.width, label);
      if (test.surface.startsWith('tenant')) {
        assert.equal(initial.parent.left, (test.width <= 544 ? 16 : (test.width - 576) / 2 + 16), label);
        if (variant === 'baseline') assert.equal(initial.wrapper.width, Math.max(initial.parent.width, 320), label);
        else {
          assert.equal(initial.wrapper.left, initial.parent.left, label);
          assert.equal(initial.wrapper.right, initial.parent.right, label);
        }
      }
      const fit = (record) => {
        assert.equal(record.scrollWidth, record.viewport, label);
        assert.ok(record.controls.every(item => item.left >= -0.5 && item.right <= record.viewport + 0.5), label);
      };
      if (variant !== 'baseline' || !test.surface.startsWith('tenant')) fit(initial);
      let active;
      let panel;
      let submitted;
      let actionCopy;
      const interact = test.width === 320 || test.width === 375;
      if (incoming && interact) {
        const recipient = form.getByTestId('incoming-recipient-trigger');
        await expect(recipient).toHaveAccessibleName(/\S/);
        await recipient.click();
        await form.getByRole('option', { name: 'Sample Recipient' }).click();
        await expect(recipient).toContainText('Sample Recipient');
        await textarea.fill('Sample incoming content');
        await expect(textarea).toBeFocused();
        active = await geometry(form);
        fit(active);
        await textarea.fill('');
      } else if (!incoming && interact) {
        const passphrase = form.getByTestId('secret-passphrase-input');
        await expect(passphrase).toHaveAccessibleName(/\S/);
        await passphrase.fill('sample-passphrase');
        const reveal = form.getByTestId('secret-toggle-passphrase');
        await expect(reveal).toHaveAccessibleName(/\S/);
        await reveal.click();
        await expect(passphrase).toHaveAttribute('type', 'text');
        await reveal.click();
        await expect(passphrase).toHaveAttribute('type', 'password');
        const ttl = form.getByTestId('secret-ttl-select');
        await expect(ttl).toHaveAccessibleName(/\S/);
        await ttl.selectOption('60');
        const advanced = form.getByTestId('secret-advanced-options-toggle');
        await advanced.click();
        await expect(advanced).toHaveAttribute('aria-expanded', 'true');
        const markdown = form.getByRole('switch');
        await expect(markdown).toHaveAccessibleName(/\S/);
        await markdown.click();
        await expect(markdown).toHaveAttribute('aria-checked', 'true');
        await advanced.click();
        await expect(form.getByTestId('secret-advanced-options-summary')).toBeVisible();
        const actions = form.getByTestId('split-button-dropdown-toggle');
        const hasActions = await actions.count();
        const canGenerate = test.surface === 'canonical';
        const generate = canGenerate && test.width === 320;
        if (hasActions) {
          await actions.click();
          const dropdown = form.locator('#split-button-dropdown');
          await expect(dropdown).toBeVisible();
          panel = await dropdown.evaluate(el => {
            const { left, right, width } = el.getBoundingClientRect();
            return { left, right, width };
          });
          await expect(form.getByTestId('split-button-option-generate-password')).toHaveCount(canGenerate ? 1 : 0);
          if (variant !== 'baseline') assert.ok(panel.left >= 0 && panel.right <= test.width, label);
          const option = form.getByTestId(generate ? 'split-button-option-generate-password' : 'split-button-option-create-link');
          await option.click();
        }
        if (generate) await expect(textarea).toBeHidden();
        else {
          await textarea.fill('Synthetic test note');
          await expect(textarea).toBeFocused();
          await expect(textarea).toHaveValue('Synthetic test note');
        }
        active = await geometry(form);
        if (variant !== 'baseline' || !test.surface.startsWith('tenant')) fit(active);
        if (german) {
          actionCopy = await form.getByTestId('split-button-submit').evaluate(el => {
            const label = [...el.querySelectorAll('span')].find(node => node.childNodes.length === 1 && node.firstChild.nodeType === Node.TEXT_NODE && node.textContent.trim());
            const range = document.createRange();
            range.selectNodeContents(label);
            const action = el.getBoundingClientRect();
            const labelBox = range.getBoundingClientRect();
            return {
              label: label.textContent.trim(),
              left: labelBox.left,
              right: labelBox.right,
              actionLeft: action.left,
              actionRight: action.right,
            };
          });
          assert.ok(actionCopy.left >= actionCopy.actionLeft && actionCopy.right <= actionCopy.actionRight, label);
        }
        if ((test.surface === 'tenant' && test.width === 320 && test.logo) || generate) {
          const submit = form.getByTestId('split-button-submit');
          await expect(submit).toBeEnabled();
          await expect(submit).toHaveAccessibleName(/\S/);
          await submit.click();
          await expect(page).toHaveURL(origin + '/receipt/receipt-sample');
          const post = await page.evaluate(() => window.narrowFormApi.filter(request => request.method === 'post'));
          assert.deepEqual(post.map(request => request.path),
            ['/api/v3/guest/secret/' + (generate ? 'generate' : 'conceal')], label);
          const { path, body } = post[0];
          assert.equal(path, '/api/v3/guest/secret/' + (generate ? 'generate' : 'conceal'), label);
          assert.equal(body.secret.passphrase, 'sample-passphrase', label);
          assert.equal(body.secret.ttl, 60, label);
          assert.equal(body.secret.share_domain, generate ? 'app.example' : 'vault.example', label);
          if (!generate) {
            assert.equal(body.secret.secret, 'Synthetic test note', label);
            assert.equal(body.secret.display_type, 'markdown', label);
          }
          submitted = { path, ttl: body.secret.ttl, shareDomain: body.secret.share_domain,
            displayType: body.secret.display_type };
        } else if (!generate) await textarea.fill('');
      }
      assert.deepEqual(await page.evaluate(() => window.narrowFormUnexpectedApi), [], label);
      assert.deepEqual(errors, [], label);
      console.log(label, JSON.stringify({ initial, active, panel, submitted, actionCopy }));
    }
  } finally {
    await browser.close();
  }
}
for (const engine of [chromium, webkit]) await checkBrowser(engine);
