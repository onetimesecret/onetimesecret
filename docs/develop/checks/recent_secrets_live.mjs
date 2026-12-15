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
      entry: resolve('tasks/develop/checks/recent_secrets_live_entry.ts'),
      formats: ['iife'], name: 'RecentSecretsLive',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://workspace.invalid';
const html = '<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>D078</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');

async function chromiumAX(session, selector) {
  const { root } = await session.send('DOM.getDocument');
  const { nodeId } = await session.send('DOM.querySelector', { nodeId: root.nodeId, selector });
  const { nodes } = await session.send('Accessibility.getPartialAXTree', { nodeId, fetchRelatives: false });
  const item = nodes[0];
  return {
    role: item.role?.value ?? null,
    name: item.name?.value ?? '',
    live: item.properties?.find(property => property.name === 'live')?.value?.value ?? null,
  };
}

for (const engine of [chromium, webkit]) {
  const browser = await engine.launch();
  const page = await browser.newPage({ serviceWorkers: 'block', viewport: { width: 900, height: 800 } });
  const session = engine === chromium ? await page.context().newCDPSession(page) : null;
  const errors = [];
  page.on('pageerror', error => errors.push(error.message));
  try {
    await page.addInitScript(() => { localStorage.clear(); sessionStorage.clear(); });
    await page.route('**/*', async route => {
      const url = new URL(route.request().url());
      if (url.origin === origin) {
        if (url.pathname === '/dashboard' || url.pathname === '/') return route.fulfill({ contentType: 'text/html', body: html });
        if (url.pathname === '/probe.js') return route.fulfill({ contentType: 'text/javascript', body: entry.code });
        if (url.pathname === '/probe.css') return route.fulfill({ contentType: 'text/css', body: css });
        if (/^\/dist\/assets\/[\w.-]+\.woff2$/.test(url.pathname)) {
          return route.fulfill({ path: join(dist, url.pathname.slice(6)), contentType: 'font/woff2' });
        }
      }
      errors.push('Unexpected resource ' + url.pathname);
      return route.abort();
    });
    for (const path of ['/', '/dashboard']) {
      await page.goto(origin + path + '?holdReceipt');
      await page.waitForFunction(() => window.receiptTransitionMounted && window.receiptTransitionReady());
      const selector = 'section[aria-labelledby="recent-secrets-heading"]';
      const section = page.locator(selector);
      const heading = section.locator('h2');
      const live = section.locator(':scope > [aria-live="polite"]');
      const title = (await heading.innerText()).trim();
      await expect(section).toHaveAccessibleName(title);
      await expect(live).toHaveCount(1);
      await live.evaluate(node => { window.initialRecentLiveNode = node; });

      const snapshot = async stage => {
        const markup = await live.evaluate(node => ({
          role: node.getAttribute('role'), polite: node.getAttribute('aria-live'),
          stable: node === window.initialRecentLiveNode,
          links: [...node.querySelectorAll('a[href^="/receipt/"]')].map(link => link.getAttribute('href')),
        }));
        const ax = session ? await chromiumAX(session, selector + ' > [aria-live="polite"]') : null;
        const aria = (await section.ariaSnapshot()).split('\n').slice(0, 12);
        console.log(JSON.stringify({ variant, engine: engine.name(), path, stage, title, markup, ax, aria }));
        assert.equal(markup.role, variant === 'baseline' ? 'region' : null);
        assert.equal(markup.polite, 'polite');
        assert.ok(markup.stable);
        if (ax) {
          assert.equal(ax.live, 'polite');
          assert.equal(ax.name, '');
          if (variant === 'candidate') assert.notEqual(ax.role, 'region');
        }
      };
      await snapshot('initial');
      const submit = page.getByTestId('split-button-submit');
      await submit.locator('xpath=ancestor::form[1]').locator('textarea').fill('Synthetic fixture for the recent list');
      await submit.click();
      await page.waitForFunction(() => window.pendingRequestIds().includes(1));
      await page.evaluate(() => window.resolveCreationRequest(1, true));
      await expect(live.locator('a[href="/receipt/created-fixture-receipt-1"]').first()).toBeVisible();
      await snapshot('created');
      if (path === '/') {
        await section.getByRole('button', { name: 'Dismiss', exact: true }).click();
        await expect(live.locator('a[href^="/receipt/"]')).toHaveCount(0);
        await snapshot('dismissed');
      }
      assert.deepEqual(await page.evaluate(() => window.receiptTransitionUnexpectedApi), []);
      assert.deepEqual(await page.evaluate(() => window.receiptTransitionVueErrors), []);
      assert.equal(await page.evaluate(() => window.posts.length), 1);
      assert.deepEqual(errors, []);
    }
  } finally {
    await browser.close();
  }
}
