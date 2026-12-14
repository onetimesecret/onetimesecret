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
const realContextOnly = process.argv[3] === '--real-context';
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
      entry: resolve('tasks/develop/checks/wide_masthead_entry.ts'),
      formats: ['iife'], name: 'WideMasthead',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://logo.invalid';
const html = '<!doctype html><html><head><meta name="viewport" content="width=device-width, initial-scale=1"><title>D061</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');

const fixtures = realContextOnly ? [{ width: 650, id: 'wide-real-context', management: true, realContext: true }] : [
  ...[320, 375].flatMap(width => [false, true].flatMap(management => [
    { width, management, id: 'ordinary' },
    { width, management, id: 'wide' },
    { width, management, id: 'prominent-wide', prominent: true },
  ])),
  { width: 320, id: 'wordmark-wide', name: true },
  { width: 320, id: 'wordmark-ordinary', name: true },
  { width: 375, id: 'mixed', darkWide: true },
  { width: 375, id: 'explicit-wide', explicit: true, management: true },
  { width: 650, id: 'wide', management: true },
  { width: 690, id: 'wide', management: true },
  { width: 1024, id: 'ordinary', management: true },
  { width: 1024, id: 'prominent-ordinary', prominent: true },
  { width: 1024, id: 'prominent-wide', prominent: true },
];
function imageFor(path) {
  const width = path.includes('wide') ? 1200 : 180;
  const fill = path.includes('dark') ? '#fbbf24' : '#123456';
  return '<svg xmlns="http://www.w3.org/2000/svg" width="' + width + '" height="80"><rect width="100%" height="100%" fill="' + fill + '"/></svg>';
}
function idsFor(test) {
  if (test.realContext) return ['org-scope-switcher-trigger', 'domain-context-switcher-trigger', 'user-menu-trigger'];
  return test.management
    ? ['sample-org', 'sample-domain', 'user-menu-trigger']
    : ['header-signup-cta', 'header-signin-link'];
}
async function samplePaint(page, rect, dark) {
  const clip = { x: Math.floor(rect.x), y: Math.floor(rect.y),
    width: Math.ceil(rect.width), height: Math.ceil(rect.height) };
  const screenshot = await page.screenshot({ clip, animations: 'disabled' });
  return page.evaluate(async ([source, fill]) => {
    const img = new Image();
    img.src = 'data:image/png;base64,' + source;
    await img.decode();
    const cvs = new OffscreenCanvas(img.width, img.height);
    const context = cvs.getContext('2d');
    context.drawImage(img, 0, 0);
    const data = context.getImageData(0, 0, img.width, img.height).data;
    let count = 0;
    let x0 = img.width;
    let y0 = img.height;
    let x1 = -1;
    let y1 = -1;
    for (let index = 0; index < data.length; index += 4) {
      if (fill.some((channel, c) => data[index + c] !== channel)) continue;
      const x = (index / 4) % img.width;
      const y = Math.floor(index / 4 / img.width);
      count++;
      x0 = Math.min(x0, x);
      y0 = Math.min(y0, y);
      x1 = Math.max(x1, x);
      y1 = Math.max(y1, y);
    }
    return { count, width: x1 - x0 + 1, height: y1 - y0 + 1 };
  }, [screenshot.toString('base64'), dark ? [251, 191, 36] : [18, 52, 86]]);
}
async function checkBrowser(engine) {
  const browser = await engine.launch();
  const page = await browser.newPage({ serviceWorkers: 'block', colorScheme: 'light', viewport: { width: 320, height: 620 } });
  const errors = [];
  page.on('pageerror', error => errors.push(error.message));
  try {
    await page.route('**/*', async route => {
      const url = new URL(route.request().url());
      if (url.origin === origin) {
        if (url.pathname === '/sample') return route.fulfill({ contentType: 'text/html', body: html });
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

    for (const test of fixtures) {
      const controlIDs = idsFor(test);
      const suffix = test.id.includes('wide') ? 'wide.svg' : 'ordinary.svg';
      const query = new URLSearchParams({ light: '/light-' + suffix, dark: '/dark-' + (test.darkWide ? 'wide.svg' : suffix) });
      for (const flag of ['management', 'prominent', 'explicit', 'name', 'realContext']) if (test[flag]) query.set(flag, '1');
      await page.setViewportSize({ width: test.width, height: 620 });
      await page.goto(origin + '/sample?' + query);
      await page.waitForFunction(() => typeof window.setWideMastheadTheme === 'function');
      await page.evaluate(() => document.fonts.ready);
      const link = page.getByTestId('header-logo-link');
      await expect(link).toHaveAccessibleName('North emblem');
      await expect(link).toHaveAttribute('href', '/welcome');
      const image = link.locator('img:visible');
      const controls = controlIDs.map(id => page.getByTestId(id));
      for (const control of controls) await expect(control).toBeVisible();
      if (test.realContext) {
        const org = controls[0];
        const domain = controls[1];
        await org.click();
        await expect(page.getByTestId('org-menu-item-org_sample')).toHaveText(/Sample Workspace/);
        await page.locator('#before').click();
        await expect(org).toHaveAttribute('aria-expanded', 'false');
        await domain.click();
        await expect(page.getByTestId('domain-menu-item-cd_sample')).toHaveText(/vault\.example/);
        await page.locator('#before').click();
        await expect(domain).toHaveAttribute('aria-expanded', 'false');
      }
      if (test.management) {
        const menu = controls.at(-1);
        await menu.click();
        await expect(menu).toHaveAttribute('aria-expanded', 'true');
        await expect(page.getByTestId('header-dashboard-link')).toHaveAttribute('href', '/dashboard');
        await menu.click();
        await expect(menu).toHaveAttribute('aria-expanded', 'false');
      }

      for (const dark of [false, true]) {
        const label = [variant, engine.name(), test.management ? 'management' : 'transactional',
          test.width, test.id, dark ? 'dark' : 'light'].join(' ');
        await page.evaluate(dark => window.setWideMastheadTheme(dark), dark);
        await expect(image).toHaveCount(1);
        await expect.poll(() => image.evaluate(el => el.complete && el.naturalWidth > 0)).toBe(true);
        const path = query.get(dark ? 'dark' : 'light');
        await expect(image).toHaveAttribute('src', path);
        if (test.name) assert.equal(await link.innerText(), 'North Studio');
        const measured = await page.evaluate(ids => {
          window.scrollTo(0, 0);
          const bounds = el => {
            const { x, y, width, height } = el.getBoundingClientRect();
            return { x, y, width, height, right: x + width };
          };
          const logo = document.querySelector('[data-testid="header-logo-link"]');
          const img = [...logo.querySelectorAll('img')].find(el => el.getBoundingClientRect().width > 0);
          const wordmark = [...logo.querySelectorAll('span')].find(el => el.textContent.trim() === 'North Studio');
          const objectFit = getComputedStyle(img).objectFit;
          const rect = bounds(img);
          const scale = Math.min(rect.width / img.naturalWidth, rect.height / img.naturalHeight);
          const painted = objectFit === 'contain' ? [img.naturalWidth * scale, img.naturalHeight * scale] : [rect.width, rect.height];
          return {
            viewport: document.documentElement.clientWidth,
            scrollWidth: document.documentElement.scrollWidth,
            link: bounds(logo),
            image: { ...rect, intrinsic: [img.naturalWidth, img.naturalHeight], objectFit, painted },
            wordmark: wordmark && bounds(wordmark),
            controls: ids.map(id => bounds(document.querySelector('[data-testid="' + id + '"]'))),
          };
        }, controlIDs);
        const tolerance = 0.5;
        assert.equal(measured.viewport, test.width, label);
        assert.ok(measured.image.width > 0 && measured.image.height > 0, label);
        const [width, height] = measured.image.painted;
        assert.ok(Math.abs(width / height - measured.image.intrinsic[0] / measured.image.intrinsic[1]) < 0.05, label);
        const expectedHeight = test.explicit ? 55 : test.prominent
          ? test.management ? 80 : test.width < 640 ? 96 : 160
          : test.management ? 40 : 48;
        assert.equal(measured.image.height, expectedHeight, label);
        const intersects = (a, b) => a.x < b.right && b.x < a.right &&
          a.y < b.y + b.height && b.y < a.y + a.height;
        const items = [measured.link, ...measured.controls];
        const overlaps = items.flatMap((box, i) => items.flatMap((other, j) => j > i && intersects(box, other)
          ? [[['logo', ...controlIDs][i], ['logo', ...controlIDs][j]]] : []));
        let raster;
        if (variant !== 'baseline') {
          assert.equal(measured.scrollWidth, measured.viewport, label);
          assert.ok(measured.link.right <= measured.viewport + tolerance, label);
          assert.ok(measured.image.right <= measured.viewport + tolerance, label);
          for (const control of measured.controls) {
            assert.ok(control.x >= 0 && control.right <= measured.viewport + tolerance, label);
          }
          assert.deepEqual(overlaps, [], label);
          if (test.id === 'wordmark-wide') {
            assert.ok(measured.wordmark.y >= measured.image.y + measured.image.height, label);
            assert.ok(measured.wordmark.height < 30 && measured.wordmark.right <= measured.viewport, label);
          }
          if (test.id === 'wordmark-ordinary') {
            assert.ok(measured.wordmark.x >= measured.image.right, label);
            assert.ok(measured.wordmark.y < measured.image.y + measured.image.height, label);
          }
          if (!test.management && test.width === 320 && test.id === 'wide') {
            raster = await samplePaint(page, measured.image, dark);
            assert.ok(raster.count > 0, label);
            assert.ok(Math.abs(raster.width - width) <= 2 && Math.abs(raster.height - height) <= 2, label);
          }
        } else if (path.includes('wide') && (test.width < 400 || test.management)) {
          assert.ok(measured.scrollWidth > measured.viewport, label);
        }
        await page.locator('#before').focus();
        await page.keyboard.press('Tab');
        const firstTab = await page.evaluate(() => document.activeElement?.getAttribute('data-testid') || document.activeElement?.id);
        if (engine.name() === 'chromium') assert.equal(firstTab, 'header-logo-link', label);
        if (firstTab !== 'header-logo-link') await link.focus();
        await expect(link).toBeFocused();
        const focusVisible = await link.evaluate(el => el.matches(':focus-visible'));
        await link.evaluate(el => {
          window.clickedHref = null;
          el.addEventListener('click', ev => {
            ev.preventDefault();
            window.clickedHref = el.getAttribute('href');
          }, { once: true });
        });
        await page.keyboard.press('Enter');
        assert.equal(await page.evaluate(() => window.clickedHref), '/welcome');
        const tabControls = [];
        for (const control of controls) {
          await page.keyboard.press('Tab');
          const reached = await control.evaluate(el => document.activeElement === el);
          if (engine.name() === 'chromium') assert.ok(reached, label);
          tabControls.push(reached);
          if (!reached) await control.focus();
          await expect(control).toBeFocused();
        }
        assert.deepEqual(errors, [], label);
        if (test.realContext) assert.deepEqual(await page.evaluate(() => window.unexpectedWideMastheadApi), [], label);
        console.log(label, JSON.stringify({
          ...measured, raster, overlaps, firstTab, focusVisible, href: '/welcome', tabControls,
        }));
      }
    }
  } finally {
    await browser.close();
  }
}
for (const engine of [chromium, webkit]) await checkBrowser(engine);
