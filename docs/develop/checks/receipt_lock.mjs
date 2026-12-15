import assert from 'node:assert/strict';
import { existsSync, readFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import vue from '@vitejs/plugin-vue';
import { build } from 'vite';
import { chromium, webkit } from 'playwright';
import { expect } from '@playwright/test';

assert.ok(existsSync('.test-mode'));
const mode = process.argv[2];
assert.ok(['baseline', 'candidate'].includes(mode));
const root = process.cwd();
const result = await build({
  configFile: false, envFile: false, publicDir: false, logLevel: 'error',
  plugins: [vue()],
  resolve: { alias: {
    '@': join(root, 'src'), '@generated': join(root, 'generated'), '@locales': join(root, 'locales'),
  } },
  define: { 'process.env.NODE_ENV': JSON.stringify('production'), __INTLIFY_PROD_DEVTOOLS__: false, __SENTRY_RELEASE__: JSON.stringify('probe') },
  build: {
    write: false, minify: false,
    rollupOptions: { output: { intro: 'const process = { env: { NODE_ENV: "production" } };' } },
    lib: { entry: resolve('tasks/develop/checks/receipt_lock_entry.ts'), formats: ['iife'], name: 'ReceiptLockProbe' },
  },
});
const entry = (Array.isArray(result) ? result[0] : result).output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://workspace.invalid';
const html = '<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';
const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');

async function measure(tooltip) {
  return tooltip.evaluate(node => {
    const box = el => {
      const { left, right, top, bottom } = el.getBoundingClientRect();
      return { left, right, top, bottom };
    };
    const bounds = { left: 0, top: 0, right: innerWidth, bottom: innerHeight };
    const viewport = { ...bounds };
    const clipping = [];
    for (let parent = node.parentElement; parent; parent = parent.parentElement) {
      const { overflowX, overflowY } = getComputedStyle(parent);
      const clipX = ['hidden', 'auto', 'scroll', 'clip'].includes(overflowX);
      const clipY = ['hidden', 'auto', 'scroll', 'clip'].includes(overflowY);
      if (!clipX && !clipY) continue;
      const r = box(parent);
      const left = r.left + parent.clientLeft;
      const top = r.top + parent.clientTop;
      const right = left + parent.clientWidth;
      const bottom = top + parent.clientHeight;
      if (clipX) {
        bounds.left = Math.max(bounds.left, left);
        bounds.right = Math.min(bounds.right, right);
      }
      if (clipY) {
        bounds.top = Math.max(bounds.top, top);
        bounds.bottom = Math.min(bounds.bottom, bottom);
      }
      clipping.push({ tag: parent.tagName, overflowX, overflowY, left, right, top, bottom });
    }
    const textRects = [];
    const walker = document.createTreeWalker(node, NodeFilter.SHOW_TEXT);
    let textNode;
    while ((textNode = walker.nextNode())) {
      if (!textNode.textContent.trim()) continue;
      const range = document.createRange();
      range.selectNodeContents(textNode);
      for (const { left, top, right, bottom } of range.getClientRects()) {
        if (right <= left || bottom <= top) continue;
        const hit = document.elementFromPoint((left + right) / 2, (top + bottom) / 2);
        textRects.push({ left, top, right, bottom, hit: !!hit && node.contains(hit) });
      }
    }
    const allVisible = textRects.length > 0 && textRects.every(rect =>
      rect.left >= bounds.left - 1 && rect.right <= bounds.right + 1 &&
      rect.top >= bounds.top - 1 && rect.bottom <= bounds.bottom + 1);
    return { viewport, bounds, clipping, textRects, allVisible, tooltip: box(node),
      scrollWidth: document.documentElement.scrollWidth, text: node.textContent.trim(),
      focus: document.activeElement?.getAttribute('aria-label'),
      bottomBars: [...document.querySelectorAll('[data-viewport-bottom-bar]')]
        .filter(el => getComputedStyle(el).position === 'fixed' && el.getBoundingClientRect().height > 0)
        .map(box) };
  });
}

let samples = 0, clipped = 0;
for (const engine of [chromium, webkit]) {
  const browser = await engine.launch();
  const page = await browser.newPage({ serviceWorkers: 'block', colorScheme: 'light', reducedMotion: 'reduce' });
  const unexpected = [];
  page.on('pageerror', error => unexpected.push(error.message));
  await page.route('**/*', async route => {
    const url = new URL(route.request().url());
    if (url.origin === origin) {
      if (url.pathname === '/recent') return route.fulfill({ contentType: 'text/html', body: html });
      if (url.pathname === '/probe.js') return route.fulfill({ contentType: 'text/javascript', body: entry.code });
      if (url.pathname === '/probe.css') return route.fulfill({ contentType: 'text/css', body: css });
      if (/^\/dist\/assets\/[\w.-]+\.woff2$/.test(url.pathname)) {
        return route.fulfill({ path: join(dist, url.pathname.slice(6)), contentType: 'font/woff2' });
      }
    }
    unexpected.push('Unexpected resource ' + url.pathname);
    return route.abort();
  });
  try {
    for (const fixture of [
      { width: 320, height: 800, query: '&short' },
      { width: 320, height: 800, query: '&russian' },
      { width: 320, height: 800, query: '&russian', records: 'previewed' },
      { width: 375, height: 800, query: '' },
      { width: 568, height: 320, query: '&russian' },
      { width: 1024, height: 800, query: '' },
    ]) {
      await page.setViewportSize(fixture);
      await page.goto(origin + '/recent?records=' + (fixture.records ?? 'records') + fixture.query);
      await page.waitForFunction(() => window.narrowRecentsMounted);
      await page.evaluate(() => document.fonts.ready);
      for (const state of ['pending', 'revealed']) {
        for (const suffix of ['sample', 'next']) {
          const link = page.locator('a[href="/receipt/' + state + '-' + suffix + '"]');
          const row = link.locator('xpath=ancestor::li[1]');
          const lock = row.locator('[role="img"][tabindex="0"]');
          const tooltip = lock.locator('div.absolute').first();
          await link.evaluate(el => el.scrollIntoView({ block: 'center' }));
          await link.focus();
          await page.keyboard.press('Tab');
          await expect(lock).toBeFocused();
          await expect(lock).toHaveAccessibleName(/\S/);
          await expect(tooltip).toBeVisible();
          await expect(tooltip).toHaveCSS('opacity', '1');
          const observed = await measure(tooltip);
          let unclipped = null;
          if (mode === 'baseline' && fixture.width === 1024 && suffix === 'sample') {
            const card = row.locator('xpath=ancestor::ul[1]/parent::div');
            await card.evaluate(el => el.style.overflow = 'visible');
            unclipped = await measure(tooltip);
            await card.evaluate(el => el.style.removeProperty('overflow'));
            assert.ok(!observed.allVisible && unclipped.allVisible, 'Clipping control');
          }
          console.log(JSON.stringify({ mode, engine: engine.name(), ...fixture, state, suffix, observed, unclipped }));
          ++samples;
          if (!observed.allVisible) ++clipped;
          if (mode === 'candidate') {
            assert.ok(observed.allVisible, 'Expected every text range within the visible bounds');
            assert.ok(observed.textRects.every(rect => rect.hit), 'Expected painted text positions');
          }
          await page.keyboard.press('Tab');
          await expect(lock).not.toBeFocused();
          await expect(tooltip).toHaveCount(0);
        }
      }
      assert.deepEqual(await page.evaluate(() => window.narrowRecentsUnexpectedApi), []);
      assert.deepEqual(unexpected, []);
    }
    await page.setViewportSize({ width: 375, height: 800 });
    await page.goto(origin + '/recent?records=records&short');
    const pointerRow = page.locator('a[href="/receipt/pending-next"]').locator('xpath=ancestor::li[1]');
    const pointerLock = pointerRow.locator('[role="img"][tabindex="0"]');
    const pointerTooltip = pointerLock.locator('div.absolute').first();
    await pointerLock.hover();
    await expect(pointerTooltip).toBeVisible();
    await expect(pointerTooltip).toHaveCSS('opacity', '1');
    const pointer = await measure(pointerTooltip);
    const lockBox = await pointerLock.boundingBox();
    await page.mouse.move(lockBox.x + lockBox.width / 2, (pointer.tooltip.top + pointer.tooltip.bottom) / 2, { steps: 12 });
    await page.waitForTimeout(180);
    const retained = await pointerTooltip.count() > 0;
    console.log(JSON.stringify({ mode, engine: engine.name(), control: 'pointer', retained }));
    assert.ok(retained, 'Expected a reachable hover bubble');
    if (mode === 'candidate') {
      await page.keyboard.press('Escape');
      await expect(pointerTooltip).toHaveCount(0);

      await page.setViewportSize({ width: 320, height: 800 });
      await page.goto(origin + '/recent?records=previewed&russian');
      await pointerLock.hover();
      await expect(pointerTooltip).toHaveCSS('opacity', '1');
      const hover = await measure(pointerTooltip);
      const lockBounds = await pointerLock.boundingBox();
      await page.mouse.move(lockBounds.x + lockBounds.width / 2,
        (hover.tooltip.top + hover.tooltip.bottom) / 2, { steps: 12 });
      await page.waitForTimeout(180);
      const wrappedRetained = await pointerTooltip.count() > 0;
      console.log(JSON.stringify({ mode, engine: engine.name(), control: 'wrapped-pointer', retained: wrappedRetained }));
      assert.ok(wrappedRetained, 'Expected pointer access with wrapped receipt actions');
      await page.mouse.move(2, 2);
      await expect(pointerTooltip).toHaveCount(0);
    }

    await page.setViewportSize({ width: 568, height: 320 });
    await page.goto(origin + '/recent?records=records');
    const edgeLink = page.locator('a[href="/receipt/pending-next"]');
    const edgeRow = edgeLink.locator('xpath=ancestor::li[1]');
    const edgeLock = edgeRow.locator('[role="img"][tabindex="0"]');
    const edgeTooltip = edgeLock.locator('div.absolute').first();
    await edgeLink.focus();
    await edgeLock.evaluate(el => {
      const bottom = [...document.querySelectorAll('[data-viewport-bottom-bar]')]
        .find(bar => getComputedStyle(bar).position === 'fixed').getBoundingClientRect().top;
      window.scrollBy(0, el.getBoundingClientRect().bottom - bottom + 5);
    });
    await page.keyboard.press('Tab');
    await expect(edgeLock).toBeFocused();
    await expect(edgeTooltip).toBeVisible();
    await expect(edgeTooltip).toHaveCSS('opacity', '1');
    const edge = await measure(edgeTooltip);
    console.log(JSON.stringify({ mode, engine: engine.name(), control: 'bottom-bar', observed: edge }));
    if (mode === 'candidate') {
      assert.ok(edge.allVisible && edge.textRects.every(rect => rect.hit), 'Expected the explanation above the bottom bar');
      await edgeLock.evaluate(el => el.scrollIntoView({ block: 'center' }));
      await expect(edgeTooltip).toHaveClass(/top-full/);
      const moved = await measure(edgeTooltip);
      assert.ok(moved.allVisible && moved.textRects.every(rect => rect.hit), 'Expected visibility after scrolling');
      await page.keyboard.press('Escape');
      await expect(edgeLock).toBeFocused();
      await expect(edgeTooltip).toHaveCount(0);
    }
  } finally {
    await browser.close();
  }
}
if (mode === 'baseline') assert.ok(clipped > 0 && clipped < samples, 'Expected clipping and visible controls');
console.log(JSON.stringify({ mode, samples, clipped }));
