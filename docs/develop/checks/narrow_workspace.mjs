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
      entry: resolve('tasks/develop/checks/narrow_workspace_entry.ts'),
      formats: ['iife'], name: 'NarrowWorkspace',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://workspace.invalid';
const html = '<!doctype html><html><head><meta name="viewport" content="width=device-width, initial-scale=1"><title>D068</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');

const fixtures = [
  ...[320, 335, 351, 352, 375, 383, 384, 1024].map(width => ({ width })),
  ...[320, 375, 1024].map(width => ({ width, tenant: true })),
  { width: 320, sidebar: true },
  { width: 1024, sidebar: true },
];
const selected = process.argv[3] === '--controls' ? fixtures.filter(test => test.width === 320) : fixtures;
const sizingOnly = process.argv[3] === '--sizing';
const asset = '<svg xmlns="http://www.w3.org/2000/svg" width="180" height="80"><rect width="180" height="80" fill="#123456"/></svg>';

async function geometry(form) {
  return form.evaluate(el => {
    window.scrollTo(0, window.scrollY);
    const bounds = node => {
      const { left, right, width, height } = node.getBoundingClientRect();
      const style = getComputedStyle(node);
      return { left, right, width, height, minWidth: style.minWidth };
    };
    const main = el.closest('main');
    const dashboard = main.firstElementChild;
    const wrapper = el.parentElement;
    const padding = getComputedStyle(dashboard);
    const d = bounds(dashboard);
    const dashboardContent = {
      left: d.left + parseFloat(padding.paddingLeft),
      right: d.right - parseFloat(padding.paddingRight),
    };
    return {
      viewport: document.documentElement.clientWidth, scrollWidth: document.documentElement.scrollWidth,
      main: bounds(main), dashboard: d, dashboardContent, wrapper: bounds(wrapper), form: bounds(el),
      controls: [...el.querySelectorAll('textarea, input, select, button')].filter(item => item.getClientRects().length)
        .map(item => ({ id: item.getAttribute('data-testid') || item.id || item.localName,
          name: item.getAttribute('aria-label') || item.labels?.[0]?.textContent?.trim() || item.textContent.trim(),
          ...bounds(item) })),
      nav: [...document.querySelectorAll('header button[data-testid]')].filter(item => item.getClientRects().length)
        .map(item => ({ id: item.getAttribute('data-testid'), ...bounds(item) })),
      sidebar: [...document.querySelectorAll('aside')].filter(item => item.getClientRects().length).map(bounds),
    };
  });
}
async function minWidthControls(form) {
  return form.evaluate(el => {
    const dashboard = el.closest('main').firstElementChild;
    const wrapper = el.parentElement;
    const values = () => ({
      documentWidth: document.documentElement.scrollWidth,
      dashboardRight: dashboard.getBoundingClientRect().right,
      formRight: el.getBoundingClientRect().right,
    });
    const before = values();
    dashboard.style.minWidth = '0';
    const dashboardOnly = values();
    dashboard.style.removeProperty('min-width');
    wrapper.style.minWidth = '0';
    const wrapperOnly = values();
    dashboard.style.minWidth = '0';
    const both = values();
    dashboard.style.removeProperty('min-width');
    wrapper.style.removeProperty('min-width');
    return { before, dashboardOnly, wrapperOnly, both, restored: values() };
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
    for (const test of selected) {
      const query = new URLSearchParams();
      if (test.tenant) query.set('tenant', '1');
      if (test.sidebar) query.set('sidebar', '1');
      const label = [variant, engine.name(), test.tenant ? 'tenant' : 'canonical',
        test.width, test.sidebar ? 'sidebar' : 'dashboard'].join(' ');
      await page.setViewportSize({ width: test.width, height: 670 });
      await page.goto(origin + '/dashboard?' + query);
      await page.waitForFunction(() => window.narrowWorkspaceMounted);
      await page.evaluate(() => document.fonts.ready);
      const form = page.locator('main form').filter({ has: page.getByTestId('split-button-submit') });
      const textarea = form.locator('textarea');
      const recipient = form.locator('#workspace-recipient');
      const markdown = page.getByTestId('secret-markdown-toggle');
      const menu = page.getByTestId('user-menu-trigger');
      const domainControl = page.getByTestId('domain-context-switcher-trigger');
      await expect(form).toBeVisible();
      await expect(textarea).toHaveAccessibleName(/\S/);
      await expect(recipient).toHaveAccessibleName(/\S/);
      await expect(markdown).toHaveAccessibleName(/\S/);
      await expect(menu).toHaveAccessibleName(/\S/);
      await expect(domainControl).toHaveAccessibleName(/\S/);
      await expect(page.getByTestId('org-scope-switcher-trigger')).toHaveCount(test.tenant ? 0 : 1);
      const initial = await geometry(form);
      assert.equal(initial.viewport, test.width, label);
      if (variant === 'baseline') {
        assert.equal(initial.dashboard.width, Math.max(initial.main.width, 320), label);
        assert.equal(initial.wrapper.width,
          Math.max(initial.dashboardContent.right - initial.dashboardContent.left, 320), label);
      } else {
        assert.equal(initial.dashboard.left, initial.main.left, label);
        assert.equal(initial.dashboard.right, initial.main.right, label);
        assert.equal(initial.wrapper.left, initial.dashboardContent.left, label);
        assert.equal(initial.wrapper.right, initial.dashboardContent.right, label);
      }
      assert.equal(initial.sidebar.length, test.sidebar && test.width >= 768 ? 1 : 0, label);
      if (test.sidebar && test.width < 768) await expect(page.getByRole('heading', { name: 'Quick Stats' })).toBeVisible();
      const fit = (shape) => {
        assert.equal(shape.scrollWidth, shape.viewport, label);
        for (const c of [...shape.controls, ...shape.nav]) {
          assert.ok(c.left >= -0.5 && c.right <= shape.viewport + 0.5, label);
        }
      };
      if (variant !== 'baseline') fit(initial);
      let controls;
      let privacy;
      let dropdown;
      let composed;
      let generated;
      let domainPopup;
      if (test.width === 320 && !test.tenant && !test.sidebar && variant === 'baseline') {
        controls = await minWidthControls(form);
        assert.deepEqual(controls.restored, controls.before, label);
        assert.ok(controls.dashboardOnly.documentWidth > test.width, label);
        assert.ok(controls.wrapperOnly.documentWidth > test.width, label);
        assert.equal(controls.both.documentWidth, test.width, label);
      }
      if (!sizingOnly && (test.width === 320 || test.width === 375)) {
        await menu.click();
        await expect(page.getByTestId('header-dashboard-link')).toHaveAttribute('href', '/dashboard');
        await menu.click();
        await expect(menu).toHaveAttribute('aria-expanded', 'false');
        if (!test.tenant) {
          const org = page.getByTestId('org-scope-switcher-trigger');
          await org.click();
          await expect(page.getByTestId('org-menu-item-org_sample')).toContainText('Sample Workspace');
          await page.getByRole('heading', { name: /receipts/i }).click();
          await expect(org).toHaveAttribute('aria-expanded', 'false');
        }
        if (test.width === 320 && !test.sidebar) {
          await domainControl.click();
          const popup = page.getByTestId('domain-context-switcher-dropdown');
          await expect(popup).toBeVisible();
          await expect.poll(() => popup.evaluate(el =>
            Math.abs(el.offsetWidth - el.getBoundingClientRect().width))).toBeLessThan(0.1);
          domainPopup = await popup.evaluate(el => {
            window.scrollTo(0, window.scrollY);
            const { left, right, width } = el.getBoundingClientRect();
            return { left, right, width, documentWidth: document.documentElement.scrollWidth };
          });
          await page.getByRole('heading', { name: /receipts/i }).click();
          await expect(domainControl).toHaveAttribute('aria-expanded', 'false');
        }
        const privacyButton = page.getByRole('button', { name: /privacy options/i });
        await privacyButton.click();
        const sheet = page.getByRole('dialog');
        const ttl = sheet.locator('#sheet-ttl-select');
        await expect(ttl).toBeVisible();
        const passphrase = sheet.locator('#sheet-passphrase-input');
        await expect(ttl).toHaveAccessibleName(/\S/);
        await expect(passphrase).toHaveAccessibleName(/\S/);
        await ttl.selectOption('60');
        await passphrase.fill('sample-passphrase');
        await sheet.getByRole('button', { name: /show passphrase/i }).click();
        await expect(passphrase).toHaveAttribute('type', 'text');
        await sheet.getByRole('button', { name: /hide passphrase/i }).click();
        await expect(passphrase).toHaveAttribute('type', 'password');
        privacy = await ttl.evaluate(input => {
          const el = input.closest('[id^="headlessui-dialog-panel"]');
          const { left, right, width } = el.getBoundingClientRect();
          return { left, right, width };
        });
        assert.ok(privacy.left >= 0 && privacy.right <= test.width, label);
        await sheet.getByRole('button', { name: 'Done' }).click();
        await expect(ttl).toBeHidden();

        await markdown.click();
        await expect(markdown).toHaveAttribute('aria-checked', 'true');
        await textarea.fill('**Synthetic** test note');
        await expect(textarea).toBeFocused();
        await expect(textarea).toHaveValue('**Synthetic** test note');
        await recipient.fill('recipient@example.invalid');
        await expect(recipient).toHaveValue('recipient@example.invalid');
        composed = await geometry(form);
        if (variant !== 'baseline') fit(composed);
        await textarea.fill('');
        const toggle = form.getByTestId('split-button-dropdown-toggle');
        await toggle.click();
        const panel = form.locator('#split-button-dropdown');
        await expect(panel).toBeVisible();
        dropdown = await panel.evaluate(el => {
          const { left, right, width } = el.getBoundingClientRect();
          return { left, right, width, placement: el.dataset.placement };
        });
        if (variant !== 'baseline') assert.ok(dropdown.left >= 0 && dropdown.right <= test.width, label);
        await form.getByTestId('split-button-option-generate-password').click();
        await expect(textarea).toBeHidden();
        await expect(markdown).toHaveCount(0);
        await expect(recipient).toBeVisible();
        await expect(recipient).toHaveValue('recipient@example.invalid');
        await expect(form.getByTestId('split-button-submit')).toHaveAccessibleName(/generate/i);
        generated = await geometry(form);
        if (variant !== 'baseline') fit(generated);
        await toggle.click();
        await form.getByTestId('split-button-option-create-link').click();
        await expect(textarea).toBeVisible();
        await expect(markdown).toHaveAttribute('aria-checked', 'true');
      }
      assert.deepEqual(await page.evaluate(() => window.narrowWorkspaceUnexpectedApi), [], label);
      assert.deepEqual(errors, [], label);
      console.log(label, JSON.stringify({ initial, controls, domainPopup, privacy, dropdown, composed, generated }));
    }
  } finally {
    await browser.close();
  }
}
for (const engine of [chromium, webkit]) await checkBrowser(engine);
