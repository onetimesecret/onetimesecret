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
      entry: resolve('tasks/develop/checks/creation_menu_semantics_entry.ts'),
      formats: ['iife'], name: 'CreationMenuSemantics',
    },
  },
});
const output = (Array.isArray(result) ? result[0] : result).output;
const entry = output.find(item => item.type === 'chunk' && item.isEntry);
const origin = 'http://workspace.invalid';
const html = '<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>D094</title><link rel="stylesheet" href="/probe.css"></head><body><div id="app"></div><script src="/probe.js"></script></body></html>';

const dist = resolve('public/web/dist');
const manifest = JSON.parse(readFileSync(join(dist, '.vite/manifest.json'), 'utf8'));
const css = readFileSync(join(dist, manifest['style.css'].file), 'utf8');

const triggerSelector = '[data-testid="split-button-dropdown-toggle"]';
const choiceSelectors = [
  '[data-testid="split-button-option-create-link"]',
  '[data-testid="split-button-option-generate-password"]',
];
async function axInspect(cdp, selector) {
  if (!cdp) return null;
  const { root: document } = await cdp.send('DOM.getDocument', { depth: 0 });
  const { nodeId } = await cdp.send('DOM.querySelector', { nodeId: document.nodeId, selector });
  assert.notEqual(nodeId, 0, 'DOM node missing for ' + selector);
  const { node } = await cdp.send('DOM.describeNode', { nodeId });
  const { nodes } = await cdp.send('Accessibility.getPartialAXTree', {
    nodeId, fetchRelatives: false,
  });
  const target = nodes.find(ax => ax.backendDOMNodeId === node.backendNodeId) ?? nodes[0];
  assert.ok(target, 'AX node missing for ' + selector);
  return {
    role: target.role?.value ?? null,
    ignored: target.ignored,
    name: target.name?.value ?? null,
    properties: Object.fromEntries((target.properties ?? []).map(prop => [prop.name, prop.value.value])),
  };
}
async function triggerState(trigger, cdp, selector) {
  const dom = await trigger.evaluate(button => {
    const controls = button.getAttribute('aria-controls');
    const popup = controls ? document.getElementById(controls) : null;
    return {
      tag: button.tagName,
      type: button.getAttribute('type'),
      role: button.getAttribute('role'),
      hasPopup: button.getAttribute('aria-haspopup'),
      expanded: button.getAttribute('aria-expanded'),
      controls,
      controlsExist: Boolean(popup),
      popupTag: popup?.tagName ?? null,
      popupRole: popup?.getAttribute('role') ?? null,
    };
  });
  return { dom, snapshot: await trigger.ariaSnapshot(), ax: await axInspect(cdp, selector) };
}
async function active(page) {
  return page.evaluate(selector => {
    const node = document.activeElement;
    const trigger = document.querySelector(selector);
    return {
      tag: node.tagName,
      testId: node.getAttribute('data-testid'),
      label: node.getAttribute('aria-label') ?? (node.labels?.[0]?.innerText.trim() ?? null),
      text: ['A', 'BUTTON'].includes(node.tagName) ? node.innerText.trim() : null,
      insideGroup: trigger.closest('[role="group"]').contains(node),
    };
  }, triggerSelector);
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
    const cdp = engine.name() === 'chromium' ? await page.context().newCDPSession(page) : null;
    if (cdp) await cdp.send('Accessibility.enable');
    for (const surface of ['workspace', 'canonical', 'tenant']) {
      const label = [variant, engine.name(), surface].join(' ');
      await checkCase(page, cdp, surface, label);
      assert.deepEqual(await page.evaluate(() => window.creationMenuSemanticsUnexpectedApi), [], label);
      assert.deepEqual(await page.evaluate(() => window.creationMenuSemanticsVueErrors), [], label);
      assert.deepEqual(errors, [], label);
    }
  } finally {
    await browser.close();
  }
}
async function checkCase(page, cdp, surface, label) {
  const route = surface === 'workspace' ? '/dashboard' : '/';
  await page.goto(origin + route + (surface === 'tenant' ? '?tenant=1' : ''));
  await page.waitForFunction(() => window.creationMenuSemanticsMounted && window.creationMenuSemanticsReady());
  const main = page.locator('main');
  const toggle = main.getByTestId('split-button-dropdown-toggle');
  const group = toggle.locator('xpath=..');
  const popup = group.locator('#split-button-dropdown');
  const choices = choiceSelectors.slice(0, surface === 'tenant' ? 1 : 2);
  const submits = await toggle.evaluateHandle(button => {
    const count = { value: 0 };
    button.closest('form').addEventListener('submit', () => count.value++);
    return count;
  });

  await expect(toggle).toHaveAttribute('aria-expanded', 'false');
  await expect(popup).toHaveCount(0);
  const closed = await triggerState(toggle, cdp, triggerSelector);
  console.log(label, 'closed', JSON.stringify(closed));

  await toggle.focus();
  await page.keyboard.press('Enter');
  await expect(toggle).toHaveAttribute('aria-expanded', 'true');
  await expect(toggle).toBeFocused();
  await expect(popup).toBeVisible();
  const opened = await triggerState(toggle, cdp, triggerSelector);
  const popupSnapshot = await popup.ariaSnapshot();
  const popupAx = await axInspect(cdp, '#split-button-dropdown');
  const choiceStates = [];
  const traversal = [];
  for (const selector of choices) {
    const choice = popup.locator(selector);
    await expect(choice).toBeVisible();
    choiceStates.push({
      dom: await choice.evaluate(button => ({
        tag: button.tagName, type: button.getAttribute('type'), role: button.getAttribute('role'),
      })),
      snapshot: await choice.ariaSnapshot(),
      ax: await axInspect(cdp, selector),
    });
    await page.keyboard.press('Tab');
    await expect(choice).toBeFocused();
    traversal.push(await active(page));
  }
  await page.keyboard.press('Tab');
  const next = await active(page);
  console.log(label, 'opened', JSON.stringify({ opened, popupSnapshot, popupAx, choiceStates, traversal, next }));

  for (const stage of [closed, opened]) {
    assert.equal(stage.dom.tag, 'BUTTON', label);
    assert.equal(stage.dom.type, 'button', label);
    assert.equal(stage.dom.hasPopup, variant === 'baseline' ? 'true' : null, label);
    assert.match(stage.snapshot, /button "Show more actions"/, label);
    if (stage.ax) {
      assert.equal(stage.ax.role, 'button', label);
      assert.equal(stage.ax.properties.hasPopup ?? null, variant === 'baseline' ? 'menu' : null, label);
    }
  }
  assert.equal(closed.dom.expanded, 'false', label);
  assert.equal(closed.dom.controls, null, label);
  assert.equal(closed.dom.controlsExist, false, label);
  assert.equal(opened.dom.expanded, 'true', label);
  assert.equal(opened.dom.controlsExist, true, label);
  assert.equal(opened.dom.popupTag, 'DIV', label);
  assert.equal(opened.dom.popupRole, null, label);
  if (closed.ax) {
    assert.equal(closed.ax.properties.expanded, false, label);
    assert.equal(opened.ax.properties.expanded, true, label);
    assert.notEqual(popupAx.role, 'menu', label);
  }
  await expect(popup.getByRole('button')).toHaveCount(choices.length);
  await expect(popup.getByRole('menu')).toHaveCount(0);
  await expect(popup.getByRole('menuitem')).toHaveCount(0);
  if (surface === 'tenant') await expect(popup.locator(choiceSelectors[1])).toHaveCount(0);
  for (const choice of choiceStates) {
    assert.deepEqual(choice.dom, { tag: 'BUTTON', type: 'button', role: null }, label);
    assert.match(choice.snapshot, /button "(Create Link|Generate Password)"/, label);
    if (choice.ax) assert.equal(choice.ax.role, 'button', label);
  }
  assert.equal(next.insideGroup, false, label);
  await page.keyboard.press('Shift+Tab');
  await expect(popup.locator(choices.at(-1))).toBeFocused();
  await toggle.focus();
  await page.keyboard.press('Enter');
  await expect(toggle).toHaveAttribute('aria-expanded', 'false');
  await expect(toggle).toBeFocused();

  if (surface === 'canonical') await checkLanguageControl(page, cdp, label);
  assert.equal(await submits.evaluate(count => count.value), 0, label);
  await submits.dispose();
  assert.deepEqual(await page.evaluate(() => window.posts), [], label);
  assert.equal(new URL(page.url()).pathname, route, label);
}

