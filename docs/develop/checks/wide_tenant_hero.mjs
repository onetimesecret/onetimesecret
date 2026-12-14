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
assert.ok(['baseline', 'combined'].includes(variant), 'Specify baseline or combined');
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
      entry: resolve('tasks/develop/checks/wide_tenant_hero_entry.ts'),
      formats: ['iife'], name: 'WideTenantHero',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://hero.invalid';
const html = '<!doctype html><html><head><meta name="viewport" content="width=device-width, initial-scale=1"><title>D063</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');

const fixtures = [
  ...[320, 768].flatMap(width => ['header', 'homepage', 'linked', 'unlinked'].flatMap(surface => [
    { width, surface, id: 'ordinary' },
    { width, surface, id: 'wide' },
  ])),
  { width: 320, surface: 'header', id: 'mixed', darkWide: true },
  { width: 320, surface: 'homepage', id: 'absent', absent: true },
  ...[335, 336, 375].map(width => ({ width, surface: 'homepage', id: 'ordinary' })),
  { width: 320, surface: 'linked', id: 'wide-wrappable-title', title: true },
  { width: 320, surface: 'unlinked', id: 'wide-wrappable-title', title: true },
  { width: 320, surface: 'linked', id: 'ordinary-long-token', title: true, longToken: true },
  { width: 320, surface: 'unlinked', id: 'ordinary-long-token', title: true, longToken: true },
  { width: 320, surface: 'unlinked', id: 'absent', absent: true, title: true },
];
const selected = process.argv[3] === '--followup'
  ? fixtures.filter(test => (test.surface === 'header' && test.width === 320) ||
      (test.surface === 'homepage' && test.width < 400))
  : process.argv[3] === '--width-control'
    ? fixtures.filter(test => test.surface === 'header' && test.width === 320 && test.id === 'wide')
    : fixtures;