async function checkLanguageControl(page, cdp, label) {
  const footer = page.locator('footer');
  const control = footer.getByTestId('language-toggle').first();
  const selector = 'footer [data-testid="language-toggle"]';
  await expect(control).toHaveAttribute('aria-expanded', 'false');
  const closed = await triggerState(control, cdp, selector);
  await control.click();
  await expect(control).toHaveAttribute('aria-expanded', 'true');
  const menu = footer.getByRole('menu');
  const firstItem = menu.getByRole('menuitem').first();
  await expect(firstItem).toBeVisible();
  const opened = await triggerState(control, cdp, selector);
  const controlMenu = {
    snapshot: (await menu.ariaSnapshot()).split('\n').slice(0, 8).join('\n'),
    ax: await axInspect(cdp, 'footer [role="menu"]'),
  };
  const controlItem = {
    snapshot: await firstItem.ariaSnapshot(),
    ax: await axInspect(cdp, 'footer [role="menu"] [role="menuitem"]'),
  };
  console.log(label, 'real-language-menu-control', JSON.stringify({ closed, opened, controlMenu, controlItem }));
  assert.equal(closed.dom.hasPopup, 'true', label);
  assert.equal(opened.dom.hasPopup, 'true', label);
  assert.match(controlMenu.snapshot, /- menu:/, label);
  assert.match(controlItem.snapshot, /- menuitem/, label);
  if (cdp) {
    assert.equal(closed.ax.properties.hasPopup, 'menu', label);
    assert.equal(opened.ax.properties.hasPopup, 'menu', label);
    assert.equal(controlMenu.ax.role, 'menu', label);
    assert.equal(controlItem.ax.role, 'menuitem', label);
  }
  await control.click();
  await expect(control).toHaveAttribute('aria-expanded', 'false');
}

const failures = [];
for (const engine of [chromium, webkit]) {
  try { await checkBrowser(engine); }
  catch (error) { failures.push(error); }
}
if (failures.length > 0) throw new AggregateError(failures, 'Creation menu semantics fixture failed');