function imageFor(path) {
  const width = path.includes('wide') ? 1200 : 180;
  const fill = path.includes('dark') ? '#fbbf24' : '#123456';
  return '<svg xmlns="http://www.w3.org/2000/svg" width="' + width + '" height="80"><rect width="100%" height="100%" fill="' + fill + '"/></svg>';
}
async function checkBrowser(engine) {
  const browser = await engine.launch();
  const page = await browser.newPage({ serviceWorkers: 'block', colorScheme: 'light', viewport: { width: 320, height: 670 } });
  const errors = [];
  page.on('pageerror', error => errors.push(error.message));
  try {
    await page.route('**/*', async route => {
      const url = new URL(route.request().url());
      if (url.origin === origin) {
        if (url.pathname === '/show') return route.fulfill({ contentType: 'text/html', body: html });
        if (url.pathname === '/probe.js') return route.fulfill({ contentType: 'text/javascript', body: entry.code });
        if (url.pathname === '/probe.css') return route.fulfill({ contentType: 'text/css', body: css });
        if (/^\/dist\/assets\/[\w.-]+\.woff2$/.test(url.pathname)) {
          return route.fulfill({ path: join(dist, url.pathname.slice(6)), contentType: 'font/woff2' });
        }
        if (/^\/(?:light|dark)-(?:wide|ordinary)\.svg$/.test(url.pathname)) {
          return route.fulfill({ contentType: 'image/svg+xml', body: imageFor(url.pathname) });
        }
      }
      errors.push('Unexpected resource ' + url.pathname);
      return route.abort();
    });

    for (const test of selected) {
      const query = new URLSearchParams({ surface: test.surface });
      const suffix = test.id.includes('wide') ? 'wide.svg' : 'ordinary.svg';
      if (!test.absent) {
        query.set('light', '/light-' + suffix);
        query.set('dark', '/dark-' + (test.darkWide ? 'wide.svg' : suffix));
      }
      if (test.title) query.set('title', '1');
      if (test.longToken) query.set('longToken', '1');
      await page.setViewportSize({ width: test.width, height: 670 });
      await page.goto(origin + '/show?' + query);
      await page.waitForFunction(() => window.wideTenantHeroMounted === true);
      await page.evaluate(() => document.fonts.ready);
      const root = page.locator('#surface');
      const image = root.locator('img[alt="Acme Corp"]:visible');
      const link = root.getByRole('link', { name: 'Acme Corp' });
      const linked = !test.absent && ['header', 'linked'].includes(test.surface);
      const href = test.surface === 'header' ? '/' : '/welcome';
      await expect(link).toHaveCount(linked ? 1 : 0);
      if (linked) await expect(link).toHaveAttribute('href', href);
      if (test.surface === 'header') {
        await expect(root.getByTestId('branded-signup-link')).toBeVisible();
        await expect(root.getByTestId('branded-signin-link')).toBeVisible();
      }
      if (test.title) await expect(root.locator('p').first()).toHaveText('Sample subtitle');

      for (const dark of [false, true]) {
        const label = [variant, engine.name(), test.surface, test.width, test.id, dark ? 'dark' : 'light'].join(' ');
        await page.evaluate(value => document.documentElement.classList.toggle('dark', value), dark);
        await expect(image).toHaveCount(test.absent ? 0 : 1);
        if (!test.absent) {
          await expect.poll(() => image.evaluate(el => el.complete && el.naturalWidth > 0)).toBe(true);
          await expect(image).toHaveAttribute('src', dark ? origin + query.get('dark') : query.get('light'));
        }
        const measured = await page.evaluate(() => {
          window.scrollTo(0, 0);
          const bounds = el => {
            const { x, y, width, height } = el.getBoundingClientRect();
            return { x, y, width, height, right: x + width, left: x };
          };
          const surface = document.querySelector('#surface');
          const img = [...surface.querySelectorAll('img[alt="Acme Corp"]')].find(el => el.getBoundingClientRect().width > 0);
          const h1 = surface.querySelector('h1');
          let actualImage;
          if (img) {
            const fit = getComputedStyle(img).objectFit;
            const rect = bounds(img);
            const scale = Math.min(rect.width / img.naturalWidth, rect.height / img.naturalHeight);
            actualImage = {
              ...rect, intrinsic: [img.naturalWidth, img.naturalHeight], fit,
              fitted: fit === 'contain' ? [img.naturalWidth * scale, img.naturalHeight * scale] : [rect.width, rect.height],
            };
          }
          const navLinks = [...surface.querySelectorAll('nav a')];
          const overlaps = actualImage ? navLinks.flatMap(nav => {
            const navBox = bounds(nav);
            const left = Math.max(navBox.left, actualImage.left);
            const right = Math.min(navBox.right, actualImage.right);
            const top = Math.max(navBox.y, actualImage.y);
            const bottom = Math.min(navBox.y + navBox.height, actualImage.y + actualImage.height);
            if (left >= right || top >= bottom) return [];
            const target = document.elementFromPoint((left + right) / 2, (top + bottom) / 2);
            const [paintWidth, paintHeight] = actualImage.fitted;
            const paintLeft = actualImage.left + (actualImage.width - paintWidth) / 2;
            const paintTop = actualImage.y + (actualImage.height - paintHeight) / 2;
            return [{ nav: nav.getAttribute('href'), width: right - left, height: bottom - top,
              paintOverlaps: right > paintLeft && left < paintLeft + paintWidth &&
                bottom > paintTop && top < paintTop + paintHeight,
              hit: target?.closest('a')?.getAttribute('href') }];
          }) : [];
          const viewport = document.documentElement.clientWidth;
          const outliers = [...surface.querySelectorAll('*')].flatMap(el => {
            const box = bounds(el);
            if (box.width === 0 || (box.left >= -0.5 && box.right <= viewport + 0.5)) return [];
            return [{ tag: el.localName, id: el.id, testid: el.getAttribute('data-testid'),
              classes: el.getAttribute('class')?.slice(0, 110), left: box.left, right: box.right }];
          }).slice(0, 10);
          return {
            documentWidth: document.documentElement.scrollWidth,
            viewport: document.documentElement.clientWidth, surface: bounds(surface),
            image: actualImage, wrapper: img && bounds(img.parentElement),
            logoRow: img && bounds(img.parentElement.parentElement),
            heading: h1 && { ...bounds(h1), scrollWidth: h1.scrollWidth },
            nav: navLinks.map(bounds), overlaps, outliers,
          };
        });
        assert.equal(measured.viewport, test.width, label);
        if (measured.image) {
          const expectedHeight = test.width < 640 ? 64 : 80;
          assert.equal(measured.image.height, expectedHeight, label);
          const [width, height] = measured.image.fitted;
          assert.ok(Math.abs(width / height - measured.image.intrinsic[0] / measured.image.intrinsic[1]) < 0.05, label);
          for (const box of [measured.image, measured.wrapper]) {
            assert.ok(box.width > 0 && box.left >= measured.logoRow.left - 0.5 && box.right <= measured.logoRow.right + 0.5, label);
          }
        }
        if (test.surface !== 'homepage' && !test.longToken) assert.equal(measured.documentWidth, measured.viewport, label);

        let widthControl;
        if (test.surface === 'header' && test.width === 320 && test.id === 'wide') {
          widthControl = await image.evaluate(img => {
            const bounds = () => {
              const { left, right, width } = img.getBoundingClientRect();
              return { left, right, width, documentWidth: document.documentElement.scrollWidth };
            };
            const before = bounds();
            const original = img.style.maxWidth;
            img.style.maxWidth = 'none';
            const unconstrained = bounds();
            img.style.maxWidth = original;
            return { before, unconstrained, restored: bounds() };
          });
          assert.deepEqual(widthControl.restored, widthControl.before, label);
          assert.ok(widthControl.unconstrained.width > widthControl.before.width, label);
        }
        let focused;
        if (linked) {
          await link.focus();
          await expect(link).toBeFocused();
          focused = await link.evaluate(el => el === document.activeElement);
          await link.evaluate(el => {
            window.wideTenantHeroActivated = null;
            el.addEventListener('click', ev => {
              ev.preventDefault();
              window.wideTenantHeroActivated = el.getAttribute('href');
            }, { once: true, capture: true });
          });
          await page.keyboard.press('Enter');
          assert.equal(await page.evaluate(() => window.wideTenantHeroActivated), href, label);
        }
        assert.deepEqual(await page.evaluate(() => window.unexpectedWideTenantHeroApi), [], label);
        assert.deepEqual(errors, [], label);
        console.log(label, JSON.stringify({ ...measured, widthControl, focused, href: linked ? href : null }));
      }
    }
  } finally {
    await browser.close();
  }
}
for (const engine of [chromium, webkit]) await checkBrowser(engine);
